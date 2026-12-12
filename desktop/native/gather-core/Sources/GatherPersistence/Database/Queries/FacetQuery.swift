// desktop/native/gather-core/Sources/GatherPersistence/Database/Queries/FacetQuery.swift
// P1 / C：facet 计数（一次往返、按维度 GROUP BY、排除自身维度）。
// P1 下一波 §3.6.4：新增 keyword 维（层级下钻 + 按逻辑资产去重）。
//
// 语义（与 Lightroom / Bridge 的筛选面板一致）：
// - 同维多选取并集、跨维取交集 → 计算某一维的计数时，必须先把该维自己的规则
//   从条件树里剔除（FilterGroup.removing），否则选了机身 A 之后镜头只剩 A 的；
// - 计数口径必须与网格一致（同 session、同 base 条件），否则面板数字对不上列表。
//
// keyword 维为什么单独一条 SQL：
// - 关键词在 photo_keywords（一张照片多行），其它维在 photo_metadata_cache 的单行；
// - 网格按逻辑资产（COALESCE(asset_id, id)）出图，因此 facet 必须
//   COUNT(DISTINCT COALESCE(NULLIF(p.asset_id,''), p.id))，不能用行数计数，
//   更不能拿 keywords.usage_count 当展示计数（它只是排序权重）。
//
// 刻意不复用 PhotoFilterQuery.filterPhotos：那条 SQL 带 SELECT DISTINCT 与
// face_count 相关子查询，是给分页网格用的；facet 只要 COUNT。
import Foundation
import GatherProtocol

public struct FacetBucket: Codable, Equatable, Sendable {
    public var value: String
    public var count: Int

    public init(value: String, count: Int) {
        self.value = value
        self.count = count
    }
}

public enum FacetDimension: String, Codable, CaseIterable, Sendable {
    case camera
    case lens
    case iso
    case year
    case label
    case keyword
    /// Wave2 / task-14：场景/事件标签（photo_keywords 中 `SemanticKeywordPath.scene` 子树的下一段）。
    case scene
    /// Wave2 / task-14：人物（person_photos；桶值 = persons.name）。
    case person

    /// 用于剔除同维规则时匹配的 FilterRule.field。
    ///
    /// scene 复用 keyword_path：场景桶的选择规则就是 `keyword_path starts_with`，
    /// 这样"选了一个场景之后场景维仍然列其它场景（并集）、其它维按场景收窄"的
    /// 口径与 keyword 维完全一致，不需要第二套规则类型。
    /// person 复用图库既有的 `person` 规则字段（PhotoFilterQuery 的 persons EXISTS）。
    public var field: String {
        switch self {
        case .camera: FilterFields.cameraModel
        case .lens: FilterFields.lensModel
        case .iso: FilterFields.iso
        case .year: FilterFields.dateTaken
        case .label: FilterFields.label
        case .keyword: FilterFields.keywordPath
        case .scene: FilterFields.keywordPath
        case .person: Self.personField
        }
    }

    /// 图库 `person` 过滤条件的字段名（FilterFields 在 Protocol 里没有该常量，
    /// 这里保留唯一副本；PhotoFilterQuery.buildPersonCondition 消费同一字面量）。
    static let personField = "person"

    /// SQL 投影：必须与 field 的语义一致（year 是 date_taken 的前 4 位）。
    /// keyword 维不在 photo_metadata_cache 上，投影见 keywordBuckets。
    var expression: String {
        switch self {
        case .camera: "pmc.camera_model"
        case .lens: "pmc.lens_model"
        case .iso: "CAST(pmc.iso AS TEXT)"
        case .year: "substr(pmc.date_taken, 1, 4)"
        case .label: "pmc.label"
        // keyword/scene/person 不在 photo_metadata_cache 单行上，各有专用 SQL：
        // keyword → keywordBuckets、scene → keywordBuckets(prefix:)、person → personBuckets。
        case .keyword, .scene, .person: ""
        }
    }
}

public final class FacetQuery {
    private let connection: DBConnection
    /// 共享的 WHERE 构建器：facet 与带 criteria 的分页必须走同一条 clause，
    /// 否则面板里的计数与网格行数对不上（§3.6 的"同口径"红线）。
    /// LivePhotoAPI 的 page(criteria:) 复用它，因此这里不另建一份。
    public let filterQuery: PhotoFilterQuery

