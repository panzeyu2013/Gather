// desktop/native/gather-core/Sources/GatherPersistence/Database/Repositories/SessionRepo.swift
// TS 源: desktop/src/main/db/repositories/session.repo.ts
import Foundation

/// sessions 表行（V1：10 个物理列 + 派生的 analysis_status）。
///
/// S5c-2b-3b-2b-3：writeback_status / import_source / failed_writeback_count 三列
/// 已随 V1 删除。写回态与失败计数由 deliveries / delivery_items 聚合派生
/// （D-021，见 SessionService.toSessionData），import_source 无替代列。
/// 行映射按列名解码（R1-09）：缺列 / 类型不符显式失败，不按位置读串列。
public struct SessionRow: Equatable, Sendable {
    public let id: String
    public let name: String
    public let status: String
    public let analysisStatus: String
    public let sourcePath: String
    public let truncatedImport: Int
    public let reloadAckedAt: String?
    public let indexSeq: Int
    public let photoCount: Int
    public let createdAt: String
    public let updatedAt: String

    init(row: NamedRow) throws {
        id = try row.decoded(by: "id")
        name = try row.decoded(by: "name")
        status = try row.decoded(by: "status")
        analysisStatus = try row.decoded(by: "analysis_status")
        sourcePath = try row.decoded(by: "source_path")
        truncatedImport = try row.decoded(by: "truncated_import")
        reloadAckedAt = try row.decodedIfPresent(by: "reload_acked_at")
        indexSeq = try row.decoded(by: "index_seq")
        photoCount = try row.decoded(by: "photo_count")
        createdAt = try row.decoded(by: "created_at")
        updatedAt = try row.decoded(by: "updated_at")
    }
}

public final class SessionRepo: Sendable {
    fileprivate let connection: DBConnection

    public init(connection: DBConnection) {
        self.connection = connection
    }

    /// 会话行的显式投影：analysis_status 已删列，分析状态**派生**自
    /// analysis_jobs（方案 A：job 表是唯一真相源，无"读列再回退"的双读）。
    /// running = 存在 queued/running/cancelling/interrupted；否则最近终态
    /// succeeded→done / failed→failed / cancelled→cancelled；无行 → idle。
    static let projectionSQL = """
        SELECT id, name, status,
          CASE
            WHEN EXISTS (
              SELECT 1 FROM analysis_jobs j
              WHERE j.scope_id = sessions.id
                AND j.type IN ('similarity.analyze', 'face.analyze')
                AND j.status IN ('queued', 'running', 'cancelling', 'interrupted')
            ) THEN 'running'
            ELSE COALESCE((
              SELECT CASE j2.status
                       WHEN 'succeeded' THEN 'done'
                       WHEN 'failed' THEN 'failed'
                       WHEN 'cancelled' THEN 'cancelled'
                       ELSE 'idle' END
              FROM analysis_jobs j2
              WHERE j2.scope_id = sessions.id
                AND j2.type IN ('similarity.analyze', 'face.analyze')
              ORDER BY j2.updated_at DESC, j2.rowid DESC
              LIMIT 1
            ), 'idle')
          END AS analysis_status,
          source_path, truncated_import, reload_acked_at, index_seq, photo_count,
          created_at, updated_at
        FROM sessions
        """

    public func get(id: String) throws -> SessionRow? {
        guard let row = try connection.prepare("\(Self.projectionSQL) WHERE id = ?")
            .getNamed([.text(id)]) else {
            return nil
        }
        return try SessionRow(row: row)
    }

    /// 建会话行（V1 列集）。
    ///
    /// - Parameter source: 旧 import_source 的调用方契约。V1 已删该列且无替代
    ///   （schema-v1-draft 删列表），保留参数只为调用方签名不变；不再落库，
    ///   也不伪造一列。
    public func create(name: String, source: String, sourcePath: String = "", truncatedImport: Bool = false) throws -> SessionRow {
        _ = source
        let id = newUUIDString()
        let now = nowISOString()
        _ = try connection.prepare(
            "INSERT INTO sessions (id, name, status, source_path, truncated_import, photo_count, created_at, updated_at) VALUES (?, ?, 'draft', ?, ?, 0, ?, ?)"
        ).run([.text(id), .text(name), .text(sourcePath), .int(truncatedImport ? 1 : 0), .text(now), .text(now)])
        return try get(id: id)!
    }

    @discardableResult
    public func delete(id: String) throws -> Bool {
        let changes = try connection.prepare("DELETE FROM sessions WHERE id = ?").run([.text(id)])
        return changes > 0
    }

    public func deleteMany(ids: [String]) throws -> Int {
        let deleteStmt = try connection.prepare("DELETE FROM sessions WHERE id = ?")
        try connection.transaction {
            for sid in ids {
                _ = try deleteStmt.run([.text(sid)])
            }
        }
        return ids.count
    }

    public func deleteSimilarityDataBySession(sessionId: String) throws {
        _ = try connection.prepare("DELETE FROM similarity_results WHERE session_id = ?").run([.text(sessionId)])
        _ = try connection.prepare("DELETE FROM similarity_hashes WHERE session_id = ?").run([.text(sessionId)])
    }

    public func list() throws -> [SessionRow] {
        // 排序语义（显式决策）："分析也是会话活动" —— 取最近一次分析 job 的
        // updated_at 与会话自身 updated_at 的较大者，保住"分析完成把会话顶到
        // 最前"（delete updateAnalysisStatus 曾顺带写 sessions.updated_at 的
        // 副作用不能再悄悄丢失）。同刻按 rowid 兜底，顺序确定。
        let rows = try connection.prepare("""
            \(Self.projectionSQL)
            ORDER BY MAX(
              sessions.updated_at,
              COALESCE((SELECT MAX(j.updated_at) FROM analysis_jobs j WHERE j.scope_id = sessions.id), '')
            ) DESC, rowid DESC
            """).queryNamed()
        return try rows.map { try SessionRow(row: $0) }
    }

