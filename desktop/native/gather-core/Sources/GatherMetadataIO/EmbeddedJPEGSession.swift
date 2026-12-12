// desktop/native/gather-core/Sources/GatherMetadataIO/EmbeddedJPEGSession.swift
// 内嵌 JPEG 写回的"一次打开、两次顺序遍历"会话（plan §3.2）。
//
// 旧路径一次写回要读 6–8 遍整文件（写前指纹 / 备份 / ImageIO 读属性 / Data 读全文 /
// 写后校验 / ImageIO 再解析 / 写后指纹 / 写后回读），峰值内存 4–6 × 文件。
// 本会话把它收敛成：
//   快照（open）：1 次顺序遍历 —— 段扫描 + 全文件 SHA-256 + 扫描段 SHA-256 + 读属性
//   提交（commit）：写头部 + 1 次顺序遍历拷贝扫描段（同时算输出 SHA 与扫描 SHA）
// 内存只有：头部（≤4MiB）+ 1MiB 块 + 重建头部，与文件大小无关。
//
// 提交顺序（校验全部前移到替换之前，因此没有回滚路径）：
//   1. 重建头部（与旧路径共用 JPEGMetadataWriter.segmentEdits）
//   2. 同目录临时文件写头部 → 分块拷贝扫描段（同时算两个 hasher）→ fsync
//   3. 替换前校验：扫描摘要一致 + 临时文件 size 正确 + 头部回读跑 XMPPacketReader
//      与 SidecarXMPProvider.verify 逐字段一致 + 原文件身份与版本未变
//   4. replaceItemAt（保留权限/ACL/xattr）
//   5. fingerprintAfter = "<新 size>:<新 mtimeMs>:<输出 SHA>"（不重读）
// 任何一步失败：只删临时文件，原片一个字节都没动。
import CryptoKit
import Foundation
import GatherPersistence
import GatherProtocol

/// 观测/故障注入钩子（生产为空；测试用它断言读放大与崩溃点）。
public struct EmbeddedJPEGSessionHooks: Sendable {
    /// 每读到一块字节回调一次（快照与提交两条遍历都算）。
    public var onReadBytes: (@Sendable (Int) -> Void)?
    /// 替换前校验前调用；抛错 = 模拟"校验失败"崩溃点（原文件不得被改）。
    public var beforeVerification: (@Sendable () throws -> Void)?
    /// 原子替换前调用；抛错 = 模拟"替换前失败"崩溃点（原文件不得被改）。
    public var beforeInstall: (@Sendable () throws -> Void)?

    public init(
        onReadBytes: (@Sendable (Int) -> Void)? = nil,
        beforeVerification: (@Sendable () throws -> Void)? = nil,
        beforeInstall: (@Sendable () throws -> Void)? = nil
    ) {
        self.onReadBytes = onReadBytes
        self.beforeVerification = beforeVerification
        self.beforeInstall = beforeInstall
    }
}

/// 快路径的稳定错误码（对齐 EmbeddedJPEGError / SidecarXMPError 的形态）。
enum EmbeddedSessionError: Error, Equatable, CustomStringConvertible, MetadataCodedError {
    case backupFailed(String)
    case atomicWriteFailed(String)
    case verificationFailed(String)
    /// 拷贝扫描段期间源文件被改（扫描摘要不一致 / size·mtime 变化）。
    case externalConflict(String)
    case alreadyClosed

    var code: String {
        switch self {
        case .backupFailed: "EMBEDDED_BACKUP_FAILED"
        case .atomicWriteFailed: "EMBEDDED_ATOMIC_WRITE_FAILED"
        case .verificationFailed: "EMBEDDED_WRITE_VERIFICATION_FAILED"
        case .externalConflict: "XMP_EXTERNAL_EDIT_CONFLICT"
        case .alreadyClosed: "EMBEDDED_SESSION_CLOSED"
        }
    }

    /// 会话不知道交付层用的 xmpPath 键：留空让 MetadataWritebackFailure 用调用方的路径。
    var xmpPath: String { "" }

