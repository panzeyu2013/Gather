// desktop/native/gather-core/Sources/GatherPersistence/Database/Repositories/DeliverySummaryQuery.swift
// 会话只读投影。delivery_sessions 定义交付归属，photos.session_id 定义项归属。
// 按模块过滤交付时还须该会话有匹配的 item。共享文件的展示态取所有项的写入结果。
import Foundation
import GatherProtocol

/// 会话级交付状态的派生值（不落库）。
public enum DeliverySessionState: String, Sendable, Equatable, CaseIterable {
    /// 作用域内没有交付行。
    case idle
    /// 有未落盘输入。
    case pending
    /// 有写租约未完成。
    case writing
    /// 文件已写、等待关联会话确认。
    case written
    /// 全部已确认。
    case synced
    /// 有写失败。
    case failed
    /// 有外部修改冲突。
    case conflict
    /// 软清理终态（当前物理删除不会产生；保留枚举与 UI 兼容）。
    case cleaned

    /// 兼容旧 `sessions.writeback_status` 读点的映射（D-021）。
    /// pending/writing/written 都表示「还没收口」→ running；failed/conflict → partial。
    public var writebackStatus: WritebackStatus {
        switch self {
        case .idle: return .idle
        case .pending, .writing, .written: return .running
        case .synced: return .done
        case .failed, .conflict: return .partial
        case .cleaned: return .cleaned
        }
    }
}

/// 会话（可再按 module 收窄）的交付聚合：两种状态计数 + 派生状态。
public struct DeliverySessionSummary: Sendable, Equatable {
    public let deliveryCounts: [DeliveryStatus: Int]
    public let itemCounts: [DeliveryItemStatus: Int]

    public init(
        deliveryCounts: [DeliveryStatus: Int],
        itemCounts: [DeliveryItemStatus: Int]
    ) {
        self.deliveryCounts = deliveryCounts
        self.itemCounts = itemCounts
    }

    public var isEmpty: Bool { deliveryCounts.isEmpty && itemCounts.isEmpty }

    private func deliveryCount(_ status: DeliveryStatus) -> Int {
        deliveryCounts[status] ?? 0
    }

    private func itemCount(_ status: DeliveryItemStatus) -> Int {
        itemCounts[status] ?? 0
    }

    /// 严重度从高到低：conflict > failed > writing > pending > written > cleaned > synced。
    /// cleaned 是软删审计态，优先于「全部已确认」；物理删除后没有行 → idle。
    public var state: DeliverySessionState {
        if deliveryCount(.conflict) > 0 { return .conflict }
        if deliveryCount(.failed) > 0 || itemCount(.failed) > 0 { return .failed }
        if deliveryCount(.writing) > 0 { return .writing }
        if deliveryCount(.pending) > 0 || itemCount(.pending) > 0 { return .pending }
        if deliveryCount(.written) > 0 { return .written }
        if deliveryCount(.cleaned) > 0 { return .cleaned }
        if deliveryCount(.synced) > 0 { return .synced }
        return .idle
    }

    public var writebackStatus: WritebackStatus { state.writebackStatus }

    /// confirm 门禁的阻断项（稳定顺序，可直接进错误描述/测试）。
    /// 只列 pending/writing/failed/conflict；written 是可确认态，不是阻断。
    public var blockers: [String] {
        var result: [String] = []
        for status in [DeliveryStatus.pending, .writing, .failed, .conflict] {
            let value = deliveryCount(status)
            if value > 0 { result.append("delivery:\(status.rawValue)=\(value)") }
        }
        for status in [DeliveryItemStatus.pending, .failed] {
            let value = itemCount(status)
            if value > 0 { result.append("item:\(status.rawValue)=\(value)") }
        }
        return result
    }

    public var isConfirmable: Bool { blockers.isEmpty }
}

/// delivery 的会话级聚合查询（只读；DeliveryCoordinator 与后续 UI 共用）。
public struct DeliverySummaryQuery: Sendable {
    private let connection: DBConnection

    public init(connection: DBConnection) {
        self.connection = connection
    }

