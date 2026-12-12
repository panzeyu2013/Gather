// desktop/native/gather-core/Tests/GatherCoreTests/Queries/CullingPagingPerfTests.swift
// P0 / G0：20k 逻辑资产的排序分页性能门（默认跳过；GATHER_CULLING_PERF=1 运行）。
//
// 只测 SQL 读路径（后端）；UI 首屏/键动作仍需真机测量，不能用本测试替代。
import Foundation
import Testing
import GatherProtocol
import GatherTestSupport
@testable import GatherPersistence

private let cullingPerfEnabled = ProcessInfo.processInfo.environment["GATHER_CULLING_PERF"] == "1"

@Suite("Culling 20k 排序分页性能")
struct CullingPagingPerfTests {
    // skip-owner: p0-perf
    // 到期：2027-06-30
    // 原因：20k 排序分页是发布前性能门，默认套件跳过，避免日常测试插入 2 万行。
    // 手动条件：GATHER_CULLING_PERF=1 swift test --filter CullingPagingPerf
    @Test(.enabled(if: cullingPerfEnabled))
    func twentyThousandAssetsSortedPages() throws {
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")

        try db.exec("BEGIN")
        let asset = try db.prepare("""
            INSERT INTO assets (id, created_at, updated_at)
            VALUES (?, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')
            """)
        let photo = try db.prepare("""
            INSERT INTO photos (id, session_id, filepath, filename, asset_id, created_at, updated_at)
            VALUES (?, 's', ?, ?, ?, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')
            """)
        let cache = try db.prepare("""
            INSERT INTO photo_metadata_cache
              (photo_id, session_id, date_taken, rating, keywords, cached_at, updated_at)
            VALUES (?, 's', '2026-01-01T00:00:00.000Z', ?, '[]',
                    '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')
            """)
        let triage = try db.prepare("""
            INSERT INTO triage_suggestions
              (photo_id, session_id, verdict, score, confidence, reasons_json,
               group_id, policy_version, input_fingerprint, computed_at)
            VALUES (?, 's', 'review', 0.5, ?, '[]', NULL, 'triage-v1', 'fp',
                    '2026-01-01T00:00:00.000Z')
            """)
        for index in 0..<20_000 {
            let id = String(format: "a%05d", index)
            _ = try asset.run([.text(id)])
            _ = try photo.run([.text(id), .text("/s/\(id).jpg"), .text("\(id).jpg"), .text(id)])
            _ = try cache.run([.text(id), .int(Int64(index % 6))])
            _ = try triage.run([.text(id), .real(Double(index % 100) / 100.0)])
        }
        try db.exec("COMMIT")

        let query = CullingAssetPageQuery(connection: db)

        func measure(_ sort: CullingSort, filter: CullingPageFilter = .init()) throws -> [Double] {
            var cursor: CullingPageCursor?
            var durations: [Double] = []
            for _ in 0..<10 {
                let started = DispatchTime.now().uptimeNanoseconds
                let page = try query.pageSorted(
                    sessionId: "s", scope: .filtered, filter: filter,
                    similarity: nil,
                    sort: sort, cursor: cursor, limit: 200
                )
                durations.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
                #expect(page.rows.count == 200, "\(sort) 返回不足一页")
                let next = try #require(page.cursor)
                #expect(next != cursor, "\(sort) 游标未前进")
                cursor = next
            }
            return durations
        }

        func p95(_ values: [Double]) -> Double {
            guard !values.isEmpty else { return .infinity }
            let sorted = values.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        }

        let capture = try measure(.captureDesc)
        let rating = try measure(.ratingDesc)
        let triageSort = try measure(.triageConfidenceAsc)
        // 复用照片数据。逐张扫描交付记录的相关子查询会在此放大为数亿次检查。
        try db.exec("""
            INSERT INTO deliveries (xmp_path, photo_path, status, created_at, updated_at)
            SELECT filepath || '.xmp', filepath, CASE WHEN rowid % 8 = 0 THEN 'conflict' ELSE 'synced' END,
                   created_at, updated_at FROM photos;
            INSERT INTO delivery_sessions (delivery_id, session_id) SELECT id, 's' FROM deliveries;
            """)
        let conflicts = CullingPageFilter(metadataConflictOnly: true)
        #expect(try query.countFiltered(sessionId: "s", filter: conflicts) == 2500)
        let conflictPages = try measure(.importOrder, filter: conflicts)
        let summary = "constraint=20k-sorted-pages " +
            "captureP95=\(String(format: "%.1f", p95(capture)))ms " +
            "ratingP95=\(String(format: "%.1f", p95(rating)))ms " +
            "triageP95=\(String(format: "%.1f", p95(triageSort)))ms " +
            "conflictP95=\(String(format: "%.1f", p95(conflictPages)))ms"
        print("PERF \(summary)")

        for (label, values) in [
            ("capture", capture), ("rating", rating), ("triage", triageSort), ("conflict", conflictPages)
        ] {
            #expect(values.count == 10, "\(label) 未取满 10 页")
            #expect(p95(values) < 300, "\(label) p95 超过 300ms：\(p95(values))ms")
        }

        // 没有人工决策的库测不出逐条建议重扫决策的开销。复用已建的 20k 数据，
        // 每四张选一张，校验摘要和筛选只保留其余 15k 条建议。
        try db.exec("""
            INSERT INTO culling_decisions (session_id, photo_id, group_id, decision, updated_at)
            SELECT session_id, id, 'ungrouped', 'keep', updated_at FROM photos WHERE rowid % 4 = 0
            """)
        let start = DispatchTime.now().uptimeNanoseconds
        let stats = try TriageRepo(connection: db).summary(
            sessionId: "s", policyVersion: "triage-v1", fingerprint: "fp")
        let middle = DispatchTime.now().uptimeNanoseconds
        let count = try query.countFiltered(sessionId: "s", filter: CullingPageFilter(triageVerdicts: ["review"]))
        let end = DispatchTime.now().uptimeNanoseconds
        #expect(stats.counts.review == 15_000)
        #expect(count == stats.counts.review)
        print("PERF constraint=20k-5k-decided summaryMs=\(Double(middle - start) / 1e6) filterMs=\(Double(end - middle) / 1e6)")

        // 同一资产先导入大量 JPEG 再导入 RAW，逐行回查变体会退化为平方级。
        try db.exec("""
            UPDATE photos SET asset_id = 'a00000',
              filename = CASE WHEN rowid <= 2048 THEN filename ELSE id || '.NEF' END
            WHERE rowid <= 4096
            """)
        let groupStart = DispatchTime.now().uptimeNanoseconds
        let groups = try query.countFiltered(sessionId: "s", filter: .init())
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - groupStart) / 1e6
        #expect(groups == 20_000 - 4096 + 1)
        #expect(elapsed < 300, "大组计数超过 300ms：\(elapsed)ms")
        let first = try query.representativeIds(
            sessionId: "s", scope: .filtered, filter: .init(), similarity: nil, limit: 1)
        #expect(first.ids == ["a02048"] && first.truncated)
        try db.exec("""
            INSERT INTO asset_files(id, normalized_path, filename, created_at, updated_at)
            SELECT id, filepath, filename, created_at, updated_at FROM photos WHERE rowid <= 4096;
            UPDATE photos SET asset_file_id = id WHERE rowid <= 4096;
            INSERT INTO asset_analysis(asset_file_id, analysis_type, created_at, updated_at)
            VALUES ('a02048', 'technical_quality', 't', 't');
            """)
        let repo = TriageRepo(connection: db)
        let triageStart = DispatchTime.now().uptimeNanoseconds
        _ = try repo.fingerprint(sessionId: "s", policyVersion: "v", thresholdsDigest: "h")
        let targets = try repo.loadApplyTargets(sessionId: "s", representativePhotoIds: first.ids)
        let triageElapsed = Double(DispatchTime.now().uptimeNanoseconds - triageStart) / 1e6
        #expect(targets.first?.variants.count == 4096)
        #expect(triageElapsed < 300, "大组分诊超过 300ms：\(triageElapsed)ms")
        print("PERF constraint=20k-4096-variants countMs=\(elapsed) triageMs=\(triageElapsed)")
    }
}
