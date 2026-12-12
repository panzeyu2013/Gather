// desktop/native/gather-core/Tests/GatherCoreTests/Queries/CullingSortPaginationTests.swift
// P0 / G0：排序资产组 keyset 分页（真实 SQLite + SchemaCurrent）。
//
// 覆盖：capture/rating/triage 三种排序、NULL 归一、并列 first_rowid、
// 多页无重漏、triage verdict 过滤、非法游标/筛选校验、nextCursor 往返。
import Foundation
import Testing
import GatherProtocol
@testable import GatherPersistence

private func makeSortTestDB() throws -> DBConnection {
    let db = try makeQueryTestDB()
    try queryInsertSession(db, id: "s")
    return db
}

private func seedAsset(
    _ db: DBConnection,
    sessionId: String = "s",
    assetId: String,
    date: String?,
    rating: Int?
) throws {
    try queryInsertAsset(db, id: assetId)
    try queryInsertPhoto(
        db, id: assetId, sessionId: sessionId,
        filepath: "/s/\(assetId).jpg", assetId: assetId
    )
    try queryInsertCache(db, photoId: assetId, sessionId: sessionId, rating: rating, dateTaken: date)
}

private func insertTriage(
    _ db: DBConnection,
    sessionId: String = "s",
    photoId: String,
    verdict: String,
    confidence: Double,
    score: Double = 0.5,
    fingerprint: String = "fp",
    policyVersion: String = "triage-v1"
) throws {
    _ = try db.prepare("""
        INSERT INTO triage_suggestions
          (photo_id, session_id, verdict, score, confidence, reasons_json,
           group_id, policy_version, input_fingerprint, computed_at)
        VALUES (?, ?, ?, ?, ?, '[]', NULL, ?, ?, '2026-01-01T00:00:00.000Z')
        """).run([
            .text(photoId), .text(sessionId), .text(verdict),
            .real(score), .real(confidence),
            .text(policyVersion), .text(fingerprint),
        ])
}

private func day(_ index: Int) -> String {
    String(format: "2026-01-%02dT00:00:00.000Z", index)
}

