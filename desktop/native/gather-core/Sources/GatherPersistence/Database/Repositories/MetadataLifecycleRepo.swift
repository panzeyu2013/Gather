// desktop/native/gather-core/Sources/GatherPersistence/Database/Repositories/MetadataLifecycleRepo.swift
// P1 下一波：metadata/template 交付生命周期与保留期 GC 的只读/删除查询。
//
// 分层约定：Application 的 MetadataDeliveryService / MetadataRetentionService 只做编排，
// SQL 全部收在这里（cleanup ratchet 的 services_prepare 指标保持 0 增长）。
// 所有查询显式列 + 参数绑定；删除走单事务，避免半删。

import Foundation
import GatherProtocol

/// 保留期筛选时的交付快照。路径可复用，清理前还要比对身份、版本和备份。
package struct MetadataLifecycleRow: Sendable, Equatable {
    package let id: Int64
    package let xmpPath: String
    package let revision: Int64
    package let updatedAt: String
    package let backupPath: String

    package init(id: Int64, xmpPath: String, revision: Int64, updatedAt: String, backupPath: String) {
        self.id = id
        self.xmpPath = xmpPath
        self.revision = revision
        self.updatedAt = updatedAt
        self.backupPath = backupPath
    }

    package init(_ row: DeliveryRow) {
        self.init(
            id: row.id, xmpPath: row.xmpPath, revision: row.revision,
            updatedAt: row.updatedAt, backupPath: row.backupPath)
    }
}

/// 回执覆盖所有关联会话。首个会话用于全库维护时解析照片路径。
public struct MetadataRetentionCandidate: Sendable {
    public typealias Cursor = (updatedAt: String, id: Int64)
    public var cursor: Cursor { (row.updatedAt, row.id) }
    public var xmpPath: String { row.xmpPath }
    package let row: MetadataLifecycleRow
    public let firstSessionId: String
    public let needsReload: Bool
}

/// 交付状态投影的一行（一个交付 × 一个模块；调用方按 xmpPath 聚合）。
public struct MetadataLifecycleProjection: Sendable, Equatable {
    public let xmpPath: String
    public let status: String
    public let updatedAt: String
    public let backupPath: String
    public let module: String
    public let failedItems: Int
    public let pendingItems: Int

    public init(
        xmpPath: String,
        status: String,
        updatedAt: String,
        backupPath: String,
        module: String,
        failedItems: Int,
        pendingItems: Int
    ) {
        self.xmpPath = xmpPath
        self.status = status
        self.updatedAt = updatedAt
        self.backupPath = backupPath
        self.module = module
        self.failedItems = failedItems
        self.pendingItems = pendingItems
    }
}

public final class MetadataLifecycleRepo: Sendable {
    private let connection: DBConnection

    public init(connection: DBConnection) {
        self.connection = connection
    }

    // MARK: - 保留期候选

    /// 会话作用域仅用于筛选。确认条件仍检查所有关联会话。
    private static let sessionScopePredicate = """

        AND EXISTS (
          SELECT 1 FROM delivery_sessions ds
          WHERE ds.delivery_id = d.id AND ds.session_id = ?
        )
        """

