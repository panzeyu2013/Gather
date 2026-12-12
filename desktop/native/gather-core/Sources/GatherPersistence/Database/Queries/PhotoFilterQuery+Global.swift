import Foundation
import GatherProtocol

extension PhotoFilterQuery {
    /// TS: filterGlobally —— 引擎内钳制 limit 1..500 / offset ≥0。
    public func filterGlobally(
        criteria: FilterGroup,
        sortBy: String? = nil,
        sortOrder: String? = nil,
        limit: Int? = nil,
        offset: Int? = nil,
        sessionId: String? = nil
    ) throws -> [GlobalPhotoResult] {
        try connection.withReadSnapshot { reader in
            try PhotoFilterQuery(connection: reader).globalPhotoResults(
                criteria: criteria, sortBy: sortBy, sortOrder: sortOrder,
                limit: limit, offset: offset, sessionId: sessionId, includeTotal: false).photos
        }
    }

    public func searchGlobally(_ query: PhotoQuery) throws -> PhotoSearchResult {
        try connection.withReadSnapshot { reader in
            try PhotoFilterQuery(connection: reader).globalPhotoResults(
                criteria: query.criteria, sortBy: query.sortBy, sortOrder: query.sortOrder,
                limit: query.page.limit, offset: query.page.offset, sessionId: query.sessionId, includeTotal: true)
        }
    }

