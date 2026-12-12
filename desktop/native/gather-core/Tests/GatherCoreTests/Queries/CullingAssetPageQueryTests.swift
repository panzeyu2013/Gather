// desktop/native/gather-core/Tests/GatherCoreTests/Queries/CullingAssetPageQueryTests.swift
// CullingAssetPageQuery 的 SQL 边界（真实 SQLite）。
// 服务层 CullingPaginationTests 已覆盖端到端装配；这里只钉 Query 的 SQL 契约：
// 整组装配/严格游标、空数组与 false 选项不下推、COALESCE 兜底、冲突交付作用域、
// similarity 成员+首选行、大页展开。

import Foundation
import Testing
import GatherProtocol
import GatherTestSupport
@testable import GatherPersistence

@Suite("CullingAssetPageQuery SQL 边界")
struct CullingAssetPageQueryBoundaryTests {
    @Test("导入顺序跨越稀疏会话时仍按首个可见变体翻页")
    func importOrderAcrossSparseSession() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        try queryInsertSession(db, id: "other")
        try queryInsertAsset(db, id: "paired")
        try queryInsertAsset(db, id: "")
        try queryInsertPhoto(db, id: "archived", sessionId: "s", assetId: "paired")
        _ = try db.prepare("UPDATE photos SET archived_at = '2026-01-01' WHERE id = 'archived'").run([])
        try queryInsertPhoto(db, id: "jpeg", sessionId: "s", assetId: "paired")
        try queryInsertPhoto(db, id: "legacy-1", sessionId: "s", assetId: "")
        try queryInsertPhoto(db, id: "raw", sessionId: "s", filepath: "/shots/paired.NEF", assetId: "paired")
        try queryInsertPhoto(db, id: "legacy-2", sessionId: "s", assetId: "")
        for i in 1...12 {
            try queryInsertPhoto(db, id: "other\(i)", sessionId: "other")
        }
        try queryInsertPhoto(db, id: "tail", sessionId: "s")
        try db.exec("UPDATE photos SET rowid = 1000000 WHERE id = 'tail'")

        let query = CullingAssetPageQuery(connection: db)
        func page(after cursor: CullingPageCursor? = nil, limit: Int) throws
            -> (rows: [PhotoPageRow], cursor: CullingPageCursor?) {
            try query.pageSorted(
                sessionId: "s", scope: .all, filter: .init(), similarity: nil,
                sort: .importOrder, cursor: cursor, limit: limit)
        }
        let first = try page(limit: 2)
        #expect(first.rows.map(\.id) == ["jpeg", "raw", "legacy-1"])
        #expect(first.cursor?.rowId == 3)
        let next = try page(after: first.cursor, limit: 1)
        #expect(next.rows.map(\.id) == ["legacy-2"])
        #expect(next.cursor?.rowId == 5)
        let sparse = try page(after: next.cursor, limit: 1)
        #expect(sparse.rows.map(\.id) == ["tail"])
        #expect(sparse.cursor?.rowId == 1_000_000)
        #expect(try page(after: sparse.cursor, limit: 1).rows.isEmpty)

        let gallery = try PhotoRepo(connection: db).getAssetPage(sessionId: "s", afterFirstRowid: nil, limit: 2)
        #expect(gallery.rows.map(\.id) == ["jpeg", "legacy-1", "raw"])
        #expect(gallery.cursor == first.cursor?.rowId)
        let filter = PhotoFilterQuery(connection: db)
        let empty = FilterGroup(logic: .and, conditions: [])
        let descending = try filter.assetPage(
            sessionId: "s", criteria: empty, afterFirstRowid: nil, limit: 1, descending: true)
        #expect(descending.rows.map(\.id) == ["tail"])
        let descendingNext = try filter.assetPage(
            sessionId: "s", criteria: empty, afterFirstRowid: descending.cursor, limit: 1, descending: true)
        #expect(descendingNext.rows.map(\.id) == ["legacy-2"])