    var description: String {
        switch self {
        case .backupFailed(let reason):
            "EMBEDDED_BACKUP_FAILED: " + reason
        case .atomicWriteFailed(let reason):
            "EMBEDDED_ATOMIC_WRITE_FAILED: " + reason
        case .verificationFailed(let reason):
            "EMBEDDED_WRITE_VERIFICATION_FAILED: " + reason
        case .externalConflict(let reason):
            "XMP_EXTERNAL_EDIT_CONFLICT: " + reason
        case .alreadyClosed:
            "EMBEDDED_SESSION_CLOSED"
        }
    }
}

/// 内嵌目标的会话工厂。
///
/// 返回 nil = "不是内嵌目标/不支持"：WritebackService 回退旧路径（逐字节不变）。
/// 生产装配（Core.swift）只需要给 isEmbeddedTarget（写目标解析器判 kind == .embedded），
/// 其余收紧条件（非 JPEG / 已存在 sidecar / 非普通文件）由工厂自己判断：
/// - sidecar 存在时旧路径的读取会叠加 .xmp 覆盖（router.readEmbedded 语义），
///   快路径不做这个合并，因此必须交回旧路径，否则读到的基线与旧路径不一致。
public struct EmbeddedJPEGSessionFactory: MetadataRewriteSessionFactory {
    private let isEmbeddedTarget: @Sendable (String) -> Bool
    private let isEnabled: @Sendable () -> Bool
    private let chunkBytes: Int
    private let hooks: EmbeddedJPEGSessionHooks
    private let dcSubjectStyle: KeywordDCSubjectStyle

    public init(
        isEmbeddedTarget: @escaping @Sendable (String) -> Bool,
        isEnabled: @escaping @Sendable () -> Bool = { true },
        chunkBytes: Int = 1 << 20,
        dcSubjectStyle: KeywordDCSubjectStyle = .leaf,
        hooks: EmbeddedJPEGSessionHooks = .init()
    ) {
        self.isEmbeddedTarget = isEmbeddedTarget
        self.isEnabled = isEnabled
        self.chunkBytes = chunkBytes
        self.dcSubjectStyle = dcSubjectStyle
        self.hooks = hooks
    }

    public func open(photoPath: String) async throws -> (any MetadataRewriteSession)? {
        guard isEnabled() else { return nil }
        guard MetadataTargetPolicy.isJPEG(photoPath) else { return nil }
        guard isEmbeddedTarget(photoPath) else { return nil }
        // 工厂也可以由非 router 的调用方构造，同名侧车（含断链）始终排除。
        guard !SidecarXMPProvider.resolveFiles(photoPath, checkRaw: false).preferSidecar else { return nil }
        return EmbeddedJPEGSession.open(
            photoPath: photoPath, chunkBytes: chunkBytes,
            dcSubjectStyle: dcSubjectStyle, hooks: hooks, isEmbeddedTarget: isEmbeddedTarget)
    }
}

