// desktop/native/gather-core/Sources/GatherMetadataIO/SidecarXMPProvider.swift
// XMP sidecar（<photo>.xmp）宿主读写实现 —— R4 全量重写。
//
// 与旧实现（replaceElementBlock / insertElement 版）的语义差异，逐条固定为契约：
// 1. 补丁器 insert-or-replace：dc:subject / xmp:Rating / xmp:Label 缺失时插入到
//    rdf:Description 内，并在 rdf:Description 开标签上补齐缺失的命名空间声明
//    （dc/xmp/photoshop；rdf 仅在整份文档都未声明时补）。未命中不再静默返回原文，
//    无法定位 rdf:Description 时抛类型化 documentUnsupported。
// 2. photoshop:Urgency 永远是 rdf:Description 的子元素（与 xmp:Label 同级），
//    绝不出现在 xmp:Label 的文本内部；label 无 C1 映射时删除旧 Urgency。
// 3. 支持属性形式的 XMP（rdf:Description 上直接挂 xmp:Rating="5" xmp:Label="Green"）：
//    读取识别属性形式，写入删除该属性并落为元素形式。
// 4. 从临时文件回读校验目标字段后再提交；不一致抛类型化
//    SidecarXMPError.verificationFailed（携带 xmpPath 与字段名），不再用 NSError 散文。
// 5. sidecar 路径大小写回退：磁盘上是 photo.XMP 时读写 photo.XMP，绝不另建 photo.xmp。
// 6. 原子写：临时文件 + replace（目标不存在时 move）；目标不存在也能落盘。
// 7. 未知命名空间与未知字段逐字节保留：只改本宿主拥有的四个字段。
// 8. 读取优先级（本 provider 的契约）：sidecar 文件是本 provider 的唯一读取来源；
//    内嵌 XMP 与 sidecar 的合并由 GatherApplication.MetadataService 负责（sidecar 覆盖内嵌）。
// 注（WP5 拆分）：写入管线（补丁 / 命名空间）见 SidecarXMPProvider+Patching.swift；

import Foundation
import Darwin
import GatherProtocol
import GatherPersistence

/// 类型化错误：code 是稳定错误码（可直接作错误载荷，对齐 ADR-016/017），
/// 结构化字段（xmpPath / 字段 / 原因）经 associated value 暴露给报告卡。
public enum SidecarXMPError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    case documentCorrupt(xmpPath: String)
    case documentUnsupported(xmpPath: String, reason: String)
    case readFailed(xmpPath: String, reason: String)
    case writeFailed(xmpPath: String, reason: String)
    case backupMissing(path: String)
    case backupFailed(xmpPath: String, reason: String)
    case restoreFailed(xmpPath: String, backupPath: String, reason: String)
    case verificationFailed(xmpPath: String, field: MetadataField, expected: String, actual: String)

    /// 稳定错误码。XMP_BACKUP_MISSING 复用 GatherErrorCode 既有码。
    public var code: String {
        switch self {
        case .documentCorrupt: "XMP_DOCUMENT_CORRUPT"
        case .documentUnsupported: "XMP_DOCUMENT_UNSUPPORTED"
        case .readFailed: "XMP_DOCUMENT_READ_FAILED"
        case .writeFailed: "XMP_WRITE_FAILED"
        case .backupMissing: "XMP_BACKUP_MISSING"
        case .backupFailed: "XMP_BACKUP_FAILED"
        case .restoreFailed: "XMP_RESTORE_FAILED"
        case .verificationFailed: "XMP_WRITE_VERIFICATION_FAILED"
        }
    }

    /// 错误涉及的 sidecar 路径（报告卡结构化字段）。
    public var xmpPath: String {
        switch self {
        case .documentCorrupt(let path), .documentUnsupported(let path, _), .readFailed(let path, _),
             .writeFailed(let path, _), .backupFailed(let path, _), .verificationFailed(let path, _, _, _):
            return path
        case .backupMissing(let path):
            return path
        case .restoreFailed(let path, _, _):
            return path
        }
    }

    public var description: String {
        switch self {
        case .documentCorrupt(let path):
            "XMP_DOCUMENT_CORRUPT: " + path
        case .documentUnsupported(let path, let reason):
            "XMP_DOCUMENT_UNSUPPORTED: " + path + " reason=" + reason
        case .readFailed(let path, let reason):
            "XMP_DOCUMENT_READ_FAILED: " + path + " reason=" + reason
        case .writeFailed(let path, let reason):
            "XMP_WRITE_FAILED: " + path + " reason=" + reason
        case .backupMissing(let path):
            "XMP_BACKUP_MISSING: " + path
        case .backupFailed(let path, let reason):
            "XMP_BACKUP_FAILED: " + path + " reason=" + reason
        case .restoreFailed(let path, let backupPath, let reason):
            "XMP_RESTORE_FAILED: " + path + " backup=" + backupPath + " reason=" + reason
        case .verificationFailed(let path, let field, let expected, let actual):
            "XMP_WRITE_VERIFICATION_FAILED: " + path + " field=" + field.rawValue
                + " expected=" + expected + " actual=" + actual
        }
    }

    public var errorDescription: String? { description }
}

