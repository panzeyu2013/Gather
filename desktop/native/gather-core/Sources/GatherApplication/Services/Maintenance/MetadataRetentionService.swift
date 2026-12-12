// desktop/native/gather-core/Sources/GatherApplication/Services/Maintenance/MetadataRetentionService.swift
// 保留期维护只结束已确认且到期的交付。未确认、写入失败、遗漏回执的交付
// 保留给用户处理。文件消失也可能是改名、离线或权限变更，不能据此清除备份。
// 带备份的交付统一经过 DeliveryCoordinator 的修订校验、删除事务与失败回放。
// 无备份、无写入记录的超龄占位和文件系统孤儿只由后台维护清理。
import Foundation
import GatherProtocol
import GatherPersistence
import GatherDelivery

// MARK: - 策略与结果

/// 回收策略（设置页/后台任务/测试共用）。
public struct MetadataRetentionPolicy: Sendable, Equatable {
    /// 已确认交付的保留天数（0 = "立刻可回收"，配合 isEnabled 使用）。
    public var retentionDays: Int
    /// 是否按保留期回收。设置项 metadata_backup_retention_days=0 表示"不自动删"，
    /// 调用方据此传 false；手动"立即清理"传 true（retentionDays 可保持 0）。
    public var isEnabled: Bool
    /// 单次最多处理的交付数。
    public var batchLimit: Int
    /// 手动"立即清理"：显式忽略 C1 reload-ack 门禁（默认 false = 遵守门禁）。
    public var ignoreReloadAck: Bool
    /// 是否扫描孤儿备份（默认开；测试可关掉以便只断言行/备份对）。
    public var includeOrphanBackups: Bool

    public init(
        retentionDays: Int = 7,
        isEnabled: Bool = true,
        batchLimit: Int = 200,
        ignoreReloadAck: Bool = false,
        includeOrphanBackups: Bool = true
    ) {
        self.retentionDays = retentionDays
        self.isEnabled = isEnabled
        self.batchLimit = batchLimit
        self.ignoreReloadAck = ignoreReloadAck
        self.includeOrphanBackups = includeOrphanBackups
    }

    /// 从设置读（metadata_backup_retention_days；0 = 关闭自动回收）。
    public static func fromSettings(
        _ settings: any SettingsReading,
        ignoreReloadAck: Bool = false
    ) -> MetadataRetentionPolicy {
        let days = max(0, settings.int(.metadataBackupRetentionDays))
        return MetadataRetentionPolicy(
            retentionDays: days,
            isEnabled: days > 0,
            ignoreReloadAck: ignoreReloadAck
        )
    }

    /// 手动"立即清理"：忽略保留期与 C1 门禁（用户显式动作）。
    public static let immediate = MetadataRetentionPolicy(
        retentionDays: 0,
        isEnabled: true,
        ignoreReloadAck: true,
        includeOrphanBackups: false
    )
}

/// 一次回收的结果（设置页/日志/后台 job 的摘要）。
public struct MetadataRetentionResult: Sendable, Equatable {
    /// 进入保留期候选的交付数。
    public var scanned: Int
    /// 行 + 备份都删掉的交付数。
    public var deletedDeliveries: Int
    /// 只删了本模块 item、行/备份保留的交付数（共享文件还有其它模块 item）。
    public var retainedDeliveries: Int
    /// 因未 ack / 未确认 / 有未完成 intent 等原因跳过的数量。
    public var skipped: Int
    public var errors: [String]
    public var orphanBackupsDeleted: Int
    /// 崩溃残留的内嵌写回临时文件（`.<photo>.gather-embedded-<uuid>`）被删数；
    /// 与 orphanBackupsDeleted 分开计数：它们不是备份，不能进撤销点统计（C6）。
    public var embeddedTempsDeleted: Int
    public var emptyRowsDeleted: Int
    public var backupBytesFreed: Int64

    public init(
        scanned: Int = 0,
        deletedDeliveries: Int = 0,
        retainedDeliveries: Int = 0,
        skipped: Int = 0,
        errors: [String] = [],
        orphanBackupsDeleted: Int = 0,
        embeddedTempsDeleted: Int = 0,
        emptyRowsDeleted: Int = 0,
        backupBytesFreed: Int64 = 0
    ) {
        self.scanned = scanned
        self.deletedDeliveries = deletedDeliveries
        self.retainedDeliveries = retainedDeliveries
        self.skipped = skipped
        self.errors = errors
        self.orphanBackupsDeleted = orphanBackupsDeleted
        self.embeddedTempsDeleted = embeddedTempsDeleted
        self.emptyRowsDeleted = emptyRowsDeleted
        self.backupBytesFreed = backupBytesFreed
    }
}

// MARK: - 服务

public struct MetadataRetentionService: Sendable {
    /// 零 item 行的最小年龄：mirror/legacy 写路径可能"先建行、后插 item"（两个事务），
    /// 一小时内不动，避免把正要写入的交付当孤儿删掉。
    static let emptyRowMinimumAgeSeconds: TimeInterval = 3600
    /// 孤儿备份的最小年龄（mtime 早于 24h）。
    static let orphanBackupMinimumAgeSeconds: TimeInterval = 86_400