    private func globalPhotoResults(
        criteria: FilterGroup, sortBy: String?, sortOrder: String?, limit: Int?,
        offset: Int?, sessionId: String?, includeTotal: Bool
    ) throws -> PhotoSearchResult {
        let clause = try whereClause(criteria)
        // 主键索引探测与分页共用快照。旧库按行排除空串，NULL 仍遵循历史计数语义。
        let allIDsValid = try connection.prepare("""
            SELECT 1 FROM photos WHERE id IS NULL UNION ALL SELECT 1 FROM photos WHERE id = '' LIMIT 1
            """).get() == nil
        // 元数据缓存为空时所有值并列，按资产键排序即可，无需为每个候选查照片和元数据。
        var order = sortBy == nil ? "ORDER BY representatives.photo_rowid" : "ORDER BY representatives.asset_key"
        var sortSource = "WHERE representatives.photo_rowid IS NOT NULL"
        if let sortBy, try !Self.metadataFields.contains(sortBy) ||
            connection.prepare("SELECT 1 FROM photo_metadata_cache LIMIT 1").get() != nil {
            order = "ORDER BY \(resolveSortColumn(sortBy)) \(sortOrder == "asc" ? "ASC" : "DESC"), representatives.asset_key"
            sortSource = "JOIN photos p ON p.rowid = representatives.photo_rowid \(Self.metadataJoin(referencedBy: order))"
        }
        var params: [DBValue] = clause.params
        if let sessionId { params.append(.text(sessionId)) }
        let resultRows: String
        let membershipSource: String
        if let limit {
            var pageLimit = "LIMIT ?"
            params.append(.int(Int64(max(1, min(500, limit)))))
            if let offset {
                pageLimit += " OFFSET ?"
                params.append(.int(Int64(max(0, offset))))
            }
            // Choose the page first. Membership uses the existing asset and
            // photo ID indexes and includes visible members in other sessions.
            resultRows = "page"
            membershipSource = """
                page AS MATERIALIZED (
                  SELECT representatives.asset_key, representatives.photo_rowid
                  FROM representatives \(sortSource)
                  \(order) \(pageLimit)
                ), members AS MATERIALIZED (
                  SELECT page.asset_key, member.session_id, member_session.name AS session_name
                  FROM page CROSS JOIN photos member ON (
                    (member.asset_id = page.asset_key AND member.asset_id <> '')
                    OR (member.id = page.asset_key AND (member.asset_id IS NULL OR member.asset_id = ''))
                  )
                  JOIN sessions member_session ON member_session.id = member.session_id
                  WHERE member.id <> '' AND \(PhotoVisibility.visiblePredicate(alias: "member"))
                  GROUP BY page.asset_key, member.session_id
                  ORDER BY MIN(member.rowid)
                ),
                """
        } else {
            resultRows = "representatives"
            membershipSource = """
                members AS MATERIALIZED (
                  SELECT COALESCE(NULLIF(member.asset_id, ''), member.id) AS asset_key,
                         member.session_id, member_session.name AS session_name
                  FROM photos member JOIN sessions member_session ON member_session.id = member.session_id
                  WHERE member.id <> '' AND \(PhotoVisibility.visiblePredicate(alias: "member"))
                  GROUP BY asset_key, member.session_id
                  ORDER BY MIN(member.rowid)
                ),
                """
        }
        let pageDetails = """
            \(resultRows) AS representatives JOIN photos p ON p.rowid = representatives.photo_rowid
            LEFT JOIN photo_metadata_cache pmc ON p.id = pmc.photo_id
            JOIN sessions s ON p.session_id = s.id
            LEFT JOIN asset_rollup ON asset_rollup.asset_key = representatives.asset_key
            """
        // The count drives a left join so an empty page still returns the total.
        // Counting asset keys preserves the existing exclusion of a NULL key.
        let source = includeTotal
            ? "(SELECT COUNT(asset_key) AS total FROM representatives) AS totals LEFT JOIN (\(pageDetails)) ON TRUE"
            : pageDetails
        let sql = [
            "WITH representatives AS\(includeTotal ? " MATERIALIZED" : "") (",
            representativeAssetsSQL(clause, sessionId: sessionId, allIDsValid: allIDsValid), "),",
            membershipSource,
            "asset_rollup AS (",
            // ID 与名称按工作区成对去重，JSON 保留同名、空串和逗号。单工作区直接用代表行。
            "SELECT asset_key, json_group_array(session_id) AS session_ids,",
            "json_group_array(session_name) AS session_names FROM members GROUP BY asset_key HAVING COUNT(*) > 1",
            ")",
            "SELECT p.id AS photo_id, COALESCE(NULLIF(p.asset_id, ''), p.id) AS asset_id,",
            "p.session_id, s.name AS session_name, p.filename, p.filepath, p.status,",
            "COALESCE(pmc.rating, 0) AS rating, COALESCE(pmc.label, '') AS label,",
            "COALESCE(pmc.keywords, '[]') AS keywords,",
            "asset_rollup.session_ids AS session_ids,",
            "asset_rollup.session_names AS session_names",
            includeTotal ? ", totals.total, representatives.photo_rowid" : "",
            "FROM \(source)",
            order,
        ].joined(separator: " ")

        let rows = try connection.prepare(sql).query(params)
        let photos = rows.compactMap { row -> GlobalPhotoResult? in
            if includeTotal, row[13].intValue == nil { return nil }
            return GlobalPhotoResult(
                photoId: row[0].textValue ?? "",
                assetId: row[1].textValue ?? "",
                sessionId: row[2].textValue ?? "",
                sessionName: row[3].textValue ?? "",
                sessionIds: row[10].textValue.map(parseStringArray) ?? [row[2].textValue ?? ""],
                sessionNames: row[11].textValue.map(parseStringArray) ?? [row[3].textValue ?? ""],
                filename: row[4].textValue ?? "",
                filepath: row[5].textValue ?? "",
                status: row[6].textValue ?? "",
                rating: row[7].doubleValue
                    ?? row[7].intValue.map(Double.init) ?? 0,
                label: row[8].textValue ?? "",
                keywords: row[9].textValue.map(parseStringArray) ?? []
            )
        }
        let total = includeTotal ? Int(rows.first?[12].intValue ?? 0) : photos.count
        return PhotoSearchResult(photos: photos, total: total)
    }

    private func parseStringArray(_ json: String) -> [String] {
        guard json != "[]", let data = json.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [Any]
        else { return [] }
        return parsed.compactMap { $0 as? String }
    }

    /// 图库“全选”专用：一次 CTE 取代表行 id，最多 20k。
    public func filterGloballyIDs(
        criteria: FilterGroup,
        sessionId: String,
        limit: Int
    ) throws -> [String] {
        try matchingGlobalIDRows(criteria: criteria, sessionId: sessionId, bound: Self.selectionLimit(limit))
            .compactMap { $0[0].textValue }
    }

