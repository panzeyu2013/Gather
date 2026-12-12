// desktop/native/gather-core/Sources/GatherMetadataIO/SidecarXMPProvider+IPTCReading.swift
// P1 / IPTC：按 XMPFieldDescriptor 表收集描述性元数据（与写入同一张表，避免读写漂移）。
//
// 读取由同一组 XML 事件驱动关键词、评分和描述字段收集器。
import Foundation
import Synchronization
import GatherProtocol

/// sidecar 读写路径的编译后正则缓存（性能审计 R2）。
///
/// 这些正则出现在逐照片（读）/逐字段（写）路径；旧实现每次调用
/// `NSRegularExpression(pattern:)` 重新编译。NSRegularExpression 创建后不可变，
/// 但未标注 Sendable，故按项目并发约定用 `Synchronization.Mutex` 锁盒子持有
/// （与 `OSAllocatedUnfairLock` 同类的锁盒子写法；不新增 @unchecked Sendable /
/// nonisolated(unsafe)）。匹配也在锁内执行、只把 Sendable 结果带出——不依赖
/// 「正则匹配跨线程安全」这类未写进文档的假设；模式与匹配语义逐字不变。
enum SidecarRegexCache {
    private static let storage = Mutex<[String: NSRegularExpression]>([:])

    // 注意：body 在全局非递归 Mutex 的锁内执行——闭包内禁止再调用 withRegex（会自死锁）。
    // 第二轮评审（CORE-04/R2C-04）：原签名要求 T: Sendable，调用点会返回 [NSRange]；
    // Darwin SDK 是否给 NSRange 标 Sendable 在本机不可证（macOS 编译风险）。Mutex 的
    // withLock 本身不要求返回值 Sendable（工具链接口已确认），故去掉约束，语义不变。
    static func withRegex<T>(
        _ pattern: String,
        options: NSRegularExpression.Options = [],
        _ body: (NSRegularExpression) -> T?
    ) -> T? {
        let key = String(options.rawValue) + "|" + pattern
        return storage.withLock { cache -> T? in
            let compiled: NSRegularExpression
            if let cached = cache[key] {
                compiled = cached
            } else if let fresh = try? NSRegularExpression(pattern: pattern, options: options) {
                cache[key] = fresh
                compiled = fresh
            } else {
                return nil
            }
            return body(compiled)
        }
    }
}

extension SidecarXMPProvider {
    /// 已知命名空间 → 规范前缀（与 XMPFieldDescriptor 表、写入侧共用）。
    private static let canonicalPrefixes: [(uri: String, prefix: String)] = {
        var pairs = XMPFieldDescriptor.all.map { (uri: $0.namespace, prefix: $0.prefix) }
        pairs.append((XMPNamespaces.rdf, "rdf"))
        pairs.append((XMPNamespaces.xmp, "xmp"))
        pairs.append((lrNamespace, "lr"))
        pairs.append((exifNamespace, "exif"))
        pairs.append((XMPNamespaces.gatherTriage, "gather"))
        // 同一命名空间可有几十个字段，每个前缀只需替换一次。
        var namespaces = Set<String>()
        return pairs.filter { namespaces.insert($0.uri).inserted }
    }()

    static let prefixForNamespace = Dictionary(uniqueKeysWithValues: canonicalPrefixes.map { ($0.uri, $0.prefix) })
    private static let namespaceForPrefix = Dictionary(uniqueKeysWithValues: canonicalPrefixes.map { ($0.prefix, $0.uri) })

    /// 文本补丁只处理具有唯一含义的前缀。读侧可逐层恢复绑定，写侧合并多个
    /// Description 后无法保留冲突的命名空间，必须在改动原件前拒绝。
    struct PrefixNormalization {
        var text: String
        var introduced: [(prefix: String, uri: String)]
    }