    private let lifecycle: any MetadataRetentionStore
    private let coordinator: DeliveryCoordinator
    private let now: @Sendable () -> Date

    public init(
        lifecycle: any MetadataRetentionStore,
        coordinator: DeliveryCoordinator,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.lifecycle = lifecycle
        self.coordinator = coordinator
        self.now = now
    }

    // MARK: - 入口

    /// 跑一遍回收（幂等；重复跑只会处理剩下的候选）。
    ///
    /// - Parameter sessionId: 会话作用域（P1-2）。nil = 全局（后台 24h job 只走这条，
    ///   别把后台回收锁进某一个会话）；非 nil = 只处理与该会话关联的交付。
    public func run(
        policy: MetadataRetentionPolicy,
        sessionId: String? = nil,
        batch: DeliveryBatch? = nil
    ) async -> MetadataRetentionResult {
        guard policy.isEnabled, !Task.isCancelled else { return MetadataRetentionResult() }
        // 只有显式 nil 可触发全库维护。会话 ID 错误时不能扩大清理范围。
        if let sessionId, sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return MetadataRetentionResult(errors: ["INVALID_PARAM: sessionId"])
        }
        if let batch {
            do {
                guard let sessionId, policy.retentionDays == 0 else {
                    return MetadataRetentionResult(errors: ["INVALID_PARAM: batch"])
                }
                try coordinator.reloads.read(sessionId: sessionId, automatic: coordinator.reloadAckGateEnabled) {
                    current, _ in
                    guard current == batch else {
                        throw GatherError.invalidParameter(field: "batch", reason: "交付批次或目标已变化，请刷新后重试")
                    }
                }
            } catch {
                return MetadataRetentionResult(errors: [String(describing: error)])
            }
        }
        let limit = max(1, policy.batchLimit)
        var result = await retainExpired(policy: policy, limit: limit, sessionId: sessionId, batch: batch)
        if policy.retentionDays > 0, !Task.isCancelled {
            let cutoff = isoString(now().addingTimeInterval(-Self.emptyRowMinimumAgeSeconds))
            do {
                result.emptyRowsDeleted = try lifecycle.deleteAbandonedRows(
                    cutoff: cutoff, limit: limit, sessionId: sessionId)
            } catch {
                result.errors.append("METADATA_RETENTION_EMPTY_DELETE_FAILED: \(error)")
            }
            if policy.includeOrphanBackups, !Task.isCancelled {
                await purgeOrphanBackups(sessionId: sessionId, result: &result)
            }
        }