    public func selectGlobally(
        criteria: FilterGroup, sessionId: String, limit: Int
    ) throws -> (ids: [String], truncated: Bool) {
        try connection.withReadSnapshot { snapshot in
            let query = PhotoFilterQuery(connection: snapshot)
            let pageLimit = Self.selectionLimit(limit)
            let rows = try query.matchingGlobalIDRows(criteria: criteria, sessionId: sessionId, bound: pageLimit + 1)
            let ids = rows.prefix(pageLimit).compactMap { $0[0].textValue }
            return (ids, rows.count > ids.count)
        }
    }

    private static func selectionLimit(_ limit: Int) -> Int { max(1, min(20_000, limit)) }

    func gallerySelection(
        sessionId: String, criteria: FilterGroup, expandVariants: Bool, limit: Int
    ) throws -> (ids: [String], truncated: Bool) {
        let clause = try whereClause(criteria)
        let predicate = clause.sql.isEmpty ? "1=1" : clause.sql
        let bound = Self.selectionLimit(limit)
        let memberPredicate = """
            p.session_id = ? AND COALESCE(NULLIF(p.asset_id, ''), p.id) = assets.asset_key
            AND \(PhotoVisibility.visiblePredicate(alias: "p")) AND p.id <> ''
            """
        // Gallery admits an asset when any visible member matches, then renders all
        // of its visible variants or chooses the representative by member role.
        let selection: String
        if expandVariants {
            selection = """
                SELECT p.id FROM assets CROSS JOIN photos p ON \(memberPredicate)
                ORDER BY assets.first_rowid, p.rowid LIMIT ?
                """
        } else {
            selection = """
                SELECT (
                  SELECT p.id FROM photos p LEFT JOIN asset_members am ON am.file_id = p.asset_file_id
                  WHERE \(memberPredicate)
                  ORDER BY CASE am.member_role WHEN 'raw' THEN 0 WHEN 'camera_jpeg' THEN 1 ELSE 2 END, p.rowid
                  LIMIT 1
                ) FROM assets ORDER BY assets.first_rowid
                """
        }
        var params: [DBValue] = [.text(sessionId)] + clause.params + [.int(Int64(bound + 1)), .text(sessionId)]
        if expandVariants { params.append(.int(Int64(bound + 1))) }
        let rows = try connection.prepare("""
            WITH assets AS MATERIALIZED (
              SELECT COALESCE(NULLIF(p.asset_id, ''), p.id) AS asset_key, MIN(p.rowid) AS first_rowid
              FROM photos p \(Self.metadataJoin(referencedBy: clause.sql))
              WHERE p.session_id = ? AND (\(predicate)) AND \(PhotoVisibility.visiblePredicate()) AND p.id <> ''
              GROUP BY asset_key
              ORDER BY first_rowid
              LIMIT ?
            )
            \(selection)
            """).query(params)
        return (rows.prefix(bound).compactMap { $0[0].textValue }, rows.count > bound)
    }

    private func matchingGlobalIDRows(criteria: FilterGroup, sessionId: String, bound: Int) throws -> [[DBValue]] {
        let clause = try whereClause(criteria)
        // 先限制代表行，再回表取 ID。缺主键的旧资产仍计入截断标记，排在可选行之后。
        let sql = """
            SELECT p.id AS photo_id
            FROM (\(representativeAssetsSQL(clause, sessionId: sessionId, forSelection: true))) chosen
            LEFT JOIN photos p ON p.rowid = chosen.photo_rowid
            ORDER BY chosen.photo_rowid NULLS LAST
            """
        var params = clause.params
        params.append(.text(sessionId))
        params.append(.int(Int64(bound)))
        return try connection.prepare(sql).query(params)
    }

    public func countGlobally(criteria: FilterGroup, sessionId: String? = nil) throws -> Int {
        let clause = try whereClause(criteria)
        let membershipFilter = membershipSql(sessionId)
        var params = clause.params
        if let sessionId { params.append(.text(sessionId)) }
        guard let row = try connection.prepare("""
            SELECT COUNT(DISTINCT COALESCE(NULLIF(p.asset_id, ''), p.id)) AS count
            FROM photos p \(Self.metadataJoin(referencedBy: clause.sql))
            WHERE (\(clause.sql.isEmpty ? "1=1" : clause.sql)) \(membershipFilter)
              AND p.id IS NOT '' AND \(PhotoVisibility.visiblePredicate())
        """).get(params) else { return 0 }
        return Int(row[0].intValue ?? 0)
    }