/// 让内核（MetadataSyncCoordinator）能结构化落库本 provider 的错误码、路径与字段。
extension SidecarXMPError: MetadataCodedError {
    /// 字段级失败（写后校验不通过）暴露结构化字段名；其余为整文档级失败。
    public var field: String? {
        if case .verificationFailed(_, let field, _, _) = self { return field.rawValue }
        return nil
    }
}

/// XMP sidecar（photoPath 同名 .xmp）的宿主读写实现。
public final class SidecarXMPProvider: XMPProvider {
    /// 故障注入点（测试专用）：写盘前对补丁结果做一次变换，用于构造「盘上没生效」的
    /// 写入器以验证写后校验路径。生产构造不传即 nil；校验本身不可关闭。
    private let writeTransform: (@Sendable (String) -> String)?

    /// P1 下一波 §3.6.2：dc:subject 写叶子（默认）还是完整路径。
    ///
    /// 由组合根从设置键 keyword_dc_style 注入；缺省 leaf 保证"没接线时行为不变"。
    /// lr:hierarchicalSubject 不受此开关影响（永远只写含层级的路径）。
    private let dcSubjectStyle: KeywordDCSubjectStyle

    public init(
        writeTransform: (@Sendable (String) -> String)? = nil,
        dcSubjectStyle: KeywordDCSubjectStyle = .leaf
    ) {
        self.writeTransform = writeTransform
        self.dcSubjectStyle = dcSubjectStyle
    }

    // MARK: - XMPProvider（读取）

    /// 合并读：dc:subject（扁平）+ lr:hierarchicalSubject（层级）去重后的路径列表。
    public func readKeywords(photoPath: String) async throws -> [String] {
        try readSidecar(Self.resolveSidecarPath(photoPath)).mergedKeywords
    }

    public func readAttributes(photoPath: String) async throws -> MetadataWriteAttributes {
        try readAttributes(xmpPath: Self.resolveSidecarPath(photoPath))
    }

    func readAttributes(xmpPath: String) throws -> MetadataWriteAttributes {
        Self.attributes(try readSidecar(xmpPath))
    }

    private static func attributes(_ parsed: ParsedSidecar) -> MetadataWriteAttributes {
        // P1 下一波 §3.6.2：两套列表合并去重（层级优先，叶子重复不重复计数）。
        let keywords = parsed.mergedKeywords
        return MetadataWriteAttributes(
            keywords: keywords.isEmpty ? nil : keywords,
            rating: parsed.rating,
            label: parsed.resolvedLabel,
            dateTaken: parsed.dateTaken,
            latitude: parsed.latitude,
            longitude: parsed.longitude,
            descriptive: parsed.descriptive.isEmpty ? nil : parsed.descriptive,
            triageSignal: parsed.triageSignal
        )
    }

    // MARK: - XMPProvider（写入）

    /// 并发契约（明确且不可违反）：**同一 sidecar 路径的 write/backup/restore 必须由调用方串行**。
    ///
    /// 为什么不在 provider 内加锁：锁只能约束本进程，而 sidecar 同时被外部软件（Capture One /
    /// Bridge）改写，跨进程互斥本就无法用进程内锁解决；加锁还会掩盖调用方违约（两个并发
    /// 写各自 read-modify-write，后写覆盖先写，静默丢更新）。
    ///
    /// 本仓库的保证链（构造上串行）：
    /// 1. 内核按归一化路径单飞：MetadataSyncCoordinator 的 active 表 + claim 租约（同一
    ///    xmpPath 同时只有一个 writing 行）。
    /// 2. 变更入队：MetadataMutationService 的 actor PathSerialChain 按同一归一化路径串行
    ///    "读当前文件 → 合并 → 入队"。
    /// 3. 写并发上限 2（SlotGate）只跨路径，不跨同一路径。
    /// 因此生产路径不存在两个并发写同一 sidecar；外部软件并发由租约 + 指纹冲突检测兜底
    /// （写前比对 base_fingerprint，冲突转 conflict 交用户裁决，绝不静默覆盖）。
    public func writeAttributes(photoPath: String, attributes: MetadataWriteAttributes) async throws {
        guard !attributes.isEmpty else { return }
        let xmpPath = Self.resolveSidecarPath(photoPath)
        try writeAttributes(xmpPath: xmpPath, attributes: attributes, revision: MetadataFileRevision(path: xmpPath))
    }