    /// 仅回收完全确认并已过期的元数据交付。其他模块仍有条目时保留共享备份。
    ///
    /// - Parameter sessionId: 会话作用域（nil = 全库）；作用域内的 LIMIT 就是
    ///   "本会话的前 N 条"，不会再被其它会话的更早候选挤掉。
    public func expiredCandidates(
        cutoff: String,
        limit: Int,
        sessionId: String? = nil,
        after: MetadataRetentionCandidate.Cursor? = nil
    ) throws -> [MetadataRetentionCandidate] {
        var sql = """
            SELECT d.id, d.xmp_path, d.revision, d.updated_at, d.backup_path,
                   (SELECT MIN(ds.session_id) FROM delivery_sessions ds WHERE ds.delivery_id = d.id),
                   EXISTS (
                       SELECT 1 FROM delivery_sessions ds LEFT JOIN sessions s ON s.id = ds.session_id
                       WHERE ds.delivery_id = d.id AND COALESCE(s.reload_acked_at, '') = ''
                   )
            FROM deliveries d
            WHERE d.status = 'synced' AND d.lease_owner = ''
              AND d.updated_at <= ?
              AND (d.backup_path <> '' OR d.original_target_absent = 1)
              AND NOT EXISTS (
                SELECT 1 FROM delivery_sessions ds
                WHERE ds.delivery_id = d.id AND ds.confirmed_at = ''
              )
              AND NOT EXISTS (
                SELECT 1 FROM delivery_intents i
                WHERE i.xmp_path = d.xmp_path AND i.phase <> 'applied'
              )
              AND NOT EXISTS (
                SELECT 1 FROM delivery_items di
                WHERE di.delivery_id = d.id
                  AND (di.status <> 'synced' OR di.module NOT IN ('metadata', 'template'))
              )
            """
        var values: [DBValue?] = [.text(cutoff)]
        if let after {
            // 本轮会删掉已处理的行，按排序键续查才能避免 OFFSET 漏行。
            sql += "\nAND (d.updated_at, d.id) > (?, ?)"
            values += [.text(after.updatedAt), .int(after.id)]
        }
        if let sessionId {
            // 会话内仅清理状态条能看到的交付。关联会话本身不保证有本会话的元数据项。
            sql += Self.sessionScopePredicate + """

                AND EXISTS (
                  SELECT 1 FROM delivery_items di JOIN photos p ON p.id = di.photo_id
                  WHERE di.delivery_id = d.id AND p.session_id = ?
                    AND di.module IN ('metadata', 'template')
                )
                """
            values += [.text(sessionId), .text(sessionId)]
        }
        sql += "\nORDER BY d.updated_at ASC, d.id ASC LIMIT ?"
        values.append(.int(Int64(max(0, limit))))
        return try connection.prepare(sql).query(values).compactMap { row in
            guard let id = row[0].intValue,
                  let path = row[1].textValue, !path.isEmpty,
                  let revision = row[2].intValue, let updated = row[3].textValue,
                  let backup = row[4].textValue else { return nil }
            let snapshot = MetadataLifecycleRow(
                id: id, xmpPath: path, revision: revision, updatedAt: updated, backupPath: backup)
            return MetadataRetentionCandidate(
                row: snapshot, firstSessionId: row[5].textValue ?? "", needsReload: row[6].intValue != 0)
        }
    }

    /// 只清理一直没有开始写入的空占位。子项也可能因照片删除而消失，不能据此
    /// 删除用户的备份。资格检查和删除在同一条 SQL 内，关联会话由外键级联清理。
    public func deleteAbandonedRows(cutoff: String, limit: Int, sessionId: String?) throws -> Int {
        var sql = """
            DELETE FROM deliveries WHERE id IN (
              SELECT d.id FROM deliveries d
              WHERE d.updated_at < ? AND d.status = 'pending'
                AND d.lease_owner = '' AND d.attempt_count = 0
                AND d.backup_path = '' AND d.original_target_absent = 0
                AND NOT EXISTS (SELECT 1 FROM delivery_items di WHERE di.delivery_id = d.id)
                AND NOT EXISTS (SELECT 1 FROM delivery_intents i WHERE i.xmp_path = d.xmp_path)
            """
        var values: [DBValue?] = [.text(cutoff)]
        if let sessionId {
            sql += Self.sessionScopePredicate
            values.append(.text(sessionId))
        }
        sql += "\nORDER BY d.updated_at ASC, d.id ASC LIMIT ?)"
        values.append(.int(Int64(max(0, limit))))
        return try connection.prepare(sql).run(values)
    }

    // MARK: - 备份引用 / 会话