    @discardableResult
    public func updateName(id: String, name: String) throws -> Bool {
        let changes = try connection.prepare("UPDATE sessions SET name = ?, updated_at = ? WHERE id = ?")
            .run([.text(name), .text(nowISOString()), .text(id)])
        return changes > 0
    }

    /// P1-3：只更新工作区根目录；不触发扫描。
    public func updateSourcePath(id: String, path: String) throws -> Bool {
        let changes = try connection.prepare(
            "UPDATE sessions SET source_path = ?, updated_at = ? WHERE id = ?"
        ).run([.text(path), .text(nowISOString()), .text(id)])
        return changes > 0
    }

    public func updateStatus(id: String, status: String) throws {
        _ = try connection.prepare("UPDATE sessions SET status = ?, updated_at = ? WHERE id = ?")
            .run([.text(status), .text(nowISOString()), .text(id)])
    }

    public func updatePhotoCount(id: String, count: Int) throws {
        _ = try connection.prepare("UPDATE sessions SET photo_count = ?, updated_at = ? WHERE id = ?")
            .run([.int(Int64(count)), .text(nowISOString()), .text(id)])
    }

    /// 原子重算 photo_count（可见口径）：COUNT 与 UPDATE 在同一条语句里完成，
    /// 避免「先 COUNT 再 UPDATE」两条语句之间被并发写入插进过期计数。
    ///
    /// 用于事务外触发的重算（淘汰移出后）；事务内的写入点仍直接用
    /// updatePhotoCount 与扫描/导入共享同一事务。
    @discardableResult
    public func refreshPhotoCount(id: String) throws -> Bool {
        let changes = try connection.prepare("""
            UPDATE sessions SET photo_count = (
              SELECT COUNT(*) FROM photos
              WHERE photos.session_id = sessions.id
                AND \(PhotoVisibility.visiblePredicate(alias: ""))
            ), updated_at = ? WHERE id = ?
            """).run([.text(nowISOString()), .text(id)])
        return changes > 0
    }

    @discardableResult
    public func setReloadAckedAt(sessionId: String, iso: String) throws -> Bool {
        let changes = try connection.prepare("UPDATE sessions SET reload_acked_at = ?, updated_at = ? WHERE id = ?")
            .run([.text(iso), .text(nowISOString()), .text(sessionId)])
        return changes > 0
    }

    public func getIndexSeq(id: String) throws -> Int {
        let row = try connection.prepare("SELECT index_seq FROM sessions WHERE id = ?").get([.text(id)])
        return Int(row?[0].intValue ?? 0)
    }

    /// 工作区阶段只依赖索引版本和是否存在可见照片。一次读取，避免重复推导任务状态和清点整库。
    fileprivate func stageInputs(_ id: String) throws -> (indexSeq: Int, hasPhotos: Bool)? {
        let row = try connection.prepare("""
            SELECT index_seq, EXISTS (
                SELECT 1 FROM photos p WHERE p.session_id = sessions.id AND \(PhotoVisibility.visiblePredicate())
            )
            FROM sessions WHERE id = ?
            """).get([.text(id)])
        return try row.map { (try Int(dbValue: $0[0], column: "index_seq"), $0[1].boolValue == true) }
    }

    public func bumpIndexSeq(id: String) throws -> Int {
        try connection.transaction {
            _ = try connection.prepare("UPDATE sessions SET index_seq = index_seq + 1, updated_at = ? WHERE id = ?")
                .run([.text(nowISOString()), .text(id)])
            let row = try connection.prepare("SELECT index_seq FROM sessions WHERE id = ?").get([.text(id)])
            return Int(row?[0].intValue ?? 0)
        }
    }

    /// WP3b-1（SessionService 下沉）：资产孤儿化委托 AssetRepo（同一连接，
    /// 处于调用方事务内，SQL 不在 Application 重复）。
    public func markOrphanedAssets() throws {
        try AssetRepo(connection: connection).markOrphanedAssets()
    }

    /// WP3b-1（WorkspaceStatus 下沉）：最近一次成功分析 run。
    /// 旧实现由 WorkspaceStatusService.latestOkRun 内联 SQL；口径逐字保留：
    /// status='ok'，ORDER BY id DESC，LIMIT 1。
    public func latestAnalysisRun(sessionId: String, kind: String) throws -> AnalysisRunRecord? {
        guard let row = try connection.prepare("""
            SELECT kind, index_seq, finished_at
            FROM analysis_runs
            WHERE session_id = ? AND kind = ? AND status = 'ok'
            ORDER BY id DESC
            LIMIT 1
          """).get([.text(sessionId), .text(kind)]) else { return nil }
        return AnalysisRunRecord(
            kind: row[0].textValue ?? "",
            indexSeq: Int(row[1].intValue ?? 0),
            finishedAt: row[2].textValue ?? ""
        )
    }
}

package extension SessionRepository {
    func workspaceStageInputs(_ id: String, photos: any PhotoRepository) throws -> (indexSeq: Int, hasPhotos: Bool)? {
        if let repo = self as? SessionRepo, let source = photos as? PhotoRepo,
           source.usesConnection(repo.connection) {
            return try repo.stageInputs(id)
        }
        guard let row = try get(id: id) else { return nil }
        return (row.indexSeq, try photos.countVisibleBySession(sessionId: id) > 0)
    }
}