    static func normalizeKnownPrefixes(_ text: String, xmpPath: String) throws -> PrefixNormalization {
        let original = text as NSString
        let full = NSRange(location: 0, length: original.length)
        // 常规文档只检查声明。发现可能的别名或冲突时才对原文定位，
        // 注释或 CDATA 里的同形字符串由下方的标签扫描排除。
        let needsScan = SidecarRegexCache.withRegex(#"\sxmlns:([\w.-]+)\s*=\s*["']([^"']*)["']"#) { regex in
            regex.matches(in: text, range: full).contains { token in
                let prefix = original.substring(with: token.range(at: 1))
                let uri = original.substring(with: token.range(at: 2))
                if let known = namespaceForPrefix[prefix] { return known != uri }
                return prefixForNamespace[uri] != nil
            }
        }
        if needsScan == false { return PrefixNormalization(text: text, introduced: []) }
        // 外层只选标签，过滤注释、CDATA 和处理指令。引号内的 > 不结束标签。
        let tags = SidecarRegexCache.withRegex(
            #"(?s)<!--.*?-->|<!\[CDATA\[.*?\]\]>|<\?.*?\?>|(<[/\p{L}_](?:[^"'<>]++|"[^"]*"|'[^']*')*>)"#,
            { $0.matches(in: text, range: full).map { $0.range(at: 1) }.filter { $0.location != NSNotFound } })
        // 跳过引号内的属性值，记录声明及真正的元素名和属性名。
        guard let tags, let tokens = SidecarRegexCache.withRegex(
            #"\sxmlns:([\w.-]+)\s*=\s*["']([^"']*)["']|"[^"]*"|'[^']*'|(?:</?|\s)([\w.-]+):"#,
            { regex in tags.flatMap { regex.matches(in: text, range: $0) } })
        else { throw SidecarXMPError.documentUnsupported(xmpPath: xmpPath, reason: "namespace scan failed") }

        var declared: [String: String] = [:]
        var replacements: [String: String] = [:]
        for token in tokens where token.range(at: 1).location != NSNotFound {
            let prefix = original.substring(with: token.range(at: 1))
            let uri = original.substring(with: token.range(at: 2))
            if let known = namespaceForPrefix[prefix], known != uri {
                throw SidecarXMPError.documentUnsupported(xmpPath: xmpPath, reason: "conflicting prefix \(prefix)")
            }
            if let previous = declared[prefix], previous != uri,
               prefixForNamespace[previous] != nil || prefixForNamespace[uri] != nil {
                throw SidecarXMPError.documentUnsupported(xmpPath: xmpPath, reason: "rebound prefix \(prefix)")
            }
            declared[prefix] = uri
            if let canonical = prefixForNamespace[uri], canonical != prefix {
                replacements[prefix] = canonical
            }
        }
        guard !replacements.isEmpty else { return PrefixNormalization(text: text, introduced: []) }
        let result = NSMutableString(string: text)
        var used = Set<String>()
        for token in tokens.reversed() {
            let range = token.range(at: 3)
            guard range.location != NSNotFound,
                  let canonical = replacements[original.substring(with: range)] else { continue }
            result.replaceCharacters(in: range, with: canonical)
            used.insert(canonical)
        }
        let introduced = canonicalPrefixes.compactMap { uri, prefix in
            used.contains(prefix) && declared[prefix] == nil ? (prefix, uri) : nil
        }
        return PrefixNormalization(text: result as String, introduced: introduced)
    }
}

/// 描述性元数据的 SAX 收集器。
final class IPTCFieldCollector {
    private struct Capture {
        let name: String
        let lang: String?
        var text: String
    }

    private static let byQName: [String: XMPFieldDescriptor] = Dictionary(
        uniqueKeysWithValues: XMPFieldDescriptor.all.map { ($0.qname, $0) }
    )
    private static let contactByQName: [String: String] = Dictionary(
        uniqueKeysWithValues: DescriptiveContact.members.map { ($0.qname, $0.key) }
    )

    private var capture: Capture?
    private var listField: DescriptiveField?
    private var listItems: [String] = []
    private var altDefault: String?
    private var altFirst: String?
    /// 是否存在 x-default 槽位（即使为空）：存在即"显式默认值"，不得回退到其它语言。
    private var altHasDefault = false
    /// .text 字段被外部工具写成 Lang Alt 时，按 alt 语义读取，避免串接语言。
    private var textAltField: DescriptiveField?
    private var listDepth = 0
    private var inContact = false
    private var contact = DescriptiveContact()

    private(set) var descriptive = DescriptiveMetadata()
    /// P1 / E：私有命名空间 gather:Triage 的信号（keep / reject）。
    private(set) var triageSignal: String?

    func start(_ name: String, attributes attributeDict: [String: String]) {
        if name == "rdf:Description" {
            // 属性形式：text 字段直接挂属性；contact 成员（CiAdrCity 等）也常以
            // 属性形式出现，必须收集，否则紧凑 XMP 的 contact 会读成 nil 并在
            // 后续结构写入时整块丢成员。
            var attributeContact = DescriptiveContact()
            var hasContactMember = false
            for (key, value) in attributeDict {
                let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if let descriptor = Self.byQName[key], descriptor.shape == .text {
                    descriptive.set(text.isEmpty ? nil : .text(text), for: descriptor.field)
                } else if let memberKey = Self.contactByQName[key] {
                    assign(contact: memberKey, value: text, to: &attributeContact)
                    hasContactMember = true
                }
            }
            if hasContactMember {
                descriptive.contactInfo = (descriptive.contactInfo ?? DescriptiveContact())
                    .merging(attributeContact)
            }
            return
        }
        if name == "gather:Triage" {
            capture = Capture(name: name, lang: nil, text: "")
            return
        }
        if name == "rdf:Alt", let active = capture,
           let descriptor = Self.byQName[active.name], descriptor.shape == .text {
            textAltField = descriptor.field
            capture = nil
            listField = descriptor.field
            listDepth = 1
            listItems = []
            altDefault = nil
            altFirst = nil
            altHasDefault = false
            return
        }
        if name == "rdf:li" {
            if listField != nil {
                capture = Capture(name: "rdf:li", lang: attributeDict["xml:lang"] ?? attributeDict["lang"], text: "")
            }
            return
        }
        if let descriptor = Self.byQName[name] {
            switch descriptor.shape {
            case .text:
                capture = Capture(name: name, lang: nil, text: "")
            case .alt, .bag, .seq:
                if listDepth == 0 {
                    listField = descriptor.field
                    listItems = []
                    altDefault = nil
                    altFirst = nil
                    altHasDefault = false
                }
                listDepth += 1
            case .structure:
                inContact = true
                contact = DescriptiveContact()
            }
            return
        }
        if inContact, Self.contactByQName[name] != nil {
            capture = Capture(name: name, lang: nil, text: "")
        }
    }

