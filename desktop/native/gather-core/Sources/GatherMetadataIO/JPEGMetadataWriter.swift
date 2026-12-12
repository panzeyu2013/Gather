// desktop/native/gather-core/Sources/GatherMetadataIO/JPEGMetadataWriter.swift
// JPEG 内嵌元数据写入器：XMP（APP1）+ IPTC-IIM（APP13/0x0404）双写，scan 逐字节不动。
//
// 所有写盘路径先校验同目录的临时文件。纯数据重写和分块写入共用 segmentEdits。
import CryptoKit
import Foundation
import GatherAnalysis
import GatherProtocol

struct EmbeddedMetadataWriteReport: Equatable, Sendable {
    let photoPath: String
    let headerBackupPath: String
    let bytesBefore: Int
    let bytesAfter: Int
    let scanDigest: String
    let touchedIIM: Bool
}

enum JPEGMetadataWriterError: Error, Equatable, CustomStringConvertible {
    case backupFailed(String)
    case atomicWriteFailed(String)
    case verificationFailed(String)

    var code: String {
        switch self {
        case .backupFailed: "EMBEDDED_BACKUP_FAILED"
        case .atomicWriteFailed: "EMBEDDED_ATOMIC_WRITE_FAILED"
        case .verificationFailed: "EMBEDDED_WRITE_VERIFICATION_FAILED"
        }
    }

    var description: String {
        switch self {
        case .backupFailed(let reason):
            "EMBEDDED_BACKUP_FAILED: " + reason
        case .atomicWriteFailed(let reason):
            "EMBEDDED_ATOMIC_WRITE_FAILED: " + reason
        case .verificationFailed(let reason):
            "EMBEDDED_WRITE_VERIFICATION_FAILED: " + reason
        }
    }
}

enum JPEGMetadataWriter {

    /// 段编辑结果（XMP 段指令 + APP13 指令 + 是否动过 IIM）。
    /// 两条写盘路径必须从这里取编辑指令，不得各写一份。
    struct SegmentEdits {
        let xmp: JPEGSegmentEdit
        let iptc: JPEGPhotoshopEdit
        let touchedIIM: Bool
    }

    /// 纯数据重写（不做 IO，便于单测与"写到临时文件再校验"的组合）。
    /// 返回新字节与是否动过 IIM。
    static func rewritten(
        data: Data,
        attributes: MetadataWriteAttributes,
        target: String,
        dcSubjectStyle: KeywordDCSubjectStyle = .leaf
    ) throws -> (data: Data, touchedIIM: Bool) {
        try rewritten(
            document: JPEGDocument(data: data), attributes: attributes, target: target,
            dcSubjectStyle: dcSubjectStyle)
    }

    /// 已解析文档的重写：写盘路径不必把整份文件解析两遍。
    static func rewritten(
        document: JPEGDocument,
        attributes: MetadataWriteAttributes,
        target: String,
        dcSubjectStyle: KeywordDCSubjectStyle = .leaf
    ) throws -> (data: Data, touchedIIM: Bool) {
        let edits = try segmentEdits(
            xmpPacket: document.xmpPacket,
            photoshopIRBPayloads: document.photoshopIRBPayloads,
            attributes: attributes,
            target: target,
            dcSubjectStyle: dcSubjectStyle)
        let rebuilt = try document.rebuilding(xmp: edits.xmp, iptc: edits.iptc)
        return (rebuilt, edits.touchedIIM)
    }

    /// 只重建头部（流式快路径）：输出 SOI…SOS 之前的字节，scan 由调用方分块拷贝。
    /// 与 `rewritten(document:)` 走同一份 `segmentEdits`，差别只在是否拼 scan。
    static func rewriteHeader(
        segments: [JPEGSegment],
        attributes: MetadataWriteAttributes,
        target: String,
        dcSubjectStyle: KeywordDCSubjectStyle = .leaf
    ) throws -> (header: Data, touchedIIM: Bool) {
        let edits = try segmentEdits(
            xmpPacket: segments.first(where: \.isXMP)?.xmpPacket,
            photoshopIRBPayloads: segments.compactMap(\.photoshopIRB),
            attributes: attributes,
            target: target,
            dcSubjectStyle: dcSubjectStyle)
        let header = try JPEGHeaderWriter.rebuild(
            segments: segments, xmp: edits.xmp, iptc: edits.iptc)
        return (header, edits.touchedIIM)
    }

