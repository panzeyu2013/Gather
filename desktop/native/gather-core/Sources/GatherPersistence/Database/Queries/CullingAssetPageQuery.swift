// desktop/native/gather-core/Sources/GatherPersistence/Database/Queries/CullingAssetPageQuery.swift
// WP3b-2：Culling 分页/计数读模型下沉（原 CullingDecisionService 内联 SQL + 谓词拼接）。
//
// 分页先选定有序资产组，再通过表达式索引取回所有可见变体。
// 计数、跨页全选和分页共用同一筛选条件与代表行规则。
import Foundation
import GatherProtocol

/// 过滤条件的存储侧投影（Application 的 CullingFilters 在调用前映射成本类型：
/// 枚举 → DB 字符串/驱动的分支由调用方决定，SQL 不依赖 Application 类型）。
public struct CullingPageFilter: Sendable, Equatable {
    /// 挑片决策（"keep" / "reject" / "pending"），nil = 不过滤。
    public var decisions: [String]?
    /// 星级（photo_metadata_cache.rating）。
    public var ratings: [Double]?
    /// 色标（photo_metadata_cache.label 的原始值）。
    public var colorLabels: [String]?
    /// 只看未审（culling_decisions 缺行视为 pending）。
    public var unreviewedOnly: Bool?
    /// 只看元数据冲突（deliveries.status='conflict' 且归属本会话）。
    public var metadataConflictOnly: Bool?
    /// 质量状态分支（与旧 buildFilteredWhere 的三分支一一对应）。
    public var qualityStatus: CullingQualityFilter?
    /// P0 / T0：triage verdict 过滤（仅 filtered scope 使用）。
    public var triageVerdicts: [String]?
    /// P0 / T0：当前建议门控；非 nil 时过滤/排序都只认这一代建议行。
    /// nil = 未接入 T0（旧调用方/测试），保持历史行为。
    public var triageFingerprint: String?
    public var triagePolicyVersion: String?

    public init(
        decisions: [String]? = nil,
        ratings: [Double]? = nil,
        colorLabels: [String]? = nil,
        unreviewedOnly: Bool? = nil,
        metadataConflictOnly: Bool? = nil,
        qualityStatus: CullingQualityFilter? = nil,
        triageVerdicts: [String]? = nil,
        triageFingerprint: String? = nil,
        triagePolicyVersion: String? = nil
    ) {
        self.decisions = decisions
        self.ratings = ratings
        self.colorLabels = colorLabels
        self.unreviewedOnly = unreviewedOnly
        self.metadataConflictOnly = metadataConflictOnly
        self.qualityStatus = qualityStatus
        self.triageVerdicts = triageVerdicts
        self.triageFingerprint = triageFingerprint
        self.triagePolicyVersion = triagePolicyVersion
    }
}

public enum CullingQualityFilter: Sendable, Equatable {
    case analysed
    case failed
    case unanalysed
}

/// 相似度范围：指定组（resultId:groupIndex）或"最新非预计算结果"。
public enum CullingSimilarityScope: Sendable, Equatable {
    case latest
    case group(resultId: Int64, groupIndex: Int64)
}

public final class CullingAssetPageQuery {
    private let connection: DBConnection

    public init(connection: DBConnection) {
        self.connection = connection
    }

    // MARK: - 资产页