    /// TS: countPhotos —— __global__ 时 asset 去重。
    public func countPhotos(sessionId: String, criteria: FilterGroup) throws -> Int {
        let clause = try whereClause(criteria)
        let sessionFilter = sessionId == "__global__" ? "1=1" : "p.session_id = ?"
        let allParams: [DBValue] = sessionId == "__global__" ? clause.params : [.text(sessionId)] + clause.params
        let countExpression = sessionId == "__global__"
            ? "COUNT(DISTINCT COALESCE(NULLIF(p.asset_id, ''), p.id))"
            : "COUNT(DISTINCT p.id)"
        guard let row = try connection.prepare("""
            SELECT \(countExpression) AS count
            FROM photos p \(Self.metadataJoin(referencedBy: clause.sql))
            WHERE \(sessionFilter) AND (\(clause.sql.isEmpty ? "1=1" : clause.sql))
              AND p.id IS NOT '' AND \(PhotoVisibility.visiblePredicate())
        """).get(allParams) else { return 0 }
        return Int(row[0].intValue ?? 0)
    }

    // Filters and sort keys emit metadata references with the pmc alias. User values are bound.
    static func metadataJoin(referencedBy sql: String) -> String {
        sql.contains("pmc.") ? "LEFT JOIN photo_metadata_cache pmc ON pmc.photo_id = p.id" : ""
    }

    private func representativeAssetsSQL(
        _ clause: FilterWhereClause, sessionId: String?, forSelection: Bool = false, allIDsValid: Bool = false
    ) -> String {
        let key = "COALESCE(NULLIF(p.asset_id, ''), p.id)"
        let limit = forSelection ? "HAVING \(key) IS NOT NULL ORDER BY photo_rowid NULLS LAST LIMIT ?" : ""
        return """
        SELECT \(forSelection ? "" : "\(key) AS asset_key,")
               \(PhotoRepo.preferredGroupRowIDSQL(alias: "p", allIDsValid: allIDsValid)) AS photo_rowid
        FROM photos p \(Self.metadataJoin(referencedBy: clause.sql))
        WHERE (\(clause.sql.isEmpty ? "1=1" : clause.sql)) \(membershipSql(sessionId))
          \(allIDsValid ? "" : "AND p.id IS NOT ''") AND \(PhotoVisibility.visiblePredicate())
        GROUP BY \(key) \(limit)
        """
    }

    private func membershipSql(_ sessionId: String?) -> String {
        // 选中工作区时必须限制代表行本身属于该会话；只要求"资产在该会话有成员"
        // 会让跨会话资产把别的会话行选成代表，UI 打开后跳到错误会话。
        guard sessionId != nil else { return "" }
        return "AND p.session_id = ?"
    }
}

extension PhotoFilterQuerying {
    public func searchGlobally(_ query: PhotoQuery) throws -> PhotoSearchResult {
        try withReadSnapshot { snapshot in
            let photos = try snapshot.filterGlobally(
                criteria: query.criteria, sortBy: query.sortBy, sortOrder: query.sortOrder,
                limit: query.page.limit, offset: query.page.offset, sessionId: query.sessionId)
            let total = try snapshot.countGlobally(criteria: query.criteria, sessionId: query.sessionId)
            return PhotoSearchResult(photos: photos, total: total)
        }
    }

    public func selectGlobally(
        criteria: FilterGroup, sessionId: String, limit: Int
    ) throws -> (ids: [String], truncated: Bool) {
        try withReadSnapshot { snapshot in
            let ids = try snapshot.filterGloballyIDs(criteria: criteria, sessionId: sessionId, limit: limit)
            let total = try snapshot.countGlobally(criteria: criteria, sessionId: sessionId)
            return (ids, total > ids.count)
        }
    }
}