    func characters(_ string: String) {
        if capture != nil { capture?.text += string }
    }

    func end(_ name: String) {
        if name == "rdf:Alt", let field = textAltField {
            if altHasDefault {
                if let value = altDefault, !value.isEmpty {
                    descriptive.set(.text(value), for: field)
                }
            } else if let value = altFirst, !value.isEmpty {
                descriptive.set(.text(value), for: field)
            }
            textAltField = nil
            listField = nil
            listDepth = 0
            return
        }

        if var active = capture, active.name == name {
            let text = active.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if name == "gather:Triage" {
                triageSignal = text.isEmpty ? nil : text
            } else if name == "rdf:li" {
                listItems.append(text)
                // 空 li 不是"显式清空"：读成 nil 才能在后续无关写入时保留
                // 其它语言的 rdf:li（否则 whole-element 删除会连翻译一起删）。
                if active.lang == "x-default" {
                    altHasDefault = true
                    if altDefault == nil, !text.isEmpty { altDefault = text }
                }
                if altFirst == nil, !text.isEmpty { altFirst = text }
            } else if Self.byQName[name] != nil {
                descriptive.set(text.isEmpty ? nil : .text(text), for: Self.byQName[name]!.field)
            } else if inContact, let key = Self.contactByQName[name] {
                assign(contact: key, value: text)
            } else if Self.contactByQName[name] != nil, let key = Self.contactByQName[name] {
                assign(contact: key, value: text)
            }
            active.text = ""
            capture = nil
        }

        guard let descriptor = Self.byQName[name] else { return }
        switch descriptor.shape {
        case .alt:
            listDepth = max(0, listDepth - 1)
            if listDepth == 0 {
                if altHasDefault {
                    // x-default 存在但为空 = 显式清空；其它语言保留在文件里但不生效。
                    if let value = altDefault, !value.isEmpty {
                        descriptive.set(.text(value), for: descriptor.field)
                    }
                } else if let value = altFirst, !value.isEmpty {
                    descriptive.set(.text(value), for: descriptor.field)
                }
                listField = nil
            }
        case .bag, .seq:
            listDepth = max(0, listDepth - 1)
            if listDepth == 0 {
                descriptive.set(.list(listItems.filter { !$0.isEmpty }), for: descriptor.field)
                listField = nil
            }
        case .structure:
            // 属性形式与元素形式可能混存（CiEmailWork 属性 + CiAdrCity 元素）：
            // 结构结束时必须成员级合并，整块 set 会把属性成员冲掉。
            // 空结构 = 没有联系人信息（外部工具常留空壳）。**不写字段**：否则
            // mergeAttributes 的 overlay 语义会把 JPEG 内嵌联系人整块抹掉
            // （面板显示"无联系人"，JPEG_EMBEDDED_CLEAR_UNSUPPORTED 也永不触发）。
            // 显式清空走写侧 clearedContactMembers / replaceContact，不靠读侧空结构。
            if !contact.isEmpty {
                let merged = (descriptive.contactInfo ?? DescriptiveContact())
                    .merging(contact)
                descriptive.set(.contact(merged), for: descriptor.field)
            }
            inContact = false
        case .text:
            break
        }
    }

    private func assign(contact key: String, value: String) {
        assign(contact: key, value: value, to: &contact)
    }

    private func assign(contact key: String, value: String, to target: inout DescriptiveContact) {
        let text: String? = value.isEmpty ? nil : value
        switch key {
        case "city": target.city = text
        case "country": target.country = text
        case "address": target.address = text
        case "postalCode": target.postalCode = text
        case "region": target.region = text
        case "email": target.email = text
        case "telephone": target.telephone = text
        case "url": target.url = text
        default: break
        }
    }
}
