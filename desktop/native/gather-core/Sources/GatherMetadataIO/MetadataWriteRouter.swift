// 按目标选择 XMP 侧车或 JPEG 内嵌写入。备份保存完整侧车或 JPEG 头部，
// 写入时复用首次备份和文件版本，并把验证过的完整输出摘要交回交付层。
import Foundation
import os
import GatherAnalysis
import GatherPersistence
import GatherProtocol

enum MetadataWriteRouterError: MetadataCodedError, Equatable, CustomStringConvertible {
    case embeddedWriteFailed(String)
    case externalConflict(String)

    var code: String {
        switch self {
        case .embeddedWriteFailed: "EMBEDDED_WRITE_FAILED"
        case .externalConflict: "XMP_EXTERNAL_EDIT_CONFLICT"
        }
    }

    var xmpPath: String {
        if case .externalConflict(let path) = self { return path }
        return ""
    }

    var description: String {
        switch self {
        case .embeddedWriteFailed(let reason): code + ": " + reason
        case .externalConflict(let path): code + ": " + path
        }
    }
}

final class MetadataWriteRouter: StagedMetadataProvider {
    /// 唯一可变状态收进 OSAllocatedUnfairLock（本身 Sendable），因此本类天然 Sendable，
    /// 不需要 @unchecked。
    private let sidecar: SidecarXMPProvider
    private let modeProvider: @Sendable () -> String
    /// 内嵌写盘的 dc:subject 风格（leaf/path）；sidecar 由 SidecarXMPProvider 自己持有。
    private let dcSubjectStyle: KeywordDCSubjectStyle
    private struct PendingBackup: Sendable {
        let file: MetadataFileSnapshot?
        let target: MetadataTarget
        let revision: MetadataFileRevision?
    }
    private let pendingBackups = OSAllocatedUnfairLock<[String: PendingBackup]>(initialState: [:])

    init(sidecar: SidecarXMPProvider = SidecarXMPProvider(),
         dcSubjectStyle: KeywordDCSubjectStyle = .leaf,
         modeProvider: @escaping @Sendable () -> String = { "sidecar" }) {
        self.sidecar = sidecar
        self.dcSubjectStyle = dcSubjectStyle
        self.modeProvider = modeProvider
    }

    // MARK: - 目标解析

    func target(for photoPath: String) -> MetadataTarget {
        let mode = modeProvider().lowercased()
        let jpeg = MetadataTargetPolicy.isJPEG(photoPath)
        let files = SidecarXMPProvider.resolveFiles(photoPath, checkRaw: jpeg && mode == "auto")
        let kind = MetadataTargetPolicy.resolve(
            photoPath: photoPath, mode: mode,
            sidecarExists: files.preferSidecar,
            isJPEG: jpeg)
        return MetadataTarget(
            photoPath: photoPath, kind: kind,
            writePath: kind == .sidecar ? files.path : photoPath)
    }

    // MARK: - XMPProvider

    func readKeywords(photoPath: String) async throws -> [String] {
        try await readAttributes(photoPath: photoPath).keywords ?? []
    }

    func readAttributes(photoPath: String) async throws -> MetadataWriteAttributes {
        let target = target(for: photoPath)
        switch target.kind {
        case .sidecar:
            return try sidecar.readAttributes(xmpPath: target.writePath)
        case .embedded:
            return try await readEmbedded(photoPath: photoPath)
        }
    }

    func writeAttributes(photoPath: String, attributes: MetadataWriteAttributes) async throws {
        try await writeAttributes(photoPath: photoPath, attributes: attributes, beforeInstall: nil)
    }