        GatherLogger.log(
            "trace=gc/deletions phase=summary scanned=\(result.scanned) "
                + "deleted=\(result.deletedDeliveries) retained=\(result.retainedDeliveries) "
                + "skipped=\(result.skipped) "
                + "orphan_backups=\(result.orphanBackupsDeleted) "
                + "embedded_temps=\(result.embeddedTempsDeleted) "
                + "empty_rows=\(result.emptyRowsDeleted) "
                + "errors=\(result.errors.count)",
            level: .info)
        return result
    }

    // MARK: - 已确认交付

    private func retainExpired(
        policy: MetadataRetentionPolicy,
        limit: Int,
        sessionId: String?,
        batch: DeliveryBatch?
    ) async -> MetadataRetentionResult {
        var result = MetadataRetentionResult()
        let cutoff = isoString(now().addingTimeInterval(-Double(max(0, policy.retentionDays)) * 86_400))
        do {
            // 仅进入收尾的交付占用额度。旧的离线记录或缺失的回执不应永久挡住后面的交付。
            var cursor: MetadataRetentionCandidate.Cursor?
            var remaining = limit
            while remaining > 0 && !Task.isCancelled {
                let candidates = try lifecycle.expiredCandidates(
                    cutoff: cutoff, limit: limit, sessionId: sessionId, after: cursor)
                for candidate in candidates {
                    guard remaining > 0, !Task.isCancelled else { return result }
                    result.scanned += 1
                    if let batch, batch.revisions[candidate.row.id] != candidate.row.revision {
                        result.skipped += 1
                        continue
                    }
                    let blocked = !policy.ignoreReloadAck &&
                        candidate.unackedTarget?.requiresReload(coordinator.reloadAckGateEnabled) == true
                    guard !blocked, FileManager.default.fileExists(atPath: candidate.xmpPath) else {
                        result.skipped += 1
                        continue
                    }
                    remaining -= 1
                    let summary = await coordinator.finalizeForRetention(
                        candidate.row, sessionId: sessionId ?? candidate.firstSessionId)
                    result.deletedDeliveries += summary.deletedCount
                    result.retainedDeliveries += summary.retainedCount
                    result.skipped += summary.skippedCount
                    result.errors.append(contentsOf: summary.errors)
                }
                guard candidates.count == limit, let last = candidates.last else { break }
                cursor = last.cursor
            }
        } catch {
            result.errors.append("METADATA_RETENTION_QUERY_FAILED: \(error)")
        }
        return result
    }

    // MARK: - 孤儿备份与崩溃残留临时文件

    /// 只扫**扫描根**第一层，删两类"DB 无引用且超过 24h"的文件：
    /// 1. 锚定通过的受控备份（`.gather-backup-`/`.gather-header-`）；
    /// 2. 崩溃残留的照片拷贝 `.gather-embedded-` 临时文件（C6）。
    ///
    /// 两个集合刻意不对称（P1-2 收口的重点）：
    /// - **扫描根**按会话作用域收缩（nil = 全体会话，非 nil = 本会话 source_path）：
    ///   作用域清理不该跑去别人的照片目录动手；
    /// - **引用集合**永远是全库（referencedBackupPaths 不接受 sessionId）：按会话缩小
    ///   引用集合会把其它会话仍在用的备份判成孤儿，删掉的正是别人的唯一撤销点。
    private func purgeOrphanBackups(sessionId: String?, result: inout MetadataRetentionResult) async {
        let roots: [String]
        let referenced: Set<String>
        let awaitingReview: Set<String>
        do {
            roots = try lifecycle.orphanRoots(sessionId: sessionId)
            // 引用集合不分作用域——见上面的说明，这是"删错方向"的唯一防线。
            referenced = try lifecycle.referencedBackupPaths()
            awaitingReview = try lifecycle.backupTargetsRequiringReview()
        } catch {
            result.errors.append(
                "METADATA_RETENTION_ORPHAN_QUERY_FAILED: \(String(describing: error))")
            return
        }
        let fileManager = FileManager.default
        let cutoff = now().addingTimeInterval(-Self.orphanBackupMinimumAgeSeconds)
        for root in roots.sorted() {
            guard !Task.isCancelled else { return }
            let entries: [String]
            do {
                entries = try fileManager.contentsOfDirectory(atPath: root)
            } catch {
                // 目录读不到（卷离线/权限）：跳过，不记错误噪声。
                continue
            }
            for name in entries {
                guard !Task.isCancelled else { return }
                // P1-4：锚定式判定。只有"名字能反推出 <xmp> 且通过 validate 的关系
                // 校验"的受控备份（.gather-backup-/.gather-header-）才进备份口径；
                // 崩溃残留的 .<photo>.gather-embedded-<uuid> 照片拷贝走独立口径
                // （同目录原照片仍在）。两种都不再按"名字含标记"盲删。
                let backupTarget = DeliveryBackupPath.anchoredXMPPath(
                    forBackupName: name, inDirectory: root)
                if let backupTarget, awaitingReview.contains(XMPBackupNaming.fold(backupTarget)) {
                    continue
                }
                let isBackup = backupTarget != nil
                let isEmbeddedTemp = !isBackup
                    && DeliveryBackupPath.isRecoverableEmbeddedTemp(
                        name: name, inDirectory: root)
                guard isBackup || isEmbeddedTemp else { continue }
                let full = TSPath.normalize((root as NSString).appendingPathComponent(name))
                // 备份在 DB 里有引用就绝不删；临时文件不进 deliveries.backup_path，
                // 这条判断对它恒为"无引用"（同一个删除守卫，不额外开岔路）。
                guard !referenced.contains(XMPBackupNaming.fold(full)) else { continue }
                do {
                    let size: Int64?
                    if let backupTarget {
                        size = try await coordinator.withUnclaimedBackupTarget(backupTarget) { storage in
                            // 回滚中断后目标锁已释放，备份在新路径上可能只有搬迁日志能认领。
                            if let storage, try FileVersion.existing(at: PhotoMoveJournal.location(storage).path) != nil {
                                return nil
                            }
                            return try Self.removeAgedOrphan(path: full, cutoff: cutoff)
                        }
                    } else {
                        size = try Self.removeAgedOrphan(path: full, cutoff: cutoff)
                    }
                    guard let size else { continue }
                    if isBackup {
                        result.orphanBackupsDeleted += 1
                    } else {
                        result.embeddedTempsDeleted += 1
                    }
                    result.backupBytesFreed += size
                } catch is CancellationError {
                    return
                } catch {
                    let code = isBackup
                        ? "METADATA_RETENTION_ORPHAN_DELETE_FAILED: "
                        : "METADATA_RETENTION_EMBEDDED_TEMP_DELETE_FAILED: "
                    result.errors.append(
                        code + "\(MetadataDeliveryService.pathToken(full)) "
                            + "reason=\(String(describing: error))")
                }
            }
        }
    }

    /// 文件类型和修改时间可能在扫描后变化，删除前最后复核。
    private static func removeAgedOrphan(path: String, cutoff: Date) throws -> Int64? {
        let manager = FileManager.default
        guard let attributes = try? manager.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let modified = attributes[.modificationDate] as? Date,
              modified < cutoff else { return nil }
        try manager.removeItem(atPath: path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }
}