    public init(connection: DBConnection) {
        self.connection = connection
        self.filterQuery = PhotoFilterQuery(connection: connection)
    }

    /// 单维 facet；sessionId == "__global__" 时不加会话过滤（与 filterPhotos 同语义）。
    ///
    /// - keywordPrefix：仅 keyword 维生效（下钻节点；nil = 顶级桶）。
    ///   语义是"只看该节点及其子孙的照片，桶名取下一段"，与 FilterRule.keywordPath
    ///   的 starts_with 规则一致（点 A 之后面板列出 A 的子级，而不是全库首段）。
    public func buckets(
        sessionId: String,
        criteria: FilterGroup,
        dimension: FacetDimension,
        limit: Int = 60,
        keywordPrefix: String? = nil
    ) throws -> [FacetBucket] {
        switch dimension {
        case .keyword:
            return try keywordBuckets(
                sessionId: sessionId, criteria: criteria, limit: limit,
                prefix: keywordPrefix, pruning: .keywordDimension)
        case .scene:
            // 场景桶 = 默认根子树下的下一段；桶值即"图库 scene 字段"的值
            // （选择规则 keyword_path starts_with <root>|<桶值>）。
            return try keywordBuckets(
                sessionId: sessionId,
                criteria: criteria,
                limit: limit,
                prefix: SemanticKeywordPath.scene,
                pruning: .sceneDimension)
        case .person:
            return try personBuckets(
                sessionId: sessionId, criteria: criteria, limit: limit)
        case .camera, .lens, .iso, .year, .label:
            return try metadataBuckets(
                sessionId: sessionId, criteria: criteria.removing(field: dimension.field),
                dimensions: [dimension], limit: limit)[dimension] ?? []
        }
    }

    /// Dimensions with the same pruned filter can share the expensive choice of
    /// the representative photo. Each bucket still has its own count and limit.
    private func metadataBuckets(
        sessionId: String,
        criteria: FilterGroup,
        dimensions: [FacetDimension],
        limit: Int
    ) throws -> [FacetDimension: [FacetBucket]] {
        let clause = try filterQuery.whereClause(criteria)
        let sessionFilter = sessionId == "__global__" ? "1=1" : "p.session_id = ?"
        let projection = dimensions.enumerated()
            .map { "\($0.element.expression) AS v\($0.offset)" }.joined(separator: ", ")
        let visible = "\(sessionFilter) AND \(PhotoVisibility.visiblePredicate())"
        let joinMetadata = "LEFT JOIN photo_metadata_cache pmc ON pmc.photo_id = p.id"
        let filter = clause.sql.isEmpty ? "" : " AND (\(clause.sql))"
        // Filter variants before choosing the earliest matching RAW or photo.
        // Grouping rowids avoids ranking and projecting every matching variant.
        let representatives = """
            SELECT \(projection)
            FROM (
              SELECT \(PhotoRepo.preferredGroupRowIDSQL(alias: "p")) AS photo_rowid
              FROM photos p
              \(clause.sql.contains("pmc.") ? joinMetadata : "")
              WHERE \(visible)\(filter)
              GROUP BY COALESCE(NULLIF(p.asset_id, ''), p.id)
            ) picked CROSS JOIN photos p ON p.rowid = picked.photo_rowid
            \(joinMetadata)
            """
        let queries = dimensions.indices.map { index in
            let column = "v\(index)"
            return """
                SELECT dimension_index, v, n FROM (
                  SELECT \(index) AS dimension_index, \(column) AS v, COUNT(*) AS n
                  FROM representatives
                  WHERE \(column) IS NOT NULL AND \(column) <> ''
                  GROUP BY \(column)
                  ORDER BY n DESC, v ASC
                  LIMIT ?
                )
                """
        }
        let materialized = dimensions.count > 1 ? " MATERIALIZED" : ""
        let sql = """
            WITH representatives AS\(materialized) (
              \(representatives)
            )
            \(queries.joined(separator: "\nUNION ALL\n"))
            ORDER BY dimension_index, n DESC, v ASC
            """
        var params: [DBValue] = sessionId == "__global__" ? clause.params : [.text(sessionId)] + clause.params
        params += Array(repeating: .int(Int64(max(1, limit))), count: dimensions.count)
        var result = Dictionary(uniqueKeysWithValues: dimensions.map { ($0, [FacetBucket]()) })
        for row in try connection.prepare(sql).query(params) {
            guard let index = row[0].intValue, dimensions.indices.contains(Int(index)) else { continue }
            result[dimensions[Int(index)], default: []].append(
                FacetBucket(value: row[1].textValue ?? "", count: Int(row[2].intValue ?? 0)))
        }
        return result
    }