@Suite("G0 排序资产组 keyset 分页")
struct CullingSortPaginationTests {
    @Test("An anchored page is the suffix of the same ordering for every sort")
    func seekUsesTheSameSortAndTieBreakAsPagination() throws {
        let db = try makeSortTestDB()
        defer { db.close() }
        try queryInsertSession(db, id: "other")
        for index in 1...16 {
            let id = "a\(index)"
            try seedAsset(db, assetId: id, date: day(index % 4 + 1), rating: index % 3)
            try insertTriage(db, photoId: id, verdict: "review", confidence: Double(index % 4) / 10)
        }
        try seedAsset(db, sessionId: "other", assetId: "foreign", date: nil, rating: nil)
        let query = CullingAssetPageQuery(connection: db)
        for sort in CullingSort.allCases {
            let sorted = try query.pageSorted(
                sessionId: "s", scope: .all, filter: .init(), similarity: nil, sort: sort, cursor: nil, limit: 20)
            let ids = sorted.rows.map(\.id)
            try #require(ids.count == 16)
            let anchor = ids[7]
            let page = try query.pageSorted(
                sessionId: "s", scope: .all, filter: .init(), similarity: nil, sort: sort, cursor: nil,
                limit: 4, startAtPhotoId: anchor)
            let cursor = try #require(page.cursor)
            let following = try query.pageSorted(
                sessionId: "s", scope: .all, filter: .init(), similarity: nil, sort: sort,
                cursor: cursor, limit: 4)
            #expect(page.rows.map(\.id) == Array(ids[7..<11]))
            #expect(following.rows.map(\.id) == Array(ids[11..<15]))
        }
        let filtered = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: .init(ratings: [2]), similarity: nil,
            sort: .ratingDesc, cursor: nil, limit: 5, startAtPhotoId: "a1")
        #expect(filtered.rows.isEmpty)
        _ = try db.prepare("UPDATE photos SET archived_at = 'now' WHERE id = 'a2'").run()
        for unavailable in ["a2", "foreign", "missing"] {
            let page = try query.pageSorted(
                sessionId: "s", scope: .all, filter: .init(), similarity: nil,
                sort: .importOrder, cursor: nil, limit: 5, startAtPhotoId: unavailable)
            #expect(page.rows.isEmpty)
            #expect(page.cursor == nil)
        }
    }

    @Test("capture_desc：多页无重漏，nextCursor 可续页")
    func captureDescPagination() throws {
        let db = try makeSortTestDB()
        for index in 1...25 {
            try seedAsset(db, assetId: String(format: "a%02d", index), date: day(index), rating: index % 6)
        }
        let query = CullingAssetPageQuery(connection: db)

        var cursor: CullingPageCursor?
        var collected: [String] = []
        var pages = 0
        repeat {
            let page = try query.pageSorted(
                sessionId: "s", scope: .filtered, filter: CullingPageFilter(),
                similarity: nil,
                sort: .captureDesc, cursor: cursor, limit: 3
            )
            pages += 1
            guard !page.rows.isEmpty else { break }
            collected.append(contentsOf: page.rows.map(\.id))
            cursor = page.cursor
            if cursor == nil { break }
        } while pages < 20

        #expect(pages <= 20)
        #expect(collected.count == 25)
        #expect(Set(collected).count == 25)
        #expect(collected == (1...25).reversed().map { String(format: "a%02d", $0) })
    }

    @Test("capture：无拍摄时间按空串，ASC 最前、DESC 最后")
    func nullDatesNormalizeToEmptyString() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "undated", date: nil, rating: nil)
        try seedAsset(db, assetId: "early", date: day(1), rating: 1)
        try seedAsset(db, assetId: "late", date: day(2), rating: 2)
        let query = CullingAssetPageQuery(connection: db)

        let asc = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: CullingPageFilter(),
            similarity: nil,
            sort: .captureAsc, cursor: nil, limit: 10
        )
        #expect(asc.rows.map(\.id) == ["undated", "early", "late"])

        let desc = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: CullingPageFilter(),
            similarity: nil,
            sort: .captureDesc, cursor: nil, limit: 10
        )
        #expect(desc.rows.map(\.id) == ["late", "early", "undated"])
    }

    @Test("rating_desc：并列按 first_rowid；无评分按 0")
    func ratingDescTiesUseRowid() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "five-a", date: day(1), rating: 5)
        try seedAsset(db, assetId: "five-b", date: day(2), rating: 5)
        try seedAsset(db, assetId: "three", date: day(3), rating: 3)
        try seedAsset(db, assetId: "none", date: day(4), rating: nil)
        let query = CullingAssetPageQuery(connection: db)

        let page = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: CullingPageFilter(),
            similarity: nil,
            sort: .ratingDesc, cursor: nil, limit: 10
        )
        #expect(page.rows.map(\.id) == ["five-a", "five-b", "three", "none"])
        // 不足一页即末页：不再返回 cursor。
        #expect(page.cursor == nil)
    }

    @Test("triage verdict 过滤 + triageConfidenceAsc：只返回 review，按置信度升序")
    func triageFilterAndConfidenceSort() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "lowest", date: day(1), rating: nil)
        try seedAsset(db, assetId: "middle", date: day(2), rating: nil)
        try seedAsset(db, assetId: "highest", date: day(3), rating: nil)
        try seedAsset(db, assetId: "keep", date: day(4), rating: nil)
        try seedAsset(db, assetId: "no-suggestion", date: day(5), rating: nil)

        try insertTriage(db, photoId: "middle", verdict: "review", confidence: 0.3)
        try insertTriage(db, photoId: "lowest", verdict: "review", confidence: 0.1)
        try insertTriage(db, photoId: "highest", verdict: "review", confidence: 0.6)
        try insertTriage(db, photoId: "keep", verdict: "keep", confidence: 0.9)

        let query = CullingAssetPageQuery(connection: db)
        let filter = CullingPageFilter(triageVerdicts: ["review"])
        let page = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: filter,
            similarity: nil,
            sort: .triageConfidenceAsc, cursor: nil, limit: 2
        )
        #expect(page.rows.map(\.id) == ["lowest", "middle"])
        #expect(page.cursor?.numberKey == 0.3)
        #expect(try query.countFiltered(sessionId: "s", filter: filter) == 3)

        let rest = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: filter,
            similarity: nil,
            sort: .triageConfidenceAsc, cursor: page.cursor, limit: 2
        )
        #expect(rest.rows.map(\.id) == ["highest"])
        #expect(rest.cursor == nil)
    }

    @Test("triage 过滤排除人工决策资产（建议行仍在也不命中）")
    func triageFilterExcludesManualDecision() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "auto", date: day(1), rating: nil)
        try seedAsset(db, assetId: "manual", date: day(2), rating: nil)
        try insertTriage(db, photoId: "auto", verdict: "review", confidence: 0.5)
        try insertTriage(db, photoId: "manual", verdict: "review", confidence: 0.5)
        try queryInsertDecision(db, sessionId: "s", photoId: "manual", decision: "keep")

        let query = CullingAssetPageQuery(connection: db)
        let filter = CullingPageFilter(triageVerdicts: ["review"])
        let page = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: filter, similarity: nil,
            sort: .triageConfidenceAsc, cursor: nil, limit: 10)
        #expect(page.rows.map(\.id) == ["auto"])
        #expect(try query.countFiltered(sessionId: "s", filter: filter) == 1)
    }

    @Test("人工决策按资产和会话排除，筛选、全选、摘要和清理口径一致")
    func decisionsOnVariants() throws {
        let db = try makeSortTestDB()
        for (id, verdict) in [("pair", "keep"), ("pending", "reject"), ("ai", "review"), ("other", "keep")] {
            try seedAsset(db, assetId: id, date: nil, rating: 3)
            try insertTriage(db, photoId: id, verdict: verdict, confidence: 0.5,
                             fingerprint: id == "pair" ? "outdated" : "fp")
        }
        try queryInsertPhoto(db, id: "sibling", sessionId: "s", assetId: "pair")
        try queryInsertDecision(db, sessionId: "s", photoId: "sibling", decision: "reject", source: "imported")
        try queryInsertDecision(db, sessionId: "s", photoId: "pending", decision: "pending")
        try queryInsertDecision(db, sessionId: "s", photoId: "ai", decision: "keep", source: "ai")
        try queryInsertSession(db, id: "s2")
        try queryInsertPhoto(db, id: "elsewhere", sessionId: "s2", assetId: "other")
        try queryInsertDecision(db, sessionId: "s2", photoId: "elsewhere", decision: "reject")
        // 两列的外键独立校验，历史数据可能引用另一会话的照片。
        try queryInsertPhoto(db, id: "mismatch", sessionId: "s2", assetId: "other")
        try queryInsertDecision(db, sessionId: "s", photoId: "mismatch", decision: "reject")

        let repo = TriageRepo(connection: db)
        let summary = try repo.summary(sessionId: "s", policyVersion: "triage-v1", fingerprint: "fp")
        #expect(summary.counts == TriageCounts(keep: 1, reject: 1, review: 1, total: 3, coverage: 0))
        #expect(!summary.stale)
        #expect(try repo.summary(sessionId: "s", policyVersion: "old", fingerprint: "fp").stale)
        let query = CullingAssetPageQuery(connection: db)
        let filter = CullingPageFilter(ratings: [3], triageVerdicts: ["keep", "reject", "review"])
        let ids = try query.representativeIds(sessionId: "s", scope: .filtered, filter: filter,
                                              similarity: nil, limit: 3)
        #expect(ids.ids == ["pending", "ai", "other"])
        #expect(!ids.truncated)
        #expect(try query.countFiltered(sessionId: "s", filter: filter) == 3)
        try repo.deleteSuggestionsForManualAssets(sessionId: "s")
        #expect(try repo.loadSuggestions(sessionId: "s").map(\.photoId) == ids.ids.sorted())
        try insertTriage(db, photoId: "elsewhere", verdict: "keep", confidence: 0.5)
        #expect(try repo.summary(sessionId: "s", policyVersion: "triage-v1", fingerprint: "fp").counts == summary.counts)
    }

    @Test("分诊指纹和覆盖率只看代表行，覆盖率按最新分析取值并容忍损坏 JSON")
    func triageRepresentativeQuality() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "jpg", date: nil, rating: 5)
        try queryInsertPhoto(db, id: "raw", sessionId: "s", filepath: "/s/a.NEF", assetId: "jpg")
        try queryInsertPhoto(db, id: "other", sessionId: "s")
        try db.exec("""
            INSERT INTO asset_files(id, normalized_path, filename, created_at, updated_at)
            SELECT id, filepath, filename, created_at, updated_at FROM photos;
            UPDATE photos SET asset_file_id = id;
            """)
        let triage = TriageRepo(connection: db)
        func fingerprint() throws -> String {
            try triage.fingerprint(sessionId: "s", policyVersion: "v", thresholdsDigest: "h")
        }
        func coverage() throws -> Double {
            try triage.summary(sessionId: "s", policyVersion: "v", fingerprint: "fp").counts.coverage
        }
        let baseline = try fingerprint()
        let insert = try db.prepare("""
            INSERT INTO asset_analysis(asset_file_id, analysis_type, result_json, input_fingerprint, created_at, updated_at)
            VALUES (?, 'technical_quality', ?, ?, 't', 't')
            """)
        let success = DBValue.text(#"{"status":"succeeded"}"#)
        _ = try insert.run([.text("jpg"), success, .text("v1")])
        #expect(try fingerprint() == baseline)
        #expect(try coverage() == 0)
        _ = try insert.run([.text("raw"), success, .text("v1")])
        #expect(try fingerprint() != baseline)
        #expect(try coverage() == 0.5)
        _ = try insert.run([.text("raw"), .text("invalid"), .text("v2")])
        #expect(try coverage() == 0)
    }

    @Test("按组翻页：全量取最高分，筛选取首选 RAW 的评分，组内仍按导入序")
    func variantSortAndCursor() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "pair", date: nil, rating: 5)
        try seedAsset(db, assetId: "single", date: nil, rating: 3)
        try queryInsertPhoto(db, id: "raw", sessionId: "s", filepath: "/s/pair.NEF", assetId: "pair")
        try queryInsertCache(db, photoId: "raw", sessionId: "s", rating: 1)
        let query = CullingAssetPageQuery(connection: db)
        for scope in [CullingScope.all, .filtered] {
            let first = try query.pageSorted(
                sessionId: "s", scope: scope, filter: CullingPageFilter(), similarity: nil,
                sort: .ratingDesc, cursor: nil, limit: 1)
            let cursor = try #require(first.cursor)
            #expect(first.rows.map(\.id) == (scope == .all ? ["pair", "raw"] : ["single"]))
            #expect(cursor.rowId == (scope == .all ? 1 : 2))
            #expect(cursor.numberKey == (scope == .all ? 5 : 3))
            let second = try query.pageSorted(
                sessionId: "s", scope: scope, filter: CullingPageFilter(), similarity: nil,
                sort: .ratingDesc, cursor: cursor, limit: 2)
            #expect(second.rows.map(\.id) == (scope == .all ? ["single"] : ["pair", "raw"]))
            #expect(second.cursor == nil)
        }
    }

    @Test("triageRows 页模式只取本页照片，不读整会话")
    func triageRowsPageScoped() throws {
        let db = try makeSortTestDB()
        for id in ["a1", "a2", "a3"] {
            try seedAsset(db, assetId: id, date: day(1), rating: nil)
            try insertTriage(db, photoId: id, verdict: "review", confidence: 0.5)
        }
        let rows = try CullingReadQuery(connection: db).triageRows(
            sessionId: "s", photoIds: ["a1", "a3"])
        #expect(Set(rows.map(\.gid)) == ["a1", "a3"])
        #expect(try CullingReadQuery(connection: db).triageRows(
            sessionId: "s", photoIds: []).isEmpty)
    }

    @Test("all scope 携带有谓词 filter 必须拒绝，不能静默忽略")
    func allScopeRejectsFilters() throws {
        #expect(throws: GatherError.self) {
            _ = try CullingPageQuery(
                sessionId: "s", scope: .all,
                filters: CullingFilters(ratings: [5]))
        }
    }

    @Test("all scope 也支持排序（不依赖 filtered 谓词）")
    func allScopeSorts() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "one", date: day(1), rating: 1)
        try seedAsset(db, assetId: "two", date: day(2), rating: 2)
        let query = CullingAssetPageQuery(connection: db)
        let page = try query.pageSorted(
            sessionId: "s", scope: .all, filter: CullingPageFilter(),
            similarity: nil,
            sort: .captureDesc, cursor: nil, limit: 10
        )
        #expect(page.rows.map(\.id) == ["two", "one"])
    }

    @Test("游标校验：sort 必须一致；键类型必须与 sort 匹配")
    func cursorValidation() throws {
        func expectCode(_ code: GatherErrorCode, _ body: () throws -> Void) {
            do {
                try body()
                Issue.record("expected \(code.rawValue)")
            } catch let error as GatherError {
                #expect(error.code == code)
            } catch {
                Issue.record("unexpected error: \(error)")
            }
        }

        // sort 不一致
        expectCode(.CULLING_CURSOR_INVALID) {
            _ = try CullingPageQuery(
                sessionId: "s", scope: .filtered, sort: .captureDesc,
                cursor: CullingPageCursor(sort: .ratingDesc, numberKey: 1, rowId: 1)
            )
        }
        // import 游标带排序键
        expectCode(.CULLING_CURSOR_INVALID) {
            _ = try CullingPageQuery(
                sessionId: "s", scope: .filtered,
                cursor: CullingPageCursor(sort: .importOrder, numberKey: 1, rowId: 1)
            )
        }
        // capture 游标缺 dateKey
        expectCode(.CULLING_CURSOR_INVALID) {
            _ = try CullingPageQuery(
                sessionId: "s", scope: .filtered, sort: .captureDesc,
                cursor: CullingPageCursor(sort: .captureDesc, rowId: 1)
            )
        }
        // number 游标缺 numberKey
        expectCode(.CULLING_CURSOR_INVALID) {
            _ = try CullingPageQuery(
                sessionId: "s", scope: .filtered, sort: .ratingDesc,
                cursor: CullingPageCursor(sort: .ratingDesc, rowId: 1)
            )
        }
        expectCode(.CULLING_FILTER_INVALID) {
            _ = try CullingPageQuery(
                sessionId: "s", scope: .all,
                filters: CullingFilters(triageVerdicts: [.review])
            )
        }

        // 相似度 scope 也支持排序（不再有 import-only 限制）。
        let similaritySorted = try CullingPageQuery(
            sessionId: "s", scope: .similarityGroup, sort: .captureDesc)
        #expect(similaritySorted.sort == .captureDesc)
        let importCursor = try CullingPageQuery(
            sessionId: "s", scope: .all,
            cursor: CullingPageCursor(sort: .importOrder, rowId: 3)
        )
        #expect(importCursor.cursor?.rowId == 3)
    }

    @Test("nextCursor 编解码与续页不重不漏")
    func nextCursorRoundTrip() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "a", date: day(1), rating: nil)
        try seedAsset(db, assetId: "b", date: day(2), rating: nil)
        try seedAsset(db, assetId: "c", date: day(3), rating: nil)
        let query = CullingAssetPageQuery(connection: db)

        let first = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: CullingPageFilter(),
            similarity: nil,
            sort: .captureAsc, cursor: nil, limit: 2
        )
        let cursor = try #require(first.cursor)
        let encoded = try JSONEncoder().encode(cursor)
        let decoded = try JSONDecoder().decode(CullingPageCursor.self, from: encoded)
        #expect(decoded == cursor)

        let second = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: CullingPageFilter(),
            similarity: nil,
            sort: .captureAsc, cursor: decoded, limit: 2
        )
        #expect(second.rows.map(\.id) == ["c"])
    }

    @Test("all scope + triageConfidenceAsc：无建议排最后（2.0 哨兵）")
    func allScopeTriageNullsLast() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "lowest", date: day(1), rating: nil)
        try seedAsset(db, assetId: "middle", date: day(2), rating: nil)
        try seedAsset(db, assetId: "no-suggestion", date: day(3), rating: nil)
        try insertTriage(db, photoId: "lowest", verdict: "review", confidence: 0.1)
        try insertTriage(db, photoId: "middle", verdict: "review", confidence: 0.5)

        let query = CullingAssetPageQuery(connection: db)
        let page = try query.pageSorted(
            sessionId: "s", scope: .all, filter: CullingPageFilter(),
            similarity: nil,
            sort: .triageConfidenceAsc, cursor: nil, limit: 10
        )
        #expect(page.rows.map(\.id) == ["lowest", "middle", "no-suggestion"])
        #expect(page.cursor == nil)
    }

    @Test("triageRows：只按代表行返回，变体映射到同一 gid")
    func triageRowsMapRepresentative() throws {
        let db = try makeSortTestDB()
        try queryInsertAsset(db, id: "asset")
        try queryInsertPhoto(
            db, id: "raw", sessionId: "s",
            filepath: "/s/raw.NEF", assetId: "asset"
        )
        try queryInsertPhoto(
            db, id: "jpg", sessionId: "s",
            filepath: "/s/jpg.JPG", assetId: "asset"
        )
        try insertTriage(db, photoId: "raw", verdict: "review", confidence: 0.4, score: 0.6)

        let rows = try CullingReadQuery(connection: db).triageRows(sessionId: "s")
        #expect(rows.count == 1)
        #expect(rows.first?.gid == "asset")
        #expect(rows.first?.photoId == "raw")
        #expect(rows.first?.confidence == 0.4)
        #expect(rows.first?.reasonsJSON == "[]")
    }

    @Test("capture_desc/asc：EXIF 冒号日期与 ISO 混排时按真实时间序")
    func captureSortNormalizesExifDates() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "exif-old", date: "2024:05:01 10:20:30", rating: nil)
        try seedAsset(db, assetId: "iso-new", date: "2024-05-02T10:20:30.000Z", rating: nil)
        try seedAsset(db, assetId: "iso-old", date: "2024-05-01T10:20:30.000Z", rating: nil)
        try seedAsset(db, assetId: "exif-new", date: "2024:05:02 10:20:30", rating: nil)
        try seedAsset(db, assetId: "none", date: nil, rating: nil)
        let query = CullingAssetPageQuery(connection: db)

        let desc = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: CullingPageFilter(),
            similarity: nil,
            sort: .captureDesc, cursor: nil, limit: 10)
        #expect(desc.rows.map(\.id) == ["iso-new", "exif-new", "exif-old", "iso-old", "none"])

        let asc = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: CullingPageFilter(),
            similarity: nil,
            sort: .captureAsc, cursor: nil, limit: 10)
        #expect(asc.rows.map(\.id) == ["none", "exif-old", "iso-old", "iso-new", "exif-new"])
    }

    @Test("rating_desc：跨页游标覆盖 0-5 星，不重不漏")
    func ratingSortPaginatesAllRatings() throws {
        let db = try makeSortTestDB()
        var seeded: [String] = []
        for index in 0..<24 {
            let id = String(format: "r%02d", index)
            seeded.append(id)
            try seedAsset(db, assetId: id, date: day(index + 1), rating: index % 6)
        }
        let query = CullingAssetPageQuery(connection: db)
        var cursor: CullingPageCursor?
        var ids: [String] = []
        repeat {
            let page = try query.pageSorted(
                sessionId: "s", scope: .filtered, filter: CullingPageFilter(),
                similarity: nil,
                sort: .ratingDesc, cursor: cursor, limit: 5)
            ids.append(contentsOf: page.rows.map(\.id))
            cursor = page.cursor
            if page.rows.isEmpty { break }
        } while cursor != nil

        #expect(ids.count == seeded.count, "跨页累计必须覆盖全部资产：\(ids.count)")
        #expect(Set(ids).count == seeded.count, "跨页不得重复：\(ids.description)")
        let ratingOf = Dictionary(uniqueKeysWithValues: seeded.enumerated().map {
            ($0.element, Int64($0.offset % 6))
        })
        let ratings = ids.compactMap { ratingOf[$0] }
        #expect(ratings == ratings.sorted(by: >), "必须按评分降序：\(ratings.description)")
    }

    @Test("triage 门控：指纹/策略不匹配的行不参与过滤与排序")
    func triageGateFiltersStaleRows() throws {
        let db = try makeSortTestDB()
        try seedAsset(db, assetId: "current", date: day(1), rating: nil)
        try seedAsset(db, assetId: "stale", date: day(2), rating: nil)
        try insertTriage(db, photoId: "current", verdict: "review",
                         confidence: 0.2, fingerprint: "fp")
        try insertTriage(db, photoId: "stale", verdict: "review",
                         confidence: 0.9, fingerprint: "fp-old")

        let query = CullingAssetPageQuery(connection: db)
        let gated = CullingPageFilter(
            triageVerdicts: ["review"],
            triageFingerprint: "fp",
            triagePolicyVersion: "triage-v1")
        let page = try query.pageSorted(
            sessionId: "s", scope: .filtered, filter: gated,
            similarity: nil,
            sort: .triageConfidenceAsc, cursor: nil, limit: 10)
        #expect(page.rows.map(\.id) == ["current"])
        #expect(try query.countFiltered(sessionId: "s", filter: gated) == 1)

        // 未接门控的旧调用方保持历史行为（两条都在）。
        let legacy = CullingPageFilter(triageVerdicts: ["review"])
        #expect(try query.countFiltered(sessionId: "s", filter: legacy) == 2)
    }
}