    /// 唯一的资产组 keyset 页：scope 决定 WHERE，sort 决定 keyset 键。
    /// 排序键按资产组聚合（variant 不参与排序）；并列恒用 first_rowid ASC。
    public func pageSorted(
        sessionId: String,
        scope: CullingScope,
        filter: CullingPageFilter,
        similarity: CullingSimilarityScope?,
        sort: CullingSort,
        cursor: CullingPageCursor?,
        limit: Int
    ) throws -> (rows: [PhotoPageRow], cursor: CullingPageCursor?) {
        guard limit > 0, let base = assetSource(
            sessionId: sessionId, scope: scope, filter: filter, similarity: similarity, sort: sort
        ) else { return ([], nil) }

        // 筛选与相似度查询已限到首选行，只有全量页需要按组聚合。
        let aggregate = scope == .all
        let firstRowId = aggregate ? "MIN(p.rowid)" : "p.rowid"
        func maximum(_ value: String) -> String { aggregate ? "MAX(\(value))" : value }
        let sortExpression: String
        switch sort.keyKind {
        case .rowId:
            sortExpression = firstRowId
        case .date:
            // EXIF DateTimeOriginal 落库是 "YYYY:MM:DD HH:MM:SS"；ISO 是 "YYYY-MM-DD..."。
            // 先归一，再交给 strftime 产出固定宽度文本。未知/非法日期统一成 ''。
            let date = """
                CASE WHEN c.date_taken GLOB '????:??:??*'
                     THEN replace(substr(c.date_taken, 1, 10), ':', '-') || substr(c.date_taken, 11)
                     ELSE c.date_taken END
                """
            sortExpression = "COALESCE(strftime('%Y-%m-%dT%H:%M:%S', \(maximum(date))), '')"
        case .number:
            // 游标统一携带 REAL：rating 列是 INTEGER，不 CAST 会让 doubleValue 读成 0。
            sortExpression = sort == .ratingDesc
                ? "CAST(COALESCE(\(maximum("c.rating")), 0) AS REAL)"
                // 2.0 是“无建议”的排序哨兵（confidence 恒在 0...1）；ASC 时排最后，
                // 与 T0 §7.3 的 nulls-last 一致，且游标可原样携带。
                : "CAST(COALESCE(\(maximum("t.confidence")), 2.0) AS REAL)"
        }

        var sql = """
            WITH page AS (
              SELECT gid, first_rowid, sort_key FROM (
                SELECT COALESCE(NULLIF(p.asset_id, ''), p.id) AS gid,
                       \(firstRowId) AS first_rowid,
                       \(sortExpression) AS sort_key
                \(base.sql)
                \(aggregate ? "GROUP BY gid" : "")
              )
            """
        var params = base.params
        if let cursor {
            let op = sort.descending ? "<" : ">"
            let key: DBValue = switch sort.keyKind {
            case .rowId: .int(cursor.rowId)
            case .date: .text(cursor.dateKey ?? "")
            case .number: .real(cursor.numberKey ?? 0)
            }
            sql += " WHERE (sort_key \(op) ?) OR (sort_key = ? AND first_rowid > ?)"
            params.append(key)
            params.append(key)
            params.append(.int(cursor.rowId))
        }
        // 先 LIMIT 再展开变体。CROSS JOIN 固定以小页驱动 idx_photos_asset_group，
        // 同一条语句读到一致的快照，也无需再传整页 ID、分块、在 Swift 中重排。
        let direction = sort.descending ? "DESC" : "ASC"
        sql += """

              ORDER BY sort_key \(direction), first_rowid ASC LIMIT ?
            )
            SELECT \(PhotoRepo.photoPageColumns), page.first_rowid, page.sort_key
            FROM page CROSS JOIN photos p
            WHERE p.session_id = ? AND p.id IS NOT NULL AND COALESCE(NULLIF(p.asset_id, ''), p.id) = page.gid
              AND \(PhotoVisibility.visiblePredicate())
            ORDER BY page.sort_key \(direction), page.first_rowid, p.rowid
            """
        params.append(.int(Int64(limit)))
        params.append(.text(sessionId))

        // 同组变体连续且共享 first_rowid，页长按组计数。
        var lastGroupRowId: Int64?
        var groupCount = 0
        let result = try connection.prepare(sql).query(params)
        var rows: [PhotoPageRow] = []
        rows.reserveCapacity(result.count)
        for row in result {
            let first = row[13].intValue
            if first != lastGroupRowId {
                lastGroupRowId = first
                groupCount += 1
            }
            rows.append(try PhotoPageRow(row: row))
        }
        guard groupCount == limit, let rowId = lastGroupRowId, let key = result.last?.last else {
            return (rows, nil)
        }
        let next = CullingPageCursor(
            sort: sort, dateKey: key.textValue, numberKey: key.doubleValue, rowId: rowId)
        return (rows, next)
    }

    // MARK: - 计数

    public func countFiltered(sessionId: String, filter: CullingPageFilter) throws -> Int {
        try countRepresentatives(sessionId: sessionId, scope: .filtered, filter: filter, similarity: nil)
    }

    public func countSimilarity(sessionId: String, similarity: CullingSimilarityScope) throws -> Int {
        try countRepresentatives(sessionId: sessionId, scope: .similarityGroup,
                                 filter: CullingPageFilter(), similarity: similarity)
    }

    private func countRepresentatives(
        sessionId: String, scope: CullingScope, filter: CullingPageFilter,
        similarity: CullingSimilarityScope?
    ) throws -> Int {
        guard let base = assetSource(
            sessionId: sessionId, scope: scope, filter: filter, similarity: similarity
        ) else { return 0 }
        // 首选行聚合已将每组限制到一行，关联表也都有唯一键。
        let row = try connection.prepare("SELECT COUNT(*) \(base.sql)").get(base.params)
        return Int(row?[0].intValue ?? 0)
    }