    /// keyword 维：顶级桶（首段）或下钻桶（prefix 之后的下一段）。
    ///
    /// 计数口径 = 网格口径：COUNT(DISTINCT COALESCE(NULLIF(asset_id,''), id))。
    /// 下钻用**范围**比较（[prefix|, prefix|\u{10FFFF})）而不是 LIKE 'prefix%'：
    /// 默认 LIKE 是大小写不敏感，走不了 idx_photo_keywords_path，还会把
    /// "pathology" 当成 "path" 的子孙。
    public func keywordBuckets(
        sessionId: String,
        criteria: FilterGroup,
        limit: Int = 60,
        prefix: String?
    ) throws -> [FacetBucket] {
        try keywordBuckets(
            sessionId: sessionId, criteria: criteria, limit: limit, prefix: prefix,
            pruning: .keywordDimension)
    }

    /// keyword_path 同维剔除的"来源"区分（Wave4b / task-44，P2）：
    ///
    /// scene 与 keyword 两个 facet 维都把规则落在 `keyword_path` 上，但语义不同：
    /// - scene 选择 = 值在 `SemanticKeywordPath.scene` 子树下的规则；
    /// - keyword 选择 = 其余 keyword_path 规则（图库层级下钻/保存查询）。
    ///
    /// 直接 `removing(field: keyword_path)` 会把另一维的规则也剔掉：
    /// - 算 scene 桶时丢掉关键字下钻 → 场景计数不受网格约束（facet 数 ≠ 网格数）；
    /// - 算 keyword 桶时丢掉场景选择 → 关键词计数不受场景约束。
    /// 这里按"值是否在 scene 子树"区分来源，只剔除本维自己的规则。
    private enum KeywordPathPruning {
        /// 两个都剔除（保留给显式需要的调用方；当前无生产调用）。
        case all
        /// keyword 维：剔除 keyword_path 规则中**不在 scene 子树**的那批（= 关键字自己的下钻）。
        case keywordDimension
        /// scene 维：只剔除 scene 子树下的规则（= 场景自己的选择）。
        case sceneDimension
    }