    /// 会话级聚合。module 非空时只统计该会话在该模块下真实存在的交付/item。
    public func summary(sessionId: String, module: DeliveryModule? = nil) throws -> DeliverySessionSummary {
        let grouped = try summaries(.session(sessionId, module))
        return grouped[sessionId] ?? DeliverySessionSummary(deliveryCounts: [:], itemCounts: [:])
    }

    enum SummaryScope {
        case session(String, DeliveryModule?)
        case sessionList([String])
    }

    /// 交付按关联会话计数，项按照片的所属会话计数。两个分组彼此独立。
    func summaries(_ scope: SummaryScope) throws -> [String: DeliverySessionSummary] {
        let ids: [String], join: String
        var deliveryFilter = "", itemFilter = ""
        var values: [DBValue?] = []
        switch scope {
        case .session(let id, let module):
            ids = [id]
            join = "JOIN"
            deliveryFilter = "WHERE ds.session_id = ?"
            itemFilter = "WHERE p.session_id = ?"
            values.append(.text(id))
            if let module {
                deliveryFilter += " " + Self.matchesModule("?")
                itemFilter += " AND di.module = ?"
                values.append(.text(module.rawValue))
            }
        case .sessionList(let sessionIds):
            ids = sessionIds
            // 工作区列表覆盖全部会话。按交付项查照片，避免稀疏交付时逐张探测整个图库。
            join = "CROSS JOIN"
        }
        guard !ids.isEmpty else { return [:] }
        guard !ids.contains("") else { throw DeliveryRepoError.invalidArgument("sessionId 不能为空") }
        // (delivery_id, session_id) 是主键；EXISTS 不会因多照片或多模块而重复计数。
        let deliveries: [String: [DeliveryStatus: Int]] = try counts("""
            SELECT ds.session_id, d.status, COUNT(*)
            FROM delivery_sessions ds JOIN deliveries d ON d.id = ds.delivery_id
            \(deliveryFilter)
            GROUP BY ds.session_id, d.status
            """, values)
        let items: [String: [DeliveryItemStatus: Int]] = try counts("""
            SELECT p.session_id, di.status, COUNT(*)
            FROM delivery_items di \(join) photos p ON p.id = di.photo_id
            \(itemFilter)
            GROUP BY p.session_id, di.status
            """, values)
        var result: [String: DeliverySessionSummary] = [:]
        result.reserveCapacity(ids.count)
        for id in ids {
            result[id] = DeliverySessionSummary(deliveryCounts: deliveries[id] ?? [:], itemCounts: items[id] ?? [:])
        }
        return result
    }

    /// synced 交付候选：cleanup（恢复备份后删行）与 finalize（保留 XMP、丢备份后删行）
    /// 共用同一套「可删除」判定，差异只在文件阶段，因此候选查询只有一份。
    /// 返回完整 DeliveryRow（显式列），调用方必须按 revision 重新做 CAS 删除。
    public func syncedCandidates(sessionId: String, module: DeliveryModule) throws -> [DeliveryRow] {
        guard !sessionId.isEmpty else {
            throw DeliveryRepoError.invalidArgument("sessionId 不能为空")
        }
        // 交付行显式列必须带 d. 前缀：delivery_sessions 也有 created_at，
        // 不加限定会被 SQLite 判为 ambiguous column name。
        let selectList = DeliveryRow.columnNames.map { "d." + $0 }.joined(separator: ", ")
        let rows = try connection.prepare("""
            SELECT \(selectList)
            FROM deliveries d
            JOIN delivery_sessions ds ON ds.delivery_id = d.id
            WHERE ds.session_id = ?
              AND d.status = ?
              -- 只有「所有关联会话都已确认」的交付才能删：linkSession 重链会把
              -- confirmed_at 重置为 ''，此时必须等重新确认，不能替别的会话删行。
              AND NOT EXISTS (
                SELECT 1 FROM delivery_sessions pending
                WHERE pending.delivery_id = d.id AND pending.confirmed_at = ''
              )
              AND EXISTS (
                SELECT 1
                FROM delivery_items di
                JOIN photos p ON p.id = di.photo_id
                WHERE di.delivery_id = d.id
                  AND di.module = ?
                  AND p.session_id = ?
                  AND di.status = ?
              )
              -- 同一 (delivery, session, module) 下不允许残留未确认 item。
              AND NOT EXISTS (
                SELECT 1
                FROM delivery_items di2
                JOIN photos p2 ON p2.id = di2.photo_id
                WHERE di2.delivery_id = d.id
                  AND di2.module = ?
                  AND p2.session_id = ?
                  AND di2.status <> ?
              )
            ORDER BY d.id ASC
            """).query([
                .text(sessionId),
                .text(DeliveryStatus.synced.rawValue),
                .text(module.rawValue),
                .text(sessionId),
                .text(DeliveryItemStatus.synced.rawValue),
                .text(module.rawValue),
                .text(sessionId),
                .text(DeliveryItemStatus.synced.rawValue),
            ])
        return try rows.map { try DeliveryRow(columns: DeliveryRow.columnNames, row: $0) }
    }