        // 从非首张变体定位时，两处都要包含锚点，之后的游标才排除锚点。
        let anchored = try query.pageSorted(
            sessionId: "s", scope: .all, filter: .init(), similarity: nil,
            sort: .importOrder, cursor: nil, limit: 1, startAtPhotoId: "raw")
        let repo = PhotoRepo(connection: db)
        let reverse = try repo.galleryPage(PhotoPageQuery(
            sessionId: "s", limit: 1, sortOrder: "desc", startAtPhotoId: "raw"))
        #expect(anchored.rows.map(\.id) == ["jpeg", "raw"])
        #expect(reverse.rows.map(\.id) == ["raw", "jpeg"])
        #expect(reverse.cursor == anchored.cursor?.rowId)
        #expect(try page(after: anchored.cursor, limit: 1).rows.map(\.id) == ["legacy-1"])
        let end = try repo.galleryPage(PhotoPageQuery(
            sessionId: "s", limit: 1, afterFirstRowid: reverse.cursor, sortOrder: "desc"))
        #expect(end.rows.isEmpty && end.cursor == nil)
    }

    @Test("filtered 页取整组变体，游标严格大于首选行 rowid")
    func filteredPageKeepsWholeAssetAndCursor() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        try queryInsertAsset(db, id: "a1")
        try queryInsertAsset(db, id: "a2")
        try queryInsertAsset(db, id: "a3")
        try queryInsertPhoto(db, id: "a1-jpg", sessionId: "s", filepath: "/s/a1.jpg", assetId: "a1")
        try queryInsertPhoto(db, id: "a1-raw", sessionId: "s", filepath: "/s/a1.NEF", assetId: "a1")
        try queryInsertPhoto(db, id: "a2", sessionId: "s", filepath: "/s/a2.jpg", assetId: "a2")
        try queryInsertPhoto(db, id: "a3", sessionId: "s", filepath: "/s/a3.jpg", assetId: "a3")
        let query = CullingAssetPageQuery(connection: db)
        let emptyFilter = CullingPageFilter()

        let first = try query.filtered(sessionId: "s", filter: emptyFilter, afterRowId: nil, limit: 2)
        #expect(first.rows.map(\.id) == ["a1-jpg", "a1-raw", "a2"])
        #expect(first.cursor == 3)
        #expect(try query.countFiltered(sessionId: "s", filter: emptyFilter) == 3)

        let second = try query.filtered(
            sessionId: "s", filter: emptyFilter, afterRowId: first.cursor, limit: 2
        )
        #expect(second.rows.map(\.id) == ["a3"])
        // 不足一页即末页：不再返回游标，UI 不会多发一次空页。
        #expect(second.cursor == nil)

        let zero = try query.filtered(sessionId: "s", filter: emptyFilter, afterRowId: nil, limit: 0)
        #expect(zero.rows.isEmpty)
        #expect(zero.cursor == nil)
    }

    @Test("筛选按首选可见变体匹配和分页，全范围排序仍取整组最大值")
    func representativeSelectionPreservesVariantOrdering() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        try queryInsertAsset(db, id: "paired")
        for (id, filename, rating) in [
            ("jpeg", "render.jpg", 5), ("archived", "old.nef", 5),
            ("raw", "oldest-visible.NEF", 2), ("later", "later.nef", 4)
        ] {
            try queryInsertPhoto(db, id: id, sessionId: "s", filepath: "/s/\(filename)", assetId: "paired")
            try queryInsertCache(db, photoId: id, sessionId: "s", rating: rating)
        }
        try db.exec("UPDATE photos SET archived_at = '2026-12-01' WHERE id = 'archived'")
        try queryInsertPhoto(db, id: "single", sessionId: "s")
        try queryInsertCache(db, photoId: "single", sessionId: "s", rating: 2)

        let query = CullingAssetPageQuery(connection: db)
        let matching = CullingPageFilter(ratings: [2])
        let all = try query.pageSorted(
            sessionId: "s", scope: .all, filter: .init(), similarity: nil,
            sort: .ratingDesc, cursor: nil, limit: 1)
        #expect(all.cursor?.numberKey == 5)
        #expect(all.cursor?.rowId == 1)

        let first = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: matching, similarity: nil,
            sort: .ratingDesc, cursor: nil, limit: 1, startAtPhotoId: "jpeg")
        #expect(first.rows.map(\.id) == ["jpeg", "raw", "later"])
        let cursor = try #require(first.cursor)
        #expect(cursor.numberKey == 2)
        #expect(cursor.rowId == 3)
        let next = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: matching, similarity: nil,
            sort: .ratingDesc, cursor: cursor, limit: 1)
        #expect(next.rows.map(\.id) == ["single"])
        #expect(try query.countFiltered(sessionId: "s", filter: matching) == 2)
        #expect(try query.countFiltered(sessionId: "s", filter: .init(ratings: [4, 5])) == 0)
        let ids = try query.representativeIds(
            sessionId: "s", scope: .filtered, filter: matching, similarity: nil, limit: 4)
        #expect(ids.ids == ["raw", "single"])
    }

    @Test("空数组/false 选项不下推；缺失决策按 pending，rating/label 用 COALESCE 兜底")
    func filterNullAndEmptySemantics() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        for id in ["a", "b", "c", "d"] {
            try queryInsertPhoto(db, id: id, sessionId: "s", filepath: "/s/\(id).jpg")
        }
        try queryInsertDecision(db, sessionId: "s", photoId: "a", decision: "keep")
        try queryInsertDecision(db, sessionId: "s", photoId: "b", decision: "reject")
        try queryInsertDecision(db, sessionId: "s", photoId: "d", decision: "keep")
        try queryInsertCache(db, photoId: "a", sessionId: "s", rating: 5, label: "Red")
        try queryInsertCache(db, photoId: "b", sessionId: "s", rating: 0, label: "")
        try queryInsertCache(db, photoId: "d", sessionId: "s", label: "None")

        let query = CullingAssetPageQuery(connection: db)
        func ids(_ filter: CullingPageFilter) throws -> [String] {
            try query.filtered(sessionId: "s", filter: filter, afterRowId: nil, limit: 50).rows.map(\.id)
        }

        let ignored = CullingPageFilter(
            decisions: [], ratings: [], colorLabels: [],
            unreviewedOnly: false, metadataConflictOnly: false
        )
        #expect(try ids(ignored) == ["a", "b", "c", "d"])
        #expect(try query.countFiltered(sessionId: "s", filter: ignored) == 4)

        #expect(try ids(CullingPageFilter(decisions: ["pending"])) == ["c"])
        #expect(try ids(CullingPageFilter(unreviewedOnly: true)) == ["c"])
        #expect(try ids(CullingPageFilter(decisions: ["keep", "pending"], unreviewedOnly: true)) == ["c"])

        #expect(try ids(CullingPageFilter(ratings: [0.0])) == ["b", "c", "d"])
        #expect(try ids(CullingPageFilter(colorLabels: ["None"])) == ["b", "c", "d"])
    }

    @Test("metadataConflictOnly 只认同会话的 conflict 交付行，synced/他会话都不行")
    func metadataConflictScope() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        try queryInsertSession(db, id: "other")
        try queryInsertPhoto(db, id: "p-conflict", sessionId: "s", filepath: "/s/conflict.jpg")
        try queryInsertPhoto(db, id: "p-other", sessionId: "s", filepath: "/s/other.jpg")
        try queryInsertPhoto(db, id: "p-synced", sessionId: "s", filepath: "/s/synced.jpg")
        try queryInsertDelivery(db, photoPath: "/s/conflict.jpg", status: "conflict", sessionIds: ["s"])
        // 同一照片可能被不同交付项引用，页、总数和全选都只应出现一次。
        try queryInsertDelivery(db, photoPath: "/s/conflict.jpg", status: "conflict", sessionIds: ["s", "other"])
        try queryInsertDelivery(db, photoPath: "/s/other.jpg", status: "conflict", sessionIds: ["other"])
        try queryInsertDelivery(db, photoPath: "/s/synced.jpg", status: "synced", sessionIds: ["s"])

        let query = CullingAssetPageQuery(connection: db)
        let filter = CullingPageFilter(metadataConflictOnly: true)
        let page = try query.filtered(sessionId: "s", filter: filter, afterRowId: nil, limit: 10)
        #expect(page.rows.map(\.id) == ["p-conflict"])
        #expect(try query.countFiltered(sessionId: "s", filter: filter) == 1)
        let selection = try query.representativeIds(
            sessionId: "s", scope: .filtered, filter: filter, similarity: nil, limit: 1)
        #expect(selection.ids == ["p-conflict"] && !selection.truncated)
    }

    @Test("多张 RAW 并列时选本会话最早的可见 RAW，分页游标按代表行推进")
    func preferredRowTiesAndVisibility() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        try queryInsertSession(db, id: "other")
        try queryInsertAsset(db, id: "a")
        try queryInsertPhoto(db, id: "external", sessionId: "other", filepath: "/other/a.nef", assetId: "a")
        try queryInsertPhoto(db, id: "jpg", sessionId: "s", filepath: "/s/a.jpg", assetId: "a")
        try queryInsertPhoto(db, id: "archived", sessionId: "s", filepath: "/s/a.dng", assetId: "a")
        try db.exec("UPDATE photos SET archived_at = 'now' WHERE id = 'archived'")
        try queryInsertPhoto(db, id: "single", sessionId: "s", filepath: "/s/single.jpg")
        try queryInsertPhoto(db, id: "first", sessionId: "s", filepath: "/s/a.NEF", assetId: "a")
        try queryInsertPhoto(db, id: "second", sessionId: "s", filepath: "/s/a.CR3", assetId: "a")

        let query = CullingAssetPageQuery(connection: db)
        let selection = try query.representativeIds(
            sessionId: "s", scope: .filtered, filter: .init(), similarity: nil, limit: 2)
        #expect(selection.ids == ["single", "first"] && !selection.truncated)
        #expect(try query.countFiltered(sessionId: "s", filter: .init()) == 2)
        let first = try query.filtered(sessionId: "s", filter: .init(), afterRowId: nil, limit: 1)
        #expect(first.rows.map(\.id) == ["single"])
        let second = try query.filtered(sessionId: "s", filter: .init(), afterRowId: first.cursor, limit: 2)
        #expect(second.rows.map(\.id) == ["jpg", "first", "second"])
        #expect(second.cursor == nil)

        let triage = TriageRepo(connection: db)
        #expect(try triage.loadCandidates(sessionId: "s").candidates.map(\.photoId) == selection.ids)
        #expect(try triage.loadApplyTargets(sessionId: "s", representativePhotoIds: ["jpg", "second"]).isEmpty)
        try queryInsertCache(db, photoId: "jpg", sessionId: "s", rating: 4, label: "Red")
        try queryInsertDecision(db, sessionId: "s", photoId: "archived", decision: "keep")
        let targets = try triage.loadApplyTargets(
            sessionId: "s", representativePhotoIds: ["external", "first", "first"])
        #expect(targets.map(\.representativePhotoId) == ["first"])
        let variants = try #require(targets.first?.variants)
        #expect(variants.map(\.photoId) == ["jpg", "archived", "first", "second"])
        #expect(variants.first?.rating == 4 && variants.first?.colorLabel == "Red")
        #expect(variants.first { $0.photoId == "archived" }?.decisionSource == "manual")
    }

    @Test("存储入口限制越界页长，并在总数、全选和分页中一致忽略缺 ID 的历史照片")
    func limitsAndMissingIDs() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        try queryInsertPhoto(db, id: "missing", sessionId: "s")
        try db.exec("UPDATE photos SET id = NULL WHERE id = 'missing'")
        try queryInsertPhoto(db, id: "valid", sessionId: "s")
        let query = CullingAssetPageQuery(connection: db)
        #expect(try query.countFiltered(sessionId: "s", filter: .init()) == 1)
        for limit in [Int.min, 0, Int.max] {
            let expected = limit > 0 ? ["valid"] : []
            let selection = try query.representativeIds(
                sessionId: "s", scope: .filtered, filter: .init(), similarity: nil, limit: limit)
            #expect(selection.ids == expected)
            #expect(selection.truncated == (limit <= 0))
            let page = try query.filtered(sessionId: "s", filter: .init(), afterRowId: nil, limit: limit)
            #expect(page.rows.map(\.id) == expected)
            #expect(page.cursor == nil)
        }
    }

    @Test("similarity 组页限定成员与首选行，latest 选最新非预计算结果")
    func similarityPagesUseMembershipAndPreferredRow() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        try queryInsertAsset(db, id: "a1")
        try queryInsertPhoto(db, id: "a1-jpg", sessionId: "s", filepath: "/s/a1.jpg", assetId: "a1")
        try queryInsertPhoto(db, id: "a1-raw", sessionId: "s", filepath: "/s/a1.NEF", assetId: "a1")
        try queryInsertPhoto(db, id: "b", sessionId: "s", filepath: "/s/b.jpg")
        try queryInsertPhoto(db, id: "c", sessionId: "s", filepath: "/s/c.jpg")

        let older = try queryInsertSimilarityResult(db, sessionId: "s", members: [
            (photoId: "a1-raw", groupIndex: 0),
            (photoId: "a1-jpg", groupIndex: 1),
            (photoId: "b", groupIndex: 0),
        ])
        _ = try queryInsertSimilarityResult(db, sessionId: "s", members: [
            (photoId: "b", groupIndex: 0),
            (photoId: "c", groupIndex: 0),
        ])

        let query = CullingAssetPageQuery(connection: db)
        let group0 = CullingSimilarityScope.group(resultId: older, groupIndex: 0)

        let first = try query.similarity(sessionId: "s", similarity: group0, afterRowId: nil, limit: 1)
        #expect(first.rows.map(\.id) == ["a1-jpg", "a1-raw"], "组内变体整组返回")
        #expect(first.cursor == 2)

        let second = try query.similarity(
            sessionId: "s", similarity: group0, afterRowId: first.cursor, limit: 1
        )
        #expect(second.rows.map(\.id) == ["b"])
        #expect(second.cursor == 3)
        #expect(try query.countSimilarity(sessionId: "s", similarity: group0) == 2)

        let group1 = CullingSimilarityScope.group(resultId: older, groupIndex: 1)
        let group1Page = try query.similarity(
            sessionId: "s", similarity: group1, afterRowId: nil, limit: 10
        )
        // group1 只含 a1-jpg，而 a1 的首选变体是 a1-raw：非首选变体被排除 → 空组。
        #expect(group1Page.rows.isEmpty)
        #expect(try query.countSimilarity(sessionId: "s", similarity: group1) == 0)

        let latestPage = try query.similarity(
            sessionId: "s", similarity: .latest, afterRowId: nil, limit: 10
        )
        #expect(latestPage.rows.map(\.id) == ["b", "c"])
        #expect(try query.countSimilarity(sessionId: "s", similarity: .latest) == 2)
    }

    @Test("挑片组分页和计数拒绝陈旧结果，历史结果仍可查阅")
    func similarityScopesReadOnlyCompatibleCatalogRevisions() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        for id in ["a", "b", "c"] {
            try queryInsertPhoto(db, id: id, sessionId: "s", filepath: "/s/\(id).jpg")
        }
        _ = try queryInsertSimilarityResult(db, sessionId: "s", members: [
            (photoId: "a", groupIndex: 0), (photoId: "b", groupIndex: 0),
        ])
        let current = try queryInsertSimilarityResult(db, sessionId: "s", members: [
            (photoId: "b", groupIndex: 0), (photoId: "c", groupIndex: 0),
        ], statsJSON: #"{"totalGroups":1,"indexSeq":0}"#)
        _ = try queryInsertSimilarityResult(db, sessionId: "s", members: [
            (photoId: "a", groupIndex: 0), (photoId: "c", groupIndex: 0),
        ], statsJSON: #"{"totalGroups":1,"indexSeq":0,"precomputed":true}"#)
        let query = CullingAssetPageQuery(connection: db)
        let scope = CullingSimilarityScope.group(resultId: current, groupIndex: 0)
        func photoIds(_ scope: CullingSimilarityScope) throws -> [String] {
            try query.similarity(sessionId: "s", similarity: scope, afterRowId: nil, limit: 10)
                .rows.map(\.id)
        }

        #expect(try photoIds(.latest) == ["b", "c"])
        #expect(try photoIds(scope) == ["b", "c"])
        try db.exec("UPDATE sessions SET index_seq = index_seq + 1 WHERE id = 's'")
        #expect(try photoIds(scope).isEmpty)
        #expect(try query.countSimilarity(sessionId: "s", similarity: scope) == 0)
        #expect(try photoIds(.latest) == ["a", "b"])
        #expect(try query.countSimilarity(sessionId: "s", similarity: .latest) == 2)
        #expect(try SimilarityResultRepo(connection: db).getLatest(sessionId: "s")?.id == current)
    }

    @Test("大页展开不受旧版 800 参数分块边界限制：801 个资产一次取回")
    func assetMaterializationChunkBoundary() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        for i in 1...801 {
            try queryInsertAsset(db, id: "ca\(i)")
            try queryInsertPhoto(db, id: "cp\(i)", sessionId: "s",
                                 filepath: "/chunk/\(i).jpg", assetId: "ca\(i)")
        }
        let query = CullingAssetPageQuery(connection: db)
        let filter = CullingPageFilter()
        let page = try query.filtered(sessionId: "s", filter: filter, afterRowId: nil, limit: 801)
        #expect(page.rows.count == 801)
        #expect(page.rows.first?.id == "cp1")
        #expect(page.rows.last?.id == "cp801")
        #expect(page.cursor == 801)
        #expect(Set(page.rows.map(\.id)).count == 801)
        #expect(try query.countFiltered(sessionId: "s", filter: filter) == 801)

        // 图库按物理导入顺序展示变体。第一组的晚到照片排在第 801 组之后，
        // 降序时仍应出现在最前面，游标保持为末组第一张的 rowid。
        try queryInsertPhoto(db, id: "late", sessionId: "s", assetId: "ca1")
        let gallery = try PhotoRepo(connection: db).getAssetPage(sessionId: "s", limit: 801)
        let reverse = try PhotoFilterQuery(connection: db).assetPage(
            sessionId: "s", criteria: nil, afterFirstRowid: nil, limit: 801, descending: true)
        #expect(gallery.rows.suffix(2).map(\.id) == ["cp801", "late"])
        #expect(reverse.rows.prefix(2).map(\.id) == ["late", "cp801"])
        #expect(gallery.cursor == 801 && reverse.cursor == 1)
    }
}