    func writeAttributes(
        photoPath: String, attributes: MetadataWriteAttributes, beforeInstall: MetadataOutputRecorder?
    ) async throws {
        let target = target(for: photoPath)
        let pendingBackup = takePendingBackup(for: photoPath)
        if let pendingBackup, pendingBackup.target != target {
            throw MetadataWriteRouterError.externalConflict(pendingBackup.target.writePath)
        }
        switch target.kind {
        case .sidecar:
            let revision = MetadataFileRevision(path: target.writePath)
            if let pendingBackup, pendingBackup.revision != revision {
                throw MetadataWriteRouterError.externalConflict(target.writePath)
            }
            if let file = pendingBackup?.file, MetadataFileRevision(path: file.path) != file.revision {
                throw MetadataWriteRouterError.externalConflict(target.writePath)
            }
            try sidecar.writeAttributes(xmpPath: target.writePath, attributes: attributes,
                                        revision: revision, backup: pendingBackup?.file,
                                        beforeInstall: beforeInstall)
        case .embedded:
            do {
                _ = try await JPEGMetadataWriter.write(
                    photoPath: photoPath, attributes: attributes, backup: pendingBackup?.file,
                    expectedRevision: pendingBackup?.revision, keepBackup: pendingBackup != nil,
                    dcSubjectStyle: dcSubjectStyle, beforeInstall: beforeInstall,
                    isEmbeddedTarget: { self.target(for: $0).kind == .embedded })
            } catch EmbeddedSessionError.externalConflict {
                throw MetadataWriteRouterError.externalConflict(target.writePath)
            } catch {
                throw MetadataWriteRouterError.embeddedWriteFailed(String(describing: error))
            }
        }
    }

    func backup(photoPath: String) async throws -> String {
        let target = target(for: photoPath)
        switch target.kind {
        case .sidecar:
            let revision = MetadataFileRevision(path: target.writePath)
            let backup = try sidecar.backup(xmpPath: target.writePath)
            let file = backup.isEmpty ? nil : try MetadataFileSnapshot(backup)
            pendingBackups.withLock {
                $0[photoPath] = PendingBackup(file: file, target: target, revision: revision)
            }
            return backup
        case .embedded:
            guard FileManager.default.fileExists(atPath: photoPath) else { return "" }
            let backupPath = photoPath + ".gather-header-" + UUID().uuidString.lowercased()
            do {
                let source = try FileHandle(forReadingFrom: URL(fileURLWithPath: photoPath))
                defer { closeQuietly(source) }
                guard let revision = MetadataFileRevision(handle: source) else {
                    throw JPEGMetadataWriterError.backupFailed("cannot stat JPEG")
                }
                let header = try JPEGSegmentScanner.readHeader(from: source)
                try header.scanner.finish()
                try revision.requireUnchanged(at: photoPath)
                try header.bytes.write(to: URL(fileURLWithPath: backupPath), options: .atomic)
                let file = try MetadataFileSnapshot(backupPath)
                pendingBackups.withLock {
                    $0[photoPath] = PendingBackup(file: file, target: target, revision: revision)
                }
            } catch {
                throw MetadataWriteRouterError.embeddedWriteFailed(
                    "header backup failed: " + String(describing: error))
            }
            return backupPath
        }
    }

    func restore(photoPath: String, backupPath: String) async throws {
        // 恢复即消费：不清掉 pending 条目的话，之后一次不带 backup() 的写入会复用
        // 这个已经用过的路径（成功后也不删）→ 原片旁堆积 .gather-header-* 孤儿。
        _ = takePendingBackup(for: photoPath)
        guard !backupPath.isEmpty else { return }
        // 备份后侧车可能才出现。只按备份末尾的类型标记分派，旧行无标记才查当前策略。
        let name = (backupPath as NSString).lastPathComponent
        let embedded = XMPBackupNaming.source(of: name).map { MetadataTargetPolicy.isJPEG($0.base) }
            ?? (target(for: photoPath).kind == .embedded)
        guard embedded else {
            try await sidecar.restore(photoPath: photoPath, backupPath: backupPath)
            return
        }
        do {
            try JPEGMetadataWriter.restore(photoPath: photoPath, headerBackupPath: backupPath)
        } catch {
            throw MetadataWriteRouterError.embeddedWriteFailed(
                "restore failed: " + String(describing: error))
        }
    }