    /// 旧名保留（S4 的调用点/测试只关心「cleanup 候选」；实现已上移为 syncedCandidates）。
    public func cleanupCandidates(sessionId: String, module: DeliveryModule) throws -> [DeliveryRow] {
        try syncedCandidates(sessionId: sessionId, module: module)
    }

    // MARK: - 旧 MetadataSyncSummary 投影（S5c-2b-1）

    /// 把本会话（可再按 module 收窄）的交付聚合映射成旧 `MetadataSyncSummary`。
    ///
    /// 口径（与旧 outbox 摘要对齐，每交付一行 = 每个 sidecar 一行）：
    /// 1. 计数按**交付**去重，绝不把 delivery 与 delivery_items 的数量相加
    ///    （同一张照片的 rating/label 与 keyword 可能落在不同 item，相加会虚高）；
    /// 2. item 的未完成态（pending/failed）会把交付的展示态升级：交付已 written
    ///    但仍有失败 item 时，`failed > 0`，UI/confirm 门禁都能看见；
    /// 3. 严重度顺序 conflict > failed > writing > pending > written > synced
    ///    （与 DeliverySessionSummary.state 同一套优先级）；
    /// 4. `items` 一行一交付，revision/attemptCount/updatedAt 直接取交付行
    ///    （`persisted_revision` 的语义在 V1 就是当前 revision，draft §5.3 偏离 4）。
    public func metadataSummary(
        sessionId: String,
        module: DeliveryModule? = nil
    ) throws -> MetadataSyncSummary {
        guard !sessionId.isEmpty else {
            throw DeliveryRepoError.invalidArgument("sessionId 不能为空")
        }
        let sql = """
            SELECT d.xmp_path, \(Self.metadataStatus), d.revision, d.attempt_count,
                   d.error_message, d.updated_at
            FROM deliveries d JOIN delivery_sessions ds ON ds.delivery_id = d.id
            WHERE ds.session_id = ? \(module == nil ? "" : Self.matchesModule("?"))
            ORDER BY d.id ASC
            """
        var values: [DBValue?] = [.text(sessionId)]
        if let module { values.append(.text(module.rawValue)) }

        var pending = 0
        var writing = 0
        var written = 0
        var failed = 0
        var conflict = 0
        var synced = 0
        var items: [MetadataSyncItem] = []

        for row in try connection.prepare(sql).query(values) {
            let xmpPath = row[0].textValue ?? ""
            let rawStatus = row[1].textValue ?? ""
            guard let status = MetadataSyncStatus(rawValue: rawStatus), status != .clean else {
                throw DeliveryRepoError.invalidArgument("未知 delivery.status: " + rawStatus)
            }
            let revision = Int(row[2].intValue ?? 0)
            let attemptCount = Int(row[3].intValue ?? 0)
            let errorMessage = row[4].textValue ?? ""
            let updatedAt = row[5].textValue ?? ""
            switch status {
            case .pending: pending += 1
            case .writing: writing += 1
            case .written: written += 1
            case .failed: failed += 1
            case .conflict: conflict += 1
            case .synced: synced += 1
            case .clean, .cleaned:
                // clean 不是 V1 状态；cleaned 是审计终态，旧摘要没有对应计数桶。
                break
            }
            items.append(MetadataSyncItem(
                xmpPath: xmpPath,
                revision: revision,
                persistedRevision: revision,
                status: status,
                attemptCount: attemptCount,
                errorMessage: errorMessage,
                updatedAt: updatedAt
            ))
        }

        return MetadataSyncSummary(
            sessionId: sessionId,
            pending: pending,
            writing: writing,
            written: written,
            failed: failed,
            conflict: conflict,
            synced: synced,
            items: items
        )
    }