    /// 段编辑：XMP 包补丁 + IIM 数据集三态合并。
    /// `xmpPacket` / `photoshopIRBPayloads` 的语义与 `JPEGDocument` 的同名属性一致
    /// （XMP 取首个段、APP13 取全部段）。
    static func segmentEdits(
        xmpPacket: Data?,
        photoshopIRBPayloads: [Data],
        attributes: MetadataWriteAttributes,
        target: String,
        dcSubjectStyle: KeywordDCSubjectStyle = .leaf
    ) throws -> SegmentEdits {
        let packet = try XMPPacketStore.patched(
            existing: xmpPacket, attributes: attributes, target: target,
            dcSubjectStyle: dcSubjectStyle)

        let iimUpdates = IPTCIIMMapping.updates(
            for: attributes.descriptive, keywords: attributes.keywords)
        guard !iimUpdates.isEmpty else {
            return SegmentEdits(xmp: .replace(packet), iptc: .keep, touchedIIM: false)
        }

        // 读侧可以跳过损坏的资源。双写时必须完整解析全部 APP13，防止
        // 把无法解码的 IIM 当成空表覆盖，或留下与新 XMP 矛盾的旧字段。
        var resources = try photoshopIRBPayloads.flatMap { try PhotoshopIRBList.parse($0) }
        var index: Int?
        for i in resources.indices where resources[i].resourceID == PhotoshopIRB.iptcNAA {
            guard index == nil else {
                throw EmbeddedJPEGError.layoutUnsupported("multiple IPTC IIM resources; refusing partial rewrite")
            }
            index = i
        }
        let existing = try index.map { try IPTCIIM.parse(resources[$0].data) } ?? IPTCIIM()
        let updated = try existing.replacing(iimUpdates)
        if let index {
            if updated.isEmpty {
                resources.remove(at: index)
            } else {
                resources[index] = PhotoshopIRB(
                    resourceID: PhotoshopIRB.iptcNAA, name: resources[index].name, data: try updated.encoded())
            }
        } else if !updated.isEmpty {
            resources.append(PhotoshopIRB(
                resourceID: PhotoshopIRB.iptcNAA, name: Data(), data: try updated.encoded()))
        }
        let edit: JPEGPhotoshopEdit = resources.isEmpty ? .remove : .replace(resources)
        return SegmentEdits(xmp: .replace(packet), iptc: edit, touchedIIM: true)
    }