/// 测试适配：把旧的 rowid 分页参数折成统一 cursor，断言仍用 Int64 便于读。
private extension CullingAssetPageQuery {
    func filtered(
        sessionId: String,
        filter: CullingPageFilter,
        afterRowId: Int64?,
        limit: Int
    ) throws -> (rows: [PhotoPageRow], cursor: Int64?) {
        let page = try pageSorted(
            sessionId: sessionId,
            scope: .filtered,
            filter: filter,
            similarity: nil,
            sort: .importOrder,
            cursor: afterRowId.map { CullingPageCursor(sort: .importOrder, rowId: $0) },
            limit: limit
        )
        return (page.rows, page.cursor?.rowId)
    }

    func similarity(
        sessionId: String,
        similarity scope: CullingSimilarityScope,
        afterRowId: Int64?,
        limit: Int
    ) throws -> (rows: [PhotoPageRow], cursor: Int64?) {
        let page = try pageSorted(
            sessionId: sessionId,
            scope: .similarityGroup,
            filter: CullingPageFilter(),
            similarity: scope,
            sort: .importOrder,
            cursor: afterRowId.map { CullingPageCursor(sort: .importOrder, rowId: $0) },
            limit: limit
        )
        return (page.rows, page.cursor?.rowId)
    }
}