    func fileExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    func removeFile(_ path: String) async throws {
        // 纵深防御：只允许删元数据载体（.xmp）或受控备份名。内嵌模式下 xmpPath 就是
        // 原片，上层守卫（DeliveryTypes / LiveMetadataAPI）一旦漏了就再也拦不住；
        // 这里是最靠近 removeItem 的一道关，宁可多拦。
        let lowered = path.lowercased()
        let isSidecar = lowered.hasSuffix(".xmp")
        // 白名单唯一来源已上移 Protocol（XMPBackupNaming），#1 C5 之后本 target 不再
        // 依赖 GatherDelivery；DeliveryBackupPath 同名函数只是一行转发。
        let isControlledBackup = XMPBackupNaming.isControlledName(path)
        guard isSidecar || isControlledBackup else {
            throw MetadataWriteRouterError.embeddedWriteFailed(
                "refusing to remove a non-metadata path")
        }
        try await sidecar.removeFile(path)
    }

    // MARK: - 内嵌读（内嵌 + sidecar 逐字段合并，sidecar 优先）

    private func readEmbedded(photoPath: String) async throws -> MetadataWriteAttributes {
        let parsed = try await ImageIOExifProvider().parse(filePath: photoPath, isJpeg: true)
        var embedded = parsed.flatMap(MetadataAttributes.embeddedAttributesFromParse)
            ?? MetadataWriteAttributes()
        // P1-1：内嵌 XMP 才是层级关键词的真相源。ImageIO 只返回 dc:subject/IIM 的
        // **扁平**列表，不返回 lr:hierarchicalSubject；只用它当基线的话，写侧
        // patchDocument 会从 attributes.keywords 反推两套列表，把原有层级拍平成单段
        // （Lightroom/Bridge 的层级关键词静默丢失）。这里用与快路径同一个扫描器
        // 读一遍头部交给 XMPPacketReader；读不到/超限就保持 ImageIO 基线不动
        // ——"读不到就不改"比猜一个更安全。
        if let fromXMP = Self.readEmbeddedXMPAttributes(photoPath: photoPath) {
            // keywords 是整体覆盖（XMP 的 dc + lr 已在 reader 里合并成路径列表），
            // 其余字段 XMP 优先、nil 回退内嵌。
            embedded = MetadataAttributes.mergeAttributes(embedded, fromXMP)
        }
        // 内嵌目标也允许存在外部 .xmp（策略上不会走到这里，但直接调用 readAttributes
        // 时仍要给出有效值）。合并规则与 MetadataService 一致：sidecar 逐字段覆盖。
        let sidecarPath = SidecarXMPProvider.resolveSidecarPath(photoPath)
        guard FileManager.default.fileExists(atPath: sidecarPath) else { return embedded }
        let overlay: MetadataWriteAttributes
        do {
            overlay = try await sidecar.readAttributes(photoPath: photoPath)
        } catch {
            GatherLogger.log(
                "router sidecar overlay read failed (path token=\(TSPath.basename(photoPath))): \(error)",
                level: .debug)
            return embedded
        }
        // 合并表唯一实现在 core（以前这里抄了一份，漏了三个字段）。
        return MetadataAttributes.mergeAttributes(embedded, overlay)
    }

    /// 只读头部（到 SOS 或快路径同一个 4MiB 上限），交给 XMPPacketReader 解析内嵌属性。
    ///
    /// 为什么不用 ImageIO：CGImageProperties 不暴露 lr 命名空间，层级关键词读不出来。
    /// 为什么不用 `EmbeddedJPEGSession.open`：那会顺带做整文件哈希与快照，读路径不需要。
    /// 可见性：internal（`MetadataWriteRouterReadTests` 直接测它；本模块外的调用方没有）。
    static func readEmbeddedXMPAttributes(photoPath: String) -> MetadataWriteAttributes? {
        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: photoPath))
            defer { closeQuietly(handle) }
            let segments = try JPEGSegmentScanner.readHeader(
                from: handle, limit: EmbeddedJPEGSession.headerLimit).scanner.segments
            guard segments.contains(where: \.isXMP) else { return nil }
            return XMPPacketReader.attributes(segments: segments)
        } catch {
            return nil
        }
    }

    // MARK: - pending 备份表

    private func takePendingBackup(for photoPath: String) -> PendingBackup? {
        pendingBackups.withLock { $0.removeValue(forKey: photoPath) }
    }
}