    /// 兼容路径与会话共用分块拷贝。完整的扫描段和 ImageIO 回读均在替换前校验。
    static func write(
        photoPath: String,
        attributes: MetadataWriteAttributes,
        backup: MetadataFileSnapshot? = nil,
        expectedRevision: MetadataFileRevision? = nil,
        keepBackup: Bool = true,
        dcSubjectStyle: KeywordDCSubjectStyle = .leaf,
        beforeInstall: MetadataOutputRecorder? = nil,
        isEmbeddedTarget: @Sendable (String) -> Bool = { _ in true }
    ) async throws -> EmbeddedMetadataWriteReport {
        guard !attributes.isEmpty else {
            throw JPEGMetadataWriterError.verificationFailed("empty attributes")
        }
        let source = try FileHandle(forReadingFrom: URL(fileURLWithPath: photoPath))
        defer { closeQuietly(source) }
        guard let revision = MetadataFileRevision(handle: source) else {
            throw JPEGMetadataWriterError.verificationFailed("cannot stat JPEG")
        }
        if let expectedRevision, revision != expectedRevision {
            throw EmbeddedSessionError.externalConflict("source changed after backup")
        }
        let original = try JPEGSegmentScanner.readHeader(from: source)
        try original.scanner.finish()
        let rewritten = try rewriteHeader(segments: original.scanner.segments, attributes: attributes,
                                          target: photoPath, dcSubjectStyle: dcSubjectStyle)
        var saved = backup
        if let backup {
            try backup.requireUnchanged()
            guard try Data(contentsOf: URL(fileURLWithPath: backup.path)) == original.bytes else {
                throw EmbeddedSessionError.externalConflict("source header changed after backup")
            }
        } else if keepBackup {
            let path = photoPath + ".gather-header-" + UUID().uuidString.lowercased()
            do {
                try original.bytes.write(to: URL(fileURLWithPath: path), options: .atomic)
                saved = try MetadataFileSnapshot(path)
            } catch {
                throw JPEGMetadataWriterError.backupFailed(String(describing: error))
            }
        }

        var hasher = CryptoKit.SHA256()
        var outputHasher = beforeInstall == nil ? nil : CryptoKit.SHA256()
        outputHasher?.update(data: rewritten.header)
        let staged = try stage(for: photoPath, header: rewritten.header, source: source,
                               prefix: original.scanner.scanRemainder) { chunk in
            hasher.update(data: chunk)
            outputHasher?.update(data: chunk)
        }
        let digest = hasher.finalize()
        var installed = false
        defer { if !installed { staged.discard() } }
        do {
            let check = try FileHandle(forReadingFrom: URL(fileURLWithPath: staged.path))
            defer { closeQuietly(check) }
            let written = try JPEGSegmentScanner.readHeader(from: check)
            try written.scanner.finish()
            var readback = CryptoKit.SHA256()
            readback.update(data: written.scanner.scanRemainder)
            while let chunk = try check.read(upToCount: 1 << 20), !chunk.isEmpty {
                readback.update(data: chunk)
            }
            guard written.bytes == rewritten.header, readback.finalize() == digest,
                  staged.revision.size == revision.size + Int64(written.bytes.count - original.bytes.count) else {
                throw JPEGMetadataWriterError.verificationFailed("temporary JPEG mismatch")
            }
            guard let parsed = try await ImageIOExifProvider().parse(filePath: staged.path, isJpeg: true) else {
                throw JPEGMetadataWriterError.verificationFailed("unreadable temporary JPEG")
            }
            var actual = MetadataAttributes.embeddedAttributesFromParse(parsed)
                ?? MetadataWriteAttributes()
            // ImageIO 不识别私有信号和层级关键词。按实际字段验证，避免同名文本造成误判。
            if attributes.triageSignal != nil || attributes.keywords != nil {
                guard let xmp = written.scanner.segments.first(where: \.isXMP)?.xmpPacket,
                      let packet = XMPPacketReader.read(xmpPacket: xmp, photoshopIRBPayloads: []) else {
                    throw JPEGMetadataWriterError.verificationFailed("written XMP packet unreadable")
                }
                actual.triageSignal = packet.triageSignal
                if attributes.keywords != nil {
                    actual.keywords = KeywordCodec.merge(
                        flat: actual.keywords ?? [], hierarchical: packet.hierarchicalKeywords).map(\.serialized)
                }
            }
            try SidecarXMPProvider.verify(
                xmpPath: photoPath, expected: attributes, actual: actual, dcSubjectStyle: dcSubjectStyle)
        } catch let error as JPEGMetadataWriterError {
            throw error
        } catch {
            throw JPEGMetadataWriterError.verificationFailed(String(describing: error))
        }
        guard isEmbeddedTarget(photoPath) else {
            throw EmbeddedSessionError.externalConflict("write target changed during commit")
        }
        if let outputHasher {
            try beforeInstall?(photoPath, jpegDigestHex(outputHasher.finalize()))
        }
        try saved?.requireUnchanged()
        try install(staged, at: photoPath, replacing: revision)
        installed = true
        return EmbeddedMetadataWriteReport(
            photoPath: photoPath, headerBackupPath: saved?.path ?? "",
            bytesBefore: Int(revision.size), bytesAfter: Int(staged.revision.size),
            scanDigest: jpegDigestHex(digest), touchedIIM: rewritten.touchedIIM)
    }