    // MARK: - 聚合 SQL

    /// 工作区只需要计数。xmp_path 唯一，三个模块通过同一个 EXISTS 过滤共享交付。
    func groupedXmpCounts(sessionId: String, modules: [DeliveryModule]) throws -> WorkspaceXmpCounts {
        guard !sessionId.isEmpty else { throw DeliveryRepoError.invalidArgument("sessionId 不能为空") }
        var counts = WorkspaceXmpCounts(pending: 0, conflict: 0)
        guard !modules.isEmpty else { return counts }
        let marks = modules.map { _ in "?" }.joined(separator: ",")
        let values: [DBValue?] = [.text(sessionId)] + modules.map { .text($0.rawValue) }
        let sql = """
            SELECT \(Self.metadataStatus) AS state, COUNT(*)
            FROM deliveries d JOIN delivery_sessions ds ON ds.delivery_id = d.id
            WHERE ds.session_id = ? \(Self.matchesModule(marks))
            GROUP BY state
            """
        for row in try connection.prepare(sql).query(values) {
            guard let raw = row[0].textValue, let status = DeliveryStatus(rawValue: raw) else {
                throw DeliveryRepoError.invalidArgument("无效的交付状态")
            }
            let count = Int(row[1].intValue ?? 0)
            switch status {
            case .pending, .failed: counts.pending += count
            case .conflict: counts.conflict += count
            case .writing, .written, .synced, .cleaned: break
            }
        }
        return counts
    }

    /// 只探测当前交付的未完成项（delivery_id 是唯一索引首列），避免每个会话重扫整库。
    private static let metadataStatus = """
        CASE
          WHEN d.status NOT IN ('written','synced') THEN d.status
          WHEN EXISTS (SELECT 1 FROM delivery_items WHERE delivery_id = d.id AND status = 'failed') THEN 'failed'
          WHEN EXISTS (SELECT 1 FROM delivery_items WHERE delivery_id = d.id AND status = 'pending') THEN 'pending'
          ELSE d.status
        END
        """

    private static func matchesModule(_ marks: String) -> String {
        """
        AND EXISTS (
            SELECT 1 FROM delivery_items di JOIN photos p ON p.id = di.photo_id
            WHERE di.delivery_id = d.id AND di.module IN (\(marks)) AND p.session_id = ds.session_id
        )
        """
    }

    private func counts<Status: RawRepresentable & Hashable>(
        _ sql: String, _ values: [DBValue?]
    ) throws -> [String: [Status: Int]] where Status.RawValue == String {
        var grouped: [String: [Status: Int]] = [:]
        for row in try connection.prepare(sql).query(values) {
            guard let id = row[0].textValue, let raw = row[1].textValue, let status = Status(rawValue: raw) else {
                throw DeliveryRepoError.invalidArgument("无效的交付计数行 \(Status.self)")
            }
            grouped[id, default: [:]][status] = Int(row[2].intValue ?? 0)
        }
        return grouped
    }

    /// WP3b-1（WorkspaceStatus 下沉）：本会话某模块是否存在已落盘 item。
    public func hasWrittenBackItem(sessionId: String, module: DeliveryModule) throws -> Bool {
        try connection.prepare("""
            SELECT 1
            FROM delivery_items di
            JOIN photos p ON p.id = di.photo_id
            WHERE p.session_id = ? AND di.module = ?
              AND di.status IN ('written', 'synced')
            LIMIT 1
          """).get([.text(sessionId), .text(module.rawValue)]) != nil
    }
}