/// 一个已经打开的内嵌目标（快照完成、尚未写盘）。
actor EmbeddedJPEGSession: MetadataRewriteSession {
    /// 头部（SOI…SOS）字节上限：超过就不做快路径（旧路径没有这个限制，回退即可）。
    static let headerLimit: Int64 = 4 << 20

    nonisolated let photoPath: String
    nonisolated let fingerprintBefore: String
    nonisolated let attributes: MetadataWriteAttributes
    nonisolated let headerByteCount: Int
    /// dc:subject 写盘风格（leaf/path），与 sidecar 共用同一设置。
    nonisolated let dcSubjectStyle: KeywordDCSubjectStyle
    /// lr:hierarchicalSubject（W3 关键词域读取层级；协议面不暴露）。
    nonisolated let hierarchicalKeywords: [String]

    /// 不可变的打开时快照。
    private let segments: [JPEGSegment]
    /// 原始头部字节（备份用；≤4MiB）。
    private let header: Data
    private let scanOffset: Int64
    /// 写前扫描段 SHA-256（写后必须相等）。
    private let scanDigest: String
    private let revision: MetadataFileRevision
    private let isEmbeddedTarget: @Sendable (String) -> Bool
    private let chunkBytes: Int
    private let hooks: EmbeddedJPEGSessionHooks
    // 同一会话的三个操作均无挂起点。不同照片独立执行，不持有跨文件的锁。
    private var closed = false
    private var pendingBackup: MetadataFileSnapshot?

    private init(
        photoPath: String,
        fingerprintBefore: String,
        attributes: MetadataWriteAttributes,
        header: Data,
        segments: [JPEGSegment],
        scanOffset: Int64,
        scanDigest: String,
        revision: MetadataFileRevision,
        chunkBytes: Int,
        dcSubjectStyle: KeywordDCSubjectStyle,
        hooks: EmbeddedJPEGSessionHooks,
        isEmbeddedTarget: @escaping @Sendable (String) -> Bool,
        hierarchicalKeywords: [String]
    ) {
        self.photoPath = photoPath
        self.fingerprintBefore = fingerprintBefore
        self.attributes = attributes
        self.header = header
        self.segments = segments
        self.scanOffset = scanOffset
        self.scanDigest = scanDigest
        self.revision = revision
        self.chunkBytes = max(4096, chunkBytes)
        self.dcSubjectStyle = dcSubjectStyle
        self.hooks = hooks
        self.isEmbeddedTarget = isEmbeddedTarget
        self.hierarchicalKeywords = hierarchicalKeywords
        self.headerByteCount = Int(scanOffset)
    }

    // MARK: - 快照（一次顺序遍历）

    /// 打开并快照。返回 nil = 这个文件不该走快路径（非 JPEG/截断/头部过大/XMP 包坏），
    /// 由调用方回退旧路径：快路径的任何"不支持"都不得让原本能写成功的写回失败。
    static func open(
        photoPath: String,
        chunkBytes: Int,
        dcSubjectStyle: KeywordDCSubjectStyle = .leaf,
        hooks: EmbeddedJPEGSessionHooks,
        isEmbeddedTarget: @escaping @Sendable (String) -> Bool = { _ in true }
    ) -> EmbeddedJPEGSession? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: photoPath))
        } catch {
            GatherLogger.log(
                "embedded session open failed (path token=\(TSPath.basename(photoPath))): \(error)",
                level: .debug)
            return nil
        }
        defer { closeQuietly(handle) }
        guard let statBefore = MetadataFileRevision(handle: handle), statBefore.size > 0 else { return nil }

        let chunk = max(4096, chunkBytes)
        var scanner = JPEGSegmentScanner()
        var fullHasher = CryptoKit.SHA256()
        var scanHasher: CryptoKit.SHA256?
        var header = Data()
        var readBytes: Int64 = 0
        while true {
            let buffer: Data
            do {
                buffer = try handle.read(upToCount: chunk) ?? Data()
            } catch {
                GatherLogger.log(
                    "embedded session read failed (path token=\(TSPath.basename(photoPath))): \(error)",
                    level: .debug)
                return nil
            }
            if buffer.isEmpty { break }
            fullHasher.update(data: buffer)
            readBytes += Int64(buffer.count)
            hooks.onReadBytes?(buffer.count)
            if scanHasher != nil {
                scanHasher?.update(data: buffer)
                continue
            }
            header.append(buffer)
            do {
                if try scanner.feed(buffer) {
                    guard let offset = scanner.scanOffset, Int64(header.count) >= offset,
                          offset <= headerLimit else {
                        // 头部超过预算：不做快路径（旧路径没有这个上限，回退即可）。
                        return nil
                    }
                    // 头部只保留到 SOS 之前（chunk 里多读的扫描段字节交给 scanRemainder）。
                    header = header.prefix(Int(offset))
                    var hasher = CryptoKit.SHA256()
                    hasher.update(data: scanner.scanRemainder)
                    scanHasher = hasher
                } else if Int64(header.count) > headerLimit {
                    GatherLogger.log(
                        "embedded session skipped: header > 4MiB (path token=\(TSPath.basename(photoPath)))",
                        level: .debug)
                    return nil
                }
            } catch {
                GatherLogger.log(
                    "embedded session layout unsupported (path token=\(TSPath.basename(photoPath))): \(error)",
                    level: .debug)
                return nil
            }
        }
        // 读到 EOF 仍未到达 SOS / 读的字节数与 stat 不一致（读期间被改）→ 回退旧路径。
        guard let scanHasher, readBytes == statBefore.size else { return nil }
        let headerSegments = scanner.segments
        guard let reading = XMPPacketReader.read(
            xmpPacket: headerSegments.first(where: \.isXMP)?.xmpPacket,
            photoshopIRBPayloads: headerSegments.compactMap(\.photoshopIRB)
        ) else {
            // XMP 包不可解析：交给 ImageIO 旧路径（并留痕便于定位异常文件）。
            GatherLogger.log(
                "embedded session fallback: XMP packet unreadable (path token=\(TSPath.basename(photoPath)))",
                level: .debug)
            return nil
        }
        let mtimeRounded = Int64(statBefore.mtimeMs.rounded())
        return EmbeddedJPEGSession(
            photoPath: photoPath,
            fingerprintBefore: "\(statBefore.size):\(mtimeRounded):\(jpegDigestHex(fullHasher.finalize()))",
            attributes: reading.attributes,
            header: header,
            segments: headerSegments,
            scanOffset: Int64(header.count),
            scanDigest: jpegDigestHex(scanHasher.finalize()),
            revision: statBefore,
            chunkBytes: chunk,
            dcSubjectStyle: dcSubjectStyle,
            hooks: hooks,
            isEmbeddedTarget: isEmbeddedTarget,
            hierarchicalKeywords: reading.hierarchicalKeywords)
    }

    // MARK: - MetadataRewriteSession

    /// 头部备份（幂等）。与旧路径同一个命名前缀（交付层/恢复按前缀认种类）。
    func writeHeaderBackup() async throws -> String {
        guard !closed else { throw EmbeddedSessionError.alreadyClosed }
        if let pendingBackup {
            try pendingBackup.requireUnchanged()
            return pendingBackup.path
        }
        let path = photoPath + ".gather-header-" + UUID().uuidString.lowercased()
        do {
            // 原子写：中途失败只留临时文件，不会留下"SOI 开头但被截断"的坏备份
            // 被 restore 当成本次写入的还原点。
            try header.write(to: URL(fileURLWithPath: path), options: .atomic)
            pendingBackup = try MetadataFileSnapshot(path)
        } catch {
            throw EmbeddedSessionError.backupFailed(String(describing: error))
        }
        return path
    }

    func commit(_ attributes: MetadataWriteAttributes) async throws -> MetadataRewriteReport {
        guard !closed else { throw EmbeddedSessionError.alreadyClosed }
        closed = true
        let report = try performCommit(attributes)
        // 成功后备份归交付记录所有。失败时保留至显式 abort，供交付层重试。
        pendingBackup = nil
        return report
    }

    func abort() async {
        closed = true
        pendingBackup?.discard()
        pendingBackup = nil
    }

    private func performCommit(_ attributes: MetadataWriteAttributes) throws -> MetadataRewriteReport {
        // 与旧路径同一个守卫：空属性不写盘（避免写出只有骨架的 XMP）。
        guard !attributes.isEmpty else {
            throw EmbeddedSessionError.verificationFailed("empty attributes")
        }
        // 1) 新头部（与旧路径共用段编辑逻辑）
        let rebuilt = try JPEGMetadataWriter.rewriteHeader(
            segments: segments, attributes: attributes, target: photoPath,
            dcSubjectStyle: dcSubjectStyle)

        // 2) 临时文件：头部 + 流式拷贝扫描段（同时算输出 SHA 与扫描 SHA）
        var outputHasher = CryptoKit.SHA256()
        var scanHasher = CryptoKit.SHA256()
        outputHasher.update(data: rebuilt.header)
        let staged: MetadataFileSnapshot
        do {
            let source = try FileHandle(forReadingFrom: URL(fileURLWithPath: photoPath))
            defer { closeQuietly(source) }
            guard MetadataFileRevision(handle: source) == revision else {
                throw EmbeddedSessionError.externalConflict("source changed before copy")
            }
            try source.seek(toOffset: UInt64(scanOffset))
            let onReadBytes = hooks.onReadBytes
            staged = try JPEGMetadataWriter.stage(
                for: photoPath, header: rebuilt.header, source: source, chunkBytes: chunkBytes
            ) { chunk in
                outputHasher.update(data: chunk)
                scanHasher.update(data: chunk)
                onReadBytes?(chunk.count)
            }
        } catch JPEGMetadataWriterError.atomicWriteFailed(let reason) {
            throw EmbeddedSessionError.atomicWriteFailed(reason)
        } catch let error as EmbeddedSessionError {
            throw error
        } catch {
            throw EmbeddedSessionError.atomicWriteFailed(String(describing: error))
        }
        var installed = false
        defer { if !installed { staged.discard() } }

        // 3) 只回读临时头部，扫描段的散列在写入时计算。
        try hooks.beforeVerification?()
        let bytesAfter = Int64(rebuilt.header.count) + revision.size - scanOffset
        guard staged.revision.size == bytesAfter, jpegDigestHex(scanHasher.finalize()) == scanDigest else {
            throw EmbeddedSessionError.externalConflict("scan bytes changed during copy")
        }
        try verifyTemporary(staged.path, header: rebuilt.header, attributes: attributes)
        try hooks.beforeInstall?()
        guard isEmbeddedTarget(photoPath) else {
            throw EmbeddedSessionError.externalConflict("write target changed during commit")
        }
        try pendingBackup?.requireUnchanged()

        // 4) 复核临时文件和原片后原子替换。
        do {
            try staged.install(at: photoPath, replacing: revision)
        } catch let conflict as EmbeddedSessionError {
            throw conflict
        } catch {
            throw EmbeddedSessionError.atomicWriteFailed(String(describing: error))
        }
        installed = true

        // 5) 写后指纹：size/mtime 取替换后的 stat，SHA 用第 2 步已算出的输出摘要（不重读）
        let statAfter = tsStat(photoPath)
        let fingerprintAfter: String
        if let statAfter {
            fingerprintAfter = "\(statAfter.size):\(Int64(statAfter.mtimeMs.rounded())):"
                + jpegDigestHex(outputHasher.finalize())
        } else {
            // 替换已成功但 stat 失败：指纹留给调用方回退计算（不谎报大小）。
            fingerprintAfter = ""
        }
        return MetadataRewriteReport(
            bytesBefore: revision.size,
            bytesAfter: statAfter?.size ?? bytesAfter,
            fingerprintAfter: fingerprintAfter,
            scanDigest: scanDigest,
            touchedIIM: rebuilt.touchedIIM,
            headerBackupPath: pendingBackup?.path ?? "")
    }

    private func verifyTemporary(_ path: String, header: Data, attributes: MetadataWriteAttributes) throws {
        var scanner = JPEGSegmentScanner()
        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { closeQuietly(handle) }
            guard let written = try handle.read(upToCount: header.count), written == header,
                  try !scanner.feed(written), scanner.isCompleteHeader else {
                throw EmbeddedSessionError.verificationFailed("temporary header mismatch")
            }
        } catch let error as EmbeddedSessionError {
            throw error
        } catch {
            throw EmbeddedSessionError.verificationFailed(String(describing: error))
        }
        guard let actual = XMPPacketReader.attributes(segments: scanner.segments) else {
            throw EmbeddedSessionError.verificationFailed("written XMP packet unreadable")
        }
        // 与旧路径同一份逐字段校验（rating/label/keywords/descriptive/triageSignal）。
        try SidecarXMPProvider.verify(
            xmpPath: photoPath, expected: attributes, actual: actual, dcSubjectStyle: dcSubjectStyle)
    }
}

private let hexDigits = Array("0123456789abcdef".utf8)

func jpegDigestHex(_ digest: CryptoKit.SHA256.Digest) -> String {
    var bytes = [UInt8]()
    bytes.reserveCapacity(64)
    for byte in digest {
        bytes.append(hexDigits[Int(byte >> 4)])
        bytes.append(hexDigits[Int(byte & 15)])
    }
    return String(decoding: bytes, as: UTF8.self)
}

func closeQuietly(_ handle: FileHandle) {
    do {
        try handle.close()
    } catch {
        GatherLogger.log("embedded session close failed: \(error)", level: .debug)
    }
}