    /// 会话 source_path（孤儿备份扫描根）。
    ///
    /// - Parameter sessionId: 会话作用域（nil = 全部会话的根，后台 job 的路径）。
    ///   非 nil 时只返回**这个会话**的根：作用域清理扫的目录必须收窄，否则会在
    ///   别的会话的照片目录里按本会话的名义删文件。
    public func orphanRoots(sessionId: String? = nil) throws -> [String] {
        if let sessionId {
            return try connection.prepare("""
                SELECT DISTINCT source_path FROM sessions
                WHERE source_path <> '' AND id = ?
                """).query([.text(sessionId)]).compactMap { $0[0].textValue }
                .filter { !$0.isEmpty }
        }
        return try connection.prepare("""
            SELECT DISTINCT source_path FROM sessions WHERE source_path <> ''
            """).query().compactMap { $0[0].textValue }.filter { !$0.isEmpty }
    }

    /// 仍被 deliveries.backup_path 引用的备份（规范化路径）。
    public func referencedBackupPaths() throws -> Set<String> {
        Set(try connection.prepare("""
            SELECT backup_path FROM deliveries WHERE backup_path <> ''
            """).query().compactMap { row -> String? in
                guard let path = row[0].textValue, !path.isEmpty else { return nil }
                return XMPBackupNaming.fold(TSPath.normalize(path))
            })
    }

    public func backupTargetsRequiringReview() throws -> Set<String> {
        Set(try connection.prepare("""
            SELECT xmp_path FROM deliveries
            WHERE backup_path = '' AND original_target_absent = 0
              AND status IN ('writing', 'written', 'synced', 'failed', 'conflict')
            """).query().compactMap { row in
                row[0].textValue.map { XMPBackupNaming.fold(TSPath.normalize($0)) }
            })
    }

    // MARK: - 状态投影 / 备份统计

    /// 本会话里带 metadata/template item 的交付（按模块展开；调用方去重聚合）。
    public func projections(sessionId: String) throws -> [MetadataLifecycleProjection] {
        try connection.prepare("""
            SELECT d.xmp_path, d.status, d.updated_at, di.module,
                   COALESCE(items.failed_count, 0) AS failed_items,
                   COALESCE(items.pending_count, 0) AS pending_items,
                   d.backup_path
            FROM deliveries d
            JOIN delivery_sessions ds ON ds.delivery_id = d.id
            JOIN delivery_items di ON di.delivery_id = d.id
            JOIN photos p ON p.id = di.photo_id
            LEFT JOIN (
              SELECT delivery_id,
                     SUM(CASE WHEN status = 'failed' THEN 1 ELSE 0 END) AS failed_count,
                     SUM(CASE WHEN status = 'pending' THEN 1 ELSE 0 END) AS pending_count
              FROM delivery_items
              GROUP BY delivery_id
            ) items ON items.delivery_id = d.id
            WHERE ds.session_id = ?
              AND di.module IN ('metadata', 'template')
              AND p.session_id = ?
            ORDER BY d.id ASC
            """).query([.text(sessionId), .text(sessionId)]).compactMap { row in
                guard let xmpPath = row[0].textValue, !xmpPath.isEmpty else { return nil }
                return MetadataLifecycleProjection(
                    xmpPath: xmpPath,
                    status: row[1].textValue ?? "",
                    updatedAt: row[2].textValue ?? "",
                    backupPath: row[6].textValue ?? "",
                    module: row[3].textValue ?? "",
                    failedItems: Int(row[4].intValue ?? 0),
                    pendingItems: Int(row[5].intValue ?? 0))
            }
    }

    /// deliveries.backup_path（非空）；sessionId == nil = 全库。
    public func backupPaths(sessionId: String?) throws -> [String] {
        var sql = "SELECT d.backup_path FROM deliveries d"
        var values: [DBValue?] = []
        if let sessionId {
            sql += """

              JOIN delivery_sessions ds ON ds.delivery_id = d.id
              WHERE ds.session_id = ? AND d.backup_path <> ''
              """
            values.append(.text(sessionId))
        } else {
            sql += " WHERE d.backup_path <> ''"
        }
        sql += " ORDER BY d.id ASC"
        return try connection.prepare(sql).query(values).compactMap { row -> String? in
            guard let path = row[0].textValue, !path.isEmpty else { return nil }
            return path
        }
    }
}