    func writeAttributes(
        xmpPath: String, attributes: MetadataWriteAttributes, revision: MetadataFileRevision?,
        backup: MetadataFileSnapshot? = nil
    ) throws {
        guard !attributes.isEmpty else { return }
        let document: String
        if revision != nil {
            guard let existing = try? String(contentsOfFile: xmpPath, encoding: .utf8) else {
                throw SidecarXMPError.readFailed(xmpPath: xmpPath, reason: "utf8 decode failed")
            }
            try Self.assertWellFormed(existing, xmpPath: xmpPath)
            document = existing
        } else {
            document = Self.emptyXmpDoc
        }
        var patched = try Self.patchDocument(
            document, attributes: attributes, xmpPath: xmpPath,
            dcSubjectStyle: dcSubjectStyle)
        if let writeTransform { patched = writeTransform(patched) }
        try Self.assertNamespacePrefixes(patched, xmpPath: xmpPath)
        let bytes = Data(patched.utf8)
        let temporary = xmpPath + ".tmp-" + UUID().uuidString.lowercased()
        do {
            let staged = try MetadataFileSnapshot(temporary: temporary, synchronize: false) {
                try $0.write(contentsOf: bytes)
            }
            do {
                let written = try Data(contentsOf: URL(fileURLWithPath: temporary))
                guard written == bytes, let parsed = Self.parseSidecar(written) else {
                    throw SidecarXMPError.documentUnsupported(xmpPath: xmpPath, reason: "invalid sidecar output")
                }
                try Self.verify(xmpPath: xmpPath, expected: attributes, actual: Self.attributes(parsed),
                                dcSubjectStyle: dcSubjectStyle)
                try backup?.requireUnchanged()
                try staged.install(at: xmpPath, replacing: revision)
            } catch {
                staged.discard()
                throw error
            }
        } catch let error as SidecarXMPError {
            throw error
        } catch EmbeddedSessionError.externalConflict {
            throw MetadataWriteRouterError.externalConflict(xmpPath)
        } catch {
            throw SidecarXMPError.writeFailed(xmpPath: xmpPath, reason: String(describing: error))
        }
    }

    // MARK: - XMPProvider（备份 / 恢复 / 存在性 / 删除）

    public func backup(photoPath: String) async throws -> String {
        try backup(xmpPath: Self.resolveSidecarPath(photoPath))
    }

    func backup(xmpPath: String) throws -> String {
        var file = stat()
        if lstat(xmpPath, &file) != 0 {
            let status = errno
            if status == ENOENT { return "" }
            throw SidecarXMPError.backupFailed(
                xmpPath: xmpPath, reason: String(cString: strerror(status)))
        }
        guard file.st_mode & S_IFMT == S_IFREG else {
            throw SidecarXMPError.backupFailed(xmpPath: xmpPath, reason: "not a regular file")
        }
        let backupPath = XMPBackupNaming.make(
            xmpPath: xmpPath, suffix: UUID().uuidString.lowercased())
        do {
            try FileManager.default.copyItem(atPath: xmpPath, toPath: backupPath)
        } catch {
            throw SidecarXMPError.backupFailed(xmpPath: xmpPath, reason: String(describing: error))
        }
        return backupPath
    }

