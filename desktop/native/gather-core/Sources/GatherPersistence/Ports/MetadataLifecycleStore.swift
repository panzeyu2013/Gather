// desktop/native/gather-core/Sources/GatherPersistence/Ports/MetadataLifecycleStore.swift
// 元数据交付生命周期的两个窄端口（#8：把 Application 从 DBConnection 上摘下来）。
//
// sessionId 过滤必须在 SQL 的 LIMIT 之前执行。孤儿备份的引用、交付关联的
// 会话确认状态必须查全库，防止清理本会话时误删其他会话的备份。
import Foundation

/// 交付生命周期读取（消费者：MetadataDeliveryService 的 state/backup 路径）。
public protocol MetadataDeliveryReading: Sendable {
    /// 各交付的 status/backup_path 投影（state 的读取来源）。
    func projections(sessionId: String) throws -> [MetadataLifecycleProjection]
    /// 备份路径（nil = 全库：备份统计与 retention 的引用集）。
    func backupPaths(sessionId: String?) throws -> [String]
}

/// 保留期回收。维护任务无权确认交付，带备份的记录由交付引擎统一清理。
public protocol MetadataRetentionStore: Sendable {
    func expiredCandidates(
        cutoff: String, limit: Int, sessionId: String?, after: MetadataRetentionCandidate.Cursor?
    ) throws -> [MetadataRetentionCandidate]
    func deleteAbandonedRows(cutoff: String, limit: Int, sessionId: String?) throws -> Int
    /// 当前作用域内扫描孤儿备份的根目录。
    func orphanRoots(sessionId: String?) throws -> [String]
    /// 仍被任何交付引用的备份路径（全库；不接受作用域）。
    func referencedBackupPaths() throws -> Set<String>
    /// 旧版写入可能留下尚未登记的原始备份，清理时要保留这些目标。
    func backupTargetsRequiringReview() throws -> Set<String>
}

// 实现侧：MetadataLifecycleRepo 是唯一实现，conformance 写在本文件（NarrowStores 的既有做法，
// check-no-legacy 禁止在 GatherHost 之外新建 *Adapter* 文件）。
extension MetadataLifecycleRepo: MetadataDeliveryReading {}
extension MetadataLifecycleRepo: MetadataRetentionStore {}