    /// 只允许回滚 XMP 与 Photoshop 资源。即使备份在合法段边界截断，
    /// 或被替换成另一幅图的编码表，也不能把它和现有像素拼在一起。
    static func restore(photoPath: String, headerBackupPath: String) throws {
        guard FileManager.default.fileExists(atPath: headerBackupPath) else {
            throw JPEGMetadataWriterError.backupFailed("missing " + headerBackupPath)
        }
        let header = try Data(contentsOf: URL(fileURLWithPath: headerBackupPath))
        var saved = JPEGSegmentScanner()
        _ = try saved.feed(header)
        guard saved.isCompleteHeader else {
            throw JPEGMetadataWriterError.verificationFailed("invalid JPEG header backup")
        }
        let source = try FileHandle(forReadingFrom: URL(fileURLWithPath: photoPath))
        defer { closeQuietly(source) }
        guard let revision = MetadataFileRevision(handle: source) else {
            throw JPEGMetadataWriterError.verificationFailed("cannot stat JPEG")
        }
        let current = try JPEGSegmentScanner.readHeader(from: source).scanner
        try current.finish()
        func unchanged(_ segment: JPEGSegment) -> Bool { !segment.isXMP && !segment.isPhotoshop }
        guard saved.segments.lazy.filter(unchanged).elementsEqual(current.segments.lazy.filter(unchanged)),
              let offset = current.scanOffset else {
            throw JPEGMetadataWriterError.verificationFailed("JPEG header does not match current image")
        }
        let staged = try stage(for: photoPath, header: header, source: source, prefix: current.scanRemainder)
        guard staged.revision.size == Int64(header.count) + revision.size - offset else {
            staged.discard()
            throw JPEGMetadataWriterError.verificationFailed("incomplete JPEG scan")
        }
        do {
            try install(staged, at: photoPath, replacing: revision)
        } catch {
            staged.discard()
            throw error
        }
    }

    /// 从同一个已打开的原片句柄接续读取，首块包含探测 SOS 时多读的扫描数据。
    static func stage(
        for path: String, header: Data, source: FileHandle, prefix: Data = Data(),
        chunkBytes: Int = 1 << 20, onScan: (Data) -> Void = { _ in }
    ) throws -> MetadataFileSnapshot {
        do {
            return try MetadataFileSnapshot(temporary: temporaryPath(for: path)) { destination in
                try destination.write(contentsOf: header)
                if !prefix.isEmpty {
                    try destination.write(contentsOf: prefix)
                    onScan(prefix)
                }
                while let chunk = try source.read(upToCount: chunkBytes), !chunk.isEmpty {
                    try destination.write(contentsOf: chunk)
                    onScan(chunk)
                }
            }
        } catch {
            throw JPEGMetadataWriterError.atomicWriteFailed(String(describing: error))
        }
    }

    private static func install(
        _ staged: MetadataFileSnapshot, at path: String, replacing revision: MetadataFileRevision
    ) throws {
        do {
            try staged.install(at: path, replacing: revision)
        } catch let error as EmbeddedSessionError {
            throw error
        } catch {
            throw JPEGMetadataWriterError.atomicWriteFailed(String(describing: error))
        }
    }

    /// 同目录临时文件名：与目标同卷才能原子 rename（跨卷会退化成拷贝+删除）。
    static func temporaryPath(for path: String) -> String {
        let directory = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        return (directory as NSString).appendingPathComponent(
            "." + name + ".gather-embedded-" + UUID().uuidString.lowercased())
    }
}