    public func restore(photoPath: String, backupPath: String) async throws {
        let xmpPath = Self.resolveSidecarPath(photoPath)
        guard FileManager.default.fileExists(atPath: backupPath) else {
            throw SidecarXMPError.backupMissing(path: backupPath)
        }
        let revision = MetadataFileRevision(path: xmpPath)
        let tempPath = xmpPath + ".restore-\(ProcessInfo.processInfo.processIdentifier)-"
            + UUID().uuidString.lowercased()
        do {
            try FileManager.default.copyItem(atPath: backupPath, toPath: tempPath)
            let staged = try MetadataFileSnapshot(tempPath)
            do {
                try staged.install(at: xmpPath, replacing: revision)
            } catch {
                staged.discard()
                throw error
            }
            // 刻意不删除备份：restore 必须是幂等的拷贝语义，否则"恢复成功后删行失败"
            // 会让行永久 backupMissing。备份文件由内核在事务行删除成功后清理。
        } catch {
            throw SidecarXMPError.restoreFailed(
                xmpPath: xmpPath, backupPath: backupPath, reason: String(describing: error))
        }
    }

    public func fileExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func removeFile(_ path: String) async throws {
        try FileManager.default.removeItem(atPath: path)
    }

    // MARK: - 路径解析（大小写回退）

    /// sidecar 的实际路径：优先返回磁盘上真实存在的条目（photo.XMP → photo.XMP），
    /// 找不到时才使用规范的 .xmp 小写路径（新建 sidecar）。
    public static func resolveSidecarPath(_ photoPath: String) -> String {
        resolveFiles(photoPath, checkRaw: false).path
    }