    private func keywordBuckets(
        sessionId: String,
        criteria: FilterGroup,
        limit: Int,
        prefix: String?,
        pruning: KeywordPathPruning
    ) throws -> [FacetBucket] {
        let scoped = Self.pruningKeywordPathRules(criteria, mode: pruning)
        let clause = try filterQuery.whereClause(scoped)
        let sessionFilter = sessionId == "__global__" ? "1=1" : "p.session_id = ?"
        let metadataJoin = clause.sql.contains("pmc.") ? "LEFT JOIN photo_metadata_cache pmc ON pmc.photo_id = p.id" : ""
        // Appending a delimiter also terminates the last segment. SQLite's
        // length and substr count prefix characters in the same units.
        let bucketExpr = """
            substr(pk.keyword_path, length(?) + 2,
                   instr(substr(pk.keyword_path, length(?) + 2) || '|', '|') - 1)
            """
        let topExpr = """
            CASE WHEN instr(pk.keyword_path, '|') > 0
                 THEN substr(pk.keyword_path, 1, instr(pk.keyword_path, '|') - 1)
                 ELSE pk.keyword_path END
            """
        let prefix = prefix.flatMap { $0.isEmpty ? nil : $0 }
        let prefixBounds = prefix.map {
            [DBValue.text(KeywordPathSQL.subtreeLowerBound($0)), .text(KeywordPathSQL.subtreeUpperBound($0))]
        } ?? []
        // The exact node has no next segment. Scan the descendant range directly.
        let prefixFilter = prefix != nil
            ? " AND pk.keyword_path >= ? AND pk.keyword_path < ?"
            : ""
        var source = "photo_keywords pk JOIN photos p ON p.id = pk.photo_id"
        if sessionId == "__global__", clause.sql.isEmpty, prefix == nil || prefix == SemanticKeywordPath.scene {
            // For a dense subtree, visit the photo rows in order and seek its
            // keywords by (photo_id, keyword_path). An indexed probe bounds the
            // work. Drill-downs already use the range scan for their prefix.
            let dense = try connection.prepare("""
                SELECT EXISTS (
                  SELECT 1 FROM photo_keywords pk WHERE 1=1\(prefixFilter)
                  LIMIT 1 OFFSET (SELECT COUNT(*) * 2 / 3 FROM photos)
                )
                """).get(prefixBounds)?[0].intValue == 1
            if dense { source = "photos p CROSS JOIN photo_keywords pk ON pk.photo_id = p.id" }
        }
        // Sort the empty segment after every real bucket. This avoids evaluating
        // the bucket expression again for each association just to reject it.
        let sql = """
            SELECT v, COUNT(DISTINCT asset_key) AS n FROM (
              SELECT \(prefix != nil ? bucketExpr : topExpr) AS v,
                     COALESCE(NULLIF(p.asset_id, ''), p.id) AS asset_key
              FROM \(source)
              \(metadataJoin)
              WHERE \(sessionFilter) AND (\(clause.sql.isEmpty ? "1=1" : clause.sql))
                AND \(PhotoVisibility.visiblePredicate(alias: "p"))\(prefixFilter)
            )
            GROUP BY v
            ORDER BY v = '' ASC, n DESC, v ASC
            LIMIT ?
            """
        var params: [DBValue] = prefix.map { [.text($0), .text($0)] } ?? []
        if sessionId != "__global__" { params.append(.text(sessionId)) }
        params.append(contentsOf: clause.params)
        params.append(contentsOf: prefixBounds)
        params.append(.int(Int64(max(1, limit))))
        return try connection.prepare(sql).query(params).compactMap { row in
            guard let value = row[0].textValue, !value.isEmpty else { return nil }
            return FacetBucket(value: value, count: Int(row[1].intValue ?? 0))
        }
    }

    /// 递归剔除 keyword_path 同维规则（只在本维语义下），AND 上下文语义与
    /// `FilterGroup.removing(field:)` 一致（OR/NOT 组内不剔除，避免改变语义）。
    private static func pruningKeywordPathRules(
        _ group: FilterGroup, mode: KeywordPathPruning, andContext: Bool = true
    ) -> FilterGroup {
        var result = group
        let canRemove = andContext && group.logic == .and
        result.conditions = group.conditions.compactMap { condition in
            switch condition {
            case .rule(let rule):
                guard canRemove, rule.field == FilterFields.keywordPath else {
                    return .rule(rule)
                }
                let isScene = isSceneKeywordRule(rule)
                switch mode {
                case .all: return nil
                case .keywordDimension: return isScene ? .rule(rule) : nil
                case .sceneDimension: return isScene ? nil : .rule(rule)
                }
            case .group(let sub):
                let pruned = pruningKeywordPathRules(sub, mode: mode, andContext: canRemove)
                if canRemove, pruned.conditions.isEmpty { return nil }
                return .group(pruned)
            }
        }
        return result
    }

    /// 该 keyword_path 规则是否属于"场景"来源：值落在默认场景根（含根本身）。
    /// 只认字符串字面量规则；其它值类型/字段一律按 keyword 维处理（保守）。
    static func isSceneKeywordRule(_ rule: FilterRule) -> Bool {
        guard rule.field == FilterFields.keywordPath,
              case .string(let raw) = rule.value else { return false }
        let normalized = raw.hasSuffix("|") ? String(raw.dropLast()) : raw
        return normalized == SemanticKeywordPath.scene
            || normalized.hasPrefix(SemanticKeywordPath.scene + "|")
    }