    /// P0 / A1：当前 scope/filters 下的代表行 id（跨页"全选"与移出用）。
    ///
    /// 与 pageSorted 共用同一套 WHERE/代表行规则，只是不排序键集、只取 id：
    /// - 多取一行用于判断 truncated（UI 必须知道"没全选上"）；
    /// - 已归档照片同样被 PhotoVisibility 排除。
    public func representativeIds(
        sessionId: String,
        scope: CullingScope,
        filter: CullingPageFilter,
        similarity: CullingSimilarityScope?,
        limit: Int
    ) throws -> (ids: [String], truncated: Bool) {
        guard let base = assetSource(
            sessionId: sessionId, scope: scope, filter: filter, similarity: similarity
        ) else { return ([], false) }
        let sql = "SELECT p.id \(base.sql) ORDER BY p.rowid LIMIT ?"
        var params = base.params
        let limit = max(0, limit)
        params.append(.int(Int64(min(limit, Int.max - 1) + 1)))
        let rows = try connection.prepare(sql).query(params)
        let ids = rows.compactMap { $0[0].textValue }
        if ids.count > limit {
            return (Array(ids.prefix(limit)), true)
        }
        return (ids, false)
    }

    // MARK: - 谓词（原 CullingDecisionService 内联拼接）

    /// 仅在排序或筛选用到时关联辅助表。sort 为 nil 表示计数或全选，只看代表行。
    private func assetSource(
        sessionId: String, scope: CullingScope, filter: CullingPageFilter,
        similarity: CullingSimilarityScope?, sort: CullingSort? = nil
    ) -> (sql: String, params: [DBValue?])? {
        var sql = "FROM photos p"
        var params: [DBValue?] = []
        if scope != .all || sort == nil {
            // 先按组取最早的可见 RAW，缺失才回退到最早的可见照片。
            // 每组只扫描一次，再按 rowid 查照片，避免大组逐行重查所有变体。
            sql = """
                FROM (
                  SELECT \(PhotoRepo.preferredRowIdAggregateSQL(alias: "p2")) AS representative
                  FROM photos p2
                  WHERE p2.session_id = ? AND p2.id IS NOT NULL AND \(PhotoVisibility.visiblePredicate(alias: "p2"))
                  GROUP BY COALESCE(NULLIF(p2.asset_id, ''), p2.id)
                ) chosen CROSS JOIN photos p ON p.rowid = chosen.representative
                """
            params.append(.text(sessionId))
        }
        if sort?.keyKind == .date || sort == .ratingDesc ||
            (scope == .filtered && (filter.ratings?.isEmpty == false || filter.colorLabels?.isEmpty == false)) {
            sql += " LEFT JOIN photo_metadata_cache c ON c.photo_id = p.id"
        }
        if scope == .filtered && (filter.unreviewedOnly == true || filter.decisions?.isEmpty == false) {
            sql += " LEFT JOIN culling_decisions d ON d.session_id = p.session_id AND d.photo_id = p.id"
        }
        if sort == .triageConfidenceAsc {
            sql += " LEFT JOIN triage_suggestions t ON t.photo_id = p.id AND t.session_id = p.session_id"
            if let fingerprint = filter.triageFingerprint, let version = filter.triagePolicyVersion {
                sql += " AND t.input_fingerprint = ? AND t.policy_version = ?"
                params += [.text(fingerprint), .text(version)]
            }
        }

        switch scope {
        case .all:
            // 全量排序在所有可见变体上求 MIN/MAX，跨页选择仍只取代表行。
            if sort != nil {
                sql += " WHERE p.session_id = ? AND p.id IS NOT NULL AND \(PhotoVisibility.visiblePredicate())"
                params.append(.text(sessionId))
            }
        case .filtered:
            let clause = filteredWhere(sessionId: sessionId, filter: filter)
            if !clause.sql.isEmpty { sql += " WHERE \(clause.sql)" }
            params += clause.params
        case .similarityGroup:
            guard let similarity else { return nil }
            let clause = similarityClause(sessionId: sessionId, scope: similarity)
            sql += " WHERE \(clause.sql)"
            params += clause.params
        }
        return (sql, params)
    }