    /// 自动路由同时查询 RAW 兄弟。复用大小写回退的目录枚举，不再按扩展名逐一 stat。
    static func resolveFiles(_ photoPath: String, checkRaw: Bool) -> (path: String, preferSidecar: Bool) {
        let canonical = TSPath.xmpSidecarPath(photoPath)
        if let actual = onDiskBaseName(ofCanonical: canonical) {
            let directory = (canonical as NSString).deletingLastPathComponent
            return ((directory as NSString).appendingPathComponent(actual), true)
        }
        let directory = URL(fileURLWithPath: canonical).deletingLastPathComponent().path
        let target = (canonical as NSString).lastPathComponent.lowercased()
        let stem = String(target.dropLast(3)) // 保留扩展名前的点
        var raw = false
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) {
            for entry in entries {
                let name = entry.lowercased()
                // 包含断链。不能因 fileExists 跟随链接失败而改写原片。
                if name == target { return ((directory as NSString).appendingPathComponent(entry), true) }
                if checkRaw && !raw && name.hasPrefix(stem) {
                    raw = PhotoFileTypes.rawExtensions.contains("." + name.dropFirst(stem.count))
                }
            }
        } else if checkRaw {
            // 目录不允许列举时仍可按已知路径访问文件。
            let path = (canonical as NSString).deletingPathExtension
            raw = PhotoFileTypes.sortedRawExtensions.contains { ext in
                FileManager.default.fileExists(atPath: path + ext) ||
                    FileManager.default.fileExists(atPath: path + ext.uppercased())
            }
        }
        var info = stat()
        return (canonical, raw || lstat(canonical, &info) == 0 || errno != ENOENT)
    }

    /// canonical 在磁盘上的真实尾名（大小写）；F_GETPATH 不可用/尾名被解析成别的名字时返回 nil。
    private static func onDiskBaseName(ofCanonical canonical: String) -> String? {
        // O_NOFOLLOW：符号链接不跟随（旧枚举返回链接名，F_GETPATH 会解析到目标名 → 必须回退）。
        // O_NONBLOCK：避免 FIFO 等特殊文件把 open 阻塞住（普通文件无副作用）。
        let fd = open(canonical, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // 只在本地卷走快路径：SMB/NFS 的 F_GETPATH 大小写行为未验证，回退枚举更稳。
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0, (fs.f_flags & UInt32(MNT_LOCAL)) != 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        let nul = buffer.firstIndex(of: 0) ?? buffer.count
        let path = String(decoding: buffer[..<nul].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let actual = (path as NSString).lastPathComponent
        guard actual.lowercased() == (canonical as NSString).lastPathComponent.lowercased() else { return nil }
        return actual
    }

    // MARK: - 读取实现

    /// XML 元素文本收集（对齐 TS extractKeywords/extractXmpAttributes 的取值）。
    fileprivate struct ParsedSidecar {
        /// dc:subject（扁平列表，可能已含 "A|B" 路径）。
        var keywords: [String] = []
        /// lr:hierarchicalSubject（只应该有含层级的路径）。
        var hierarchicalKeywords: [String] = []
        var rating: Double?
        var label: String?
        var urgency: Double?
        var dateTaken: String?
        var latitude: Double?
        var longitude: Double?
        /// P1 / IPTC：描述性元数据与关键词由同一遍解析填入。
        var descriptive = DescriptiveMetadata()
        /// P1 / E：私有命名空间信号（gather:Triage）。
        var triageSignal: String?

        /// 两套列表合并去重后的读取结果（层级优先、叶子重复不重复计数）。
        var mergedKeywords: [String] {
            KeywordCodec.merge(flat: keywords, hierarchical: hierarchicalKeywords)
                .map(\.serialized)
        }

        /// TS: CAPTURE_ONE_URGENCY_LABEL（urgency → color label）。
        var resolvedLabel: String? {
            if let label, !label.isEmpty { return label }
            guard let urgency else { return nil }
            switch urgency {
            case 1: return "Red"
            case 2: return "Green"
            case 3: return "Blue"
            case 4: return "Pink"
            case 5: return "Purple"
            case 6: return "Orange"
            case 7: return "Yellow"
            default: return nil
            }
        }
    }

    private func readSidecar(_ path: String) throws -> ParsedSidecar {
        // contents 已表达「不存在/不可读 → nil」，再 fileExists 是多一次 stat
        // （性能审计 2026-11-17：这是逐张照片读取 sidecar 的路径）。语义不变。
        guard let data = FileManager.default.contents(atPath: path)
        else { return ParsedSidecar() }
        return Self.parseSidecar(data) ?? ParsedSidecar()
    }

    private static func parseSidecar(_ data: Data) -> ParsedSidecar? {
        let parser = XMLParser(data: data)
        let delegate = SidecarXMLDelegate()
        parser.delegate = delegate
        guard parser.parseCompletely() else { return nil }
        var result = delegate.result
        result.descriptive = delegate.iptc.descriptive
        result.triageSignal = delegate.iptc.triageSignal
        return result
    }

    private static func assertWellFormed(_ text: String, xmpPath: String) throws {
        let parser = XMLParser(data: Data(text.utf8))
        guard parser.parseCompletely() else { throw SidecarXMPError.documentCorrupt(xmpPath: xmpPath) }
    }

    // MARK: - 新建 sidecar 的骨架文档

    /// 最小 XMP 骨架：xmpmeta / rdf:RDF / rdf:Description 与四个命名空间齐全
    /// （lr 是 P1 下一波新增的层级关键词命名空间，缺省也能由 injectNamespaces 补上）。
    private static let emptyXmpDoc = """
    <?xml version="1.0" encoding="UTF-8"?>
    <x:xmpmeta xmlns:x="adobe:ns:meta/">
      <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
        </rdf:Description>
      </rdf:RDF>
    </x:xmpmeta>
    """

}

/// SAX 收集器：收集本宿主关心的字段。支持元素形式与 rdf:Description 属性形式。
private final class SidecarXMLDelegate: NSObject, XMLParserDelegate {
    private static let elementNames: Set<String> = [
        "xmp:Rating", "xmp:Label", "photoshop:Urgency",
        "exif:DateTimeOriginal", "exif:GPSLatitude", "exif:GPSLongitude",
    ]

    /// 当前正在读取的关键词列表归属（dc:subject / lr:hierarchicalSubject）。
    /// 两套列表结构相同（rdf:Bag + rdf:li），用层标记区分，避免两次解析。
    private enum KeywordLayer { case flat, hierarchical }

    // 读侧在 SAX 事件上解析别名，保留原始 XML 和每一层的命名空间作用域。
    // 只有遇到别名或重绑定时才复制映射，常规文档直接使用原标签名。
    private static let canonical = SidecarXMPProvider.prefixForNamespace
    private static let known = Set(canonical.values)
    private var aliases: [String: String] = [:]
    private var scopes: [(depth: Int, aliases: [String: String])] = []
    private var depth = 0

    private func enter(_ attributes: [String: String]) {
        depth += 1
        for (key, uri) in attributes where key.hasPrefix("xmlns:") {
            let prefix = String(key.dropFirst(6))
            let canonical = Self.canonical[uri] ?? (Self.known.contains(prefix) ? "" : prefix)
            let replacement = canonical == prefix ? nil : canonical
            guard aliases[prefix] != replacement else { continue }
            if scopes.last?.depth != depth { scopes.append((depth, aliases)) }
            aliases[prefix] = replacement
        }
    }

    private func resolved(_ name: String) -> String {
        guard !aliases.isEmpty, let colon = name.firstIndex(of: ":"),
              let prefix = aliases[String(name[..<colon])] else { return name }
        return prefix + name[colon...]
    }

    let iptc = IPTCFieldCollector()
    private var keywordLayer: KeywordLayer?
    private var listDepth = 0
    private var currentElement: String?
    private var currentText = ""
    private(set) var result = SidecarXMPProvider.ParsedSidecar()

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        enter(attributeDict)
        let name = resolved(qName ?? elementName)
        let attributes = aliases.isEmpty ? attributeDict : attributeDict.reduce(into: [String: String]()) {
            $0[resolved($1.key)] = $1.value
        }
        iptc.start(name, attributes: attributes)
        if name == "rdf:Description" {
            applyDescriptionAttributes(attributes)
            return
        }
        switch name {
        case "dc:subject":
            keywordLayer = .flat
        case "lr:hierarchicalSubject":
            // P1 下一波 §3.6.3：Lightroom 层级关键词（ImageIO 不回传未知命名空间，
            // 必须自己解析；内嵌读侧同理，见 Embedded/XMPPacketReader.swift）。
            keywordLayer = .hierarchical
        case "rdf:Bag", "rdf:Seq":
            if keywordLayer != nil { listDepth += 1 }
        default:
            if keywordLayer != nil && listDepth > 0 && name == "rdf:li" {
                currentElement = "rdf:li"
                currentText = ""
            } else if Self.elementNames.contains(name) {
                currentElement = name
                currentText = ""
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        iptc.characters(string)
        if currentElement != nil { currentText += string }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = resolved(qName ?? elementName)
        if scopes.last?.depth == depth { aliases = scopes.removeLast().aliases }
        depth -= 1
        iptc.end(name)
        let layer = keywordLayer
        if name == "dc:subject" || name == "lr:hierarchicalSubject" { keywordLayer = nil }
        if name == "rdf:Bag" || name == "rdf:Seq" { listDepth = max(0, listDepth - 1) }
        guard let element = currentElement else { return }
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        currentElement = nil
        currentText = ""
        switch element {
        case "rdf:li":
            if !text.isEmpty {
                switch layer {
                case .hierarchical: result.hierarchicalKeywords.append(text)
                case .flat, .none: result.keywords.append(text)
                }
            }
        case "xmp:Rating":
            if let parsed = Double(text) { result.rating = parsed }
        case "xmp:Label":
            result.label = text
        case "photoshop:Urgency":
            if let parsed = Double(text) { result.urgency = parsed }
        case "exif:DateTimeOriginal":
            if !text.isEmpty { result.dateTaken = text }
        case "exif:GPSLatitude":
            if let parsed = parseGpsCoordinate(text) { result.latitude = parsed }
        case "exif:GPSLongitude":
            if let parsed = parseGpsCoordinate(text) { result.longitude = parsed }
        default:
            break
        }
    }

    /// XMP 紧凑形式：属性直接挂在 rdf:Description 上。
    private func applyDescriptionAttributes(_ attributes: [String: String]) {
        for (key, value) in attributes {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            switch key {
            case "xmp:Rating":
                if let parsed = Double(text) { result.rating = parsed }
            case "xmp:Label":
                result.label = text
            case "photoshop:Urgency":
                if let parsed = Double(text) { result.urgency = parsed }
            default:
                break
            }
        }
    }
}

/// TS: parseGpsCoordinate 的最小等价（"43,30.5N" 分秒格式与纯十进制）。
private func parseGpsCoordinate(_ value: String) -> Double? {
    let trimmed = value.trimmingCharacters(in: .whitespaces)
    let sign: Double = trimmed.hasSuffix("S") || trimmed.hasSuffix("W") ? -1 : 1
    let body = trimmed
        .replacingOccurrences(of: "[NSEW]$", with: "", options: .regularExpression)
        .replacingOccurrences(of: String(UnicodeScalar(0x2212)!), with: "-")
    let parts = body.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    if parts.count == 1 {
        guard let decimal = Double(parts[0]) else { return nil }
        return sign * decimal
    }
    guard parts.count == 2, let degrees = Double(parts[0]), let minutes = Double(parts[1]) else {
        return nil
    }
    let decimal = degrees + minutes / 60
    // TS: 四舍五入到 6 位小数。
    return sign * (decimal * 1_000_000).rounded() / 1_000_000
}