    /// person 维：桶值 = persons.name，计数口径与网格一致
    /// （COUNT(DISTINCT COALESCE(NULLIF(asset_id,''), id))，同 keyword 维）。
    ///
    /// 为什么用 EXISTS 式的 JOIN 而不是 person_photos 行数：一张照片可能有多条
    /// face_observations 指向同一个人，行数会把人物计数虚高。
    /// 同维剔除：`criteria.removing(field: "person")`，否则选了"张三"后人物维只剩张三。
    public func personBuckets(
        sessionId: String,
        criteria: FilterGroup,
        limit: Int = 60
    ) throws -> [FacetBucket] {
        let scoped = criteria.removing(field: FacetDimension.person.field)
        let clause = try filterQuery.whereClause(scoped)
        let sessionFilter = sessionId == "__global__" ? "1=1" : "p.session_id = ?"
        let metadataJoin = clause.sql.contains("pmc.") ? "LEFT JOIN photo_metadata_cache pmc ON pmc.photo_id = p.id" : ""
        let sql = """
            SELECT per.name AS v,
                   COUNT(DISTINCT COALESCE(NULLIF(p.asset_id, ''), p.id)) AS n
            FROM person_photos pp
            JOIN persons per ON per.id = pp.person_id
            JOIN photos p ON p.id = pp.photo_id
            \(metadataJoin)
            WHERE \(sessionFilter) AND (\(clause.sql.isEmpty ? "1=1" : clause.sql))
              AND \(PhotoVisibility.visiblePredicate(alias: "p"))
              AND per.name IS NOT NULL AND per.name <> ''
            GROUP BY per.name
            ORDER BY n DESC, v ASC
            LIMIT ?
            """
        var params: [DBValue] = sessionId == "__global__" ? clause.params : [.text(sessionId)] + clause.params
        params.append(.int(Int64(max(1, limit))))
        return try connection.prepare(sql).query(params).map { row in
            FacetBucket(value: row[0].textValue ?? "", count: Int(row[1].intValue ?? 0))
        }
    }

    /// 多个元数据维度共享相同 WHERE 下的代表行，其余维度保留各自的关联关系。
    public func buckets(
        sessionId: String,
        criteria: FilterGroup,
        dimensions: [FacetDimension],
        limit: Int = 60,
        keywordPrefix: String? = nil
    ) throws -> [FacetDimension: [FacetBucket]] {
        guard !dimensions.isEmpty else { return [:] }
        if dimensions.count == 1, let dimension = dimensions.first {
            return [dimension: try buckets(
                sessionId: sessionId, criteria: criteria, dimension: dimension,
                limit: limit, keywordPrefix: keywordPrefix)]
        }
        return try connection.withReadSnapshot { reader in
            try FacetQuery(connection: reader).groupedBuckets(
                sessionId: sessionId, criteria: criteria, dimensions: dimensions,
                limit: limit, keywordPrefix: keywordPrefix)
        }
    }

    private func groupedBuckets(
        sessionId: String, criteria: FilterGroup, dimensions: [FacetDimension],
        limit: Int, keywordPrefix: String?
    ) throws -> [FacetDimension: [FacetBucket]] {
        var result: [FacetDimension: [FacetBucket]] = [:]
        var metadata: [(criteria: FilterGroup, dimensions: [FacetDimension])] = []
        var seen = Set<FacetDimension>()
        for dimension in dimensions where seen.insert(dimension).inserted {
            switch dimension {
            case .keyword, .scene, .person:
                result[dimension] = try buckets(
                    sessionId: sessionId, criteria: criteria, dimension: dimension,
                    limit: limit, keywordPrefix: keywordPrefix)
            case .camera, .lens, .iso, .year, .label:
                let scoped = criteria.removing(field: dimension.field)
                if let index = metadata.firstIndex(where: { $0.criteria == scoped }) {
                    metadata[index].dimensions.append(dimension)
                } else {
                    metadata.append((scoped, [dimension]))
                }
            }
        }
        for group in metadata {
            for (dimension, buckets) in try metadataBuckets(
                sessionId: sessionId, criteria: group.criteria, dimensions: group.dimensions, limit: limit
            ) {
                result[dimension] = buckets
            }
        }
        return result
    }
}