    /// TS: buildFilteredWhere —— matchesFilters 的精确下推（顺序与旧实现一致）。
    private func filteredWhere(
        sessionId: String,
        filter: CullingPageFilter
    ) -> (sql: String, params: [DBValue?]) {
        var clauses: [String] = []
        var params: [DBValue?] = []
        if filter.unreviewedOnly == true {
            clauses.append("COALESCE(d.decision, 'pending') = 'pending'")
        }
        if let decisions = filter.decisions, !decisions.isEmpty {
            let placeholders = decisions.map { _ in "?" }.joined(separator: ",")
            clauses.append("COALESCE(d.decision, 'pending') IN (\(placeholders))")
            params.append(contentsOf: decisions.map { .text($0) })
        }
        // 星级/色标只读唯一真相源 c（photo_metadata_cache）。
        if let ratings = filter.ratings, !ratings.isEmpty {
            let placeholders = ratings.map { _ in "?" }.joined(separator: ",")
            clauses.append("\(FilterFieldSQL.rating("c.rating")) IN (\(placeholders))")
            params.append(contentsOf: ratings.map { DBValue.real($0) })
        }
        if let colorLabels = filter.colorLabels, !colorLabels.isEmpty {
            let placeholders = colorLabels.map { _ in "?" }.joined(separator: ",")
            clauses.append("\(FilterFieldSQL.label("c.label")) IN (\(placeholders))")
            params.append(contentsOf: colorLabels.map { .text($0) })
        }
        if filter.metadataConflictOnly == true {
            // deliveries.photo_path 没有索引。先取一次冲突路径集合，再按会话和路径匹配照片。
            clauses.append("""
                p.filepath IN (
                  SELECT d.photo_path FROM deliveries d
                  JOIN delivery_sessions ds ON ds.delivery_id = d.id
                  WHERE ds.session_id = ? AND d.status = 'conflict'
                )
                """)
            params.append(.text(sessionId))
        }
        if let qualityStatus = filter.qualityStatus {
            switch qualityStatus {
            case .analysed, .failed:
                // json_valid() 防护历史行 result_json 非法的情形。
                clauses.append("""
                    json_extract(COALESCE((
                      SELECT a3.result_json
                      FROM asset_analysis a3
                      WHERE a3.asset_file_id = p.asset_file_id
                        AND a3.analysis_type = 'technical_quality'
                        AND json_valid(a3.result_json)
                      ORDER BY a3.updated_at DESC, a3.id DESC
                      LIMIT 1
                    ), '{}'), '$.status') = ?
                    """)
                params.append(.text(qualityStatus == .analysed ? "succeeded" : "failed"))
            case .unanalysed:
                clauses.append("""
                    NOT EXISTS (
                      SELECT 1 FROM asset_analysis a3
                      WHERE a3.asset_file_id = p.asset_file_id
                        AND a3.analysis_type = 'technical_quality'
                        AND json_valid(a3.result_json)
                    )
                    """)
            }
        }
        if let verdicts = filter.triageVerdicts, !verdicts.isEmpty {
            let placeholders = verdicts.map { _ in "?" }.joined(separator: ",")
            var gateClause = ""
            var gateParams: [DBValue?] = []
            if let fingerprint = filter.triageFingerprint,
               let policyVersion = filter.triagePolicyVersion {
                gateClause = " AND t2.input_fingerprint = ? AND t2.policy_version = ?"
                gateParams = [.text(fingerprint), .text(policyVersion)]
            }
            clauses.append("""
                EXISTS (
                  SELECT 1 FROM triage_suggestions t2
                  WHERE t2.session_id = p.session_id AND t2.photo_id = p.id
                    AND t2.verdict IN (\(placeholders))\(gateClause)
                )
                AND COALESCE(NULLIF(p.asset_id, ''), p.id) NOT IN (\(TriageRepo.humanDecidedAssetIdsSQL))
                """)
            params.append(contentsOf: verdicts.map { .text($0) })
            params.append(contentsOf: gateParams)
            params.append(.text(sessionId))
        }
        return (clauses.joined(separator: " AND "), params)
    }

    /// TS: buildSimilarityClause —— 相似度组成员关系的 SQL 谓词。
    private func similarityClause(
        sessionId: String,
        scope: CullingSimilarityScope
    ) -> (sql: String, params: [DBValue?]) {
        switch scope {
        case let .group(resultId, groupIndex):
            return (
                sql: """
                EXISTS (
                  SELECT 1 FROM similarity_result_members srm
                  WHERE srm.result_id = ? AND srm.group_index = ? AND srm.session_id = ?
                    AND srm.photo_id = p.id
                )
                """,
                params: [.int(resultId), .int(groupIndex), .text(sessionId)]
            )
        case .latest:
            // 预计算阈值层共享同一张表：裸 MAX(id) 会选中最新层而非 getLatest 解析到的
            // 分析/重聚类行，故 JS 侧相似度映射与 SQL 谓词必须一致。
            return (
                sql: """
                EXISTS (
                  SELECT 1 FROM similarity_result_members srm
                  WHERE srm.session_id = ? AND srm.photo_id = p.id
                    AND srm.result_id = (
                      SELECT MAX(id) FROM similarity_results
                      WHERE session_id = ? AND stats_json NOT LIKE '%"precomputed":true%'
                    )
                )
                """,
                params: [.text(sessionId), .text(sessionId)]
            )
        }
    }
}
