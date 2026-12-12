// Culling SQL 读路径。GATHER_CULLING_PERF=1 运行 20k 发布门，=100k 运行 V5 大库验收。
// UI 首屏、按键和缩略图延迟仍需真机测量。
import Foundation
import Testing
import GatherProtocol
import GatherTestSupport
@testable import GatherPersistence

private let cullingPerf = ProcessInfo.processInfo.environment["GATHER_CULLING_PERF"]

@Suite("Culling 排序分页性能")
struct CullingPagingPerfTests {
    // skip-owner: p0-perf
    // 到期：2027-06-30
    // 原因：仅发布验收加载大库，默认套件跳过。
    // 手动条件：GATHER_CULLING_PERF=1 或 100k，swift test --filter CullingPagingPerfTests
    @Test(.enabled(if: cullingPerf == "1" || cullingPerf == "100k"))
    func sortedPages() throws {
        let large = cullingPerf == "100k"
        let assetCount = large ? 100_000 : 20_000
        let budgetMs = large ? 1_000.0 : 300.0
        let db = try makeQueryTestDB()
        try queryInsertSession(db, id: "s")
        // 在 SQLite 内批量生成与原夹具相同的日期、评分和置信度分布。
        // 定长 ID 排序插入，使照片 rowid 恰为从 0 起的资产序号加一。
        try db.transaction {
            _ = try db.exec("""
                WITH RECURSIVE seq(i) AS (VALUES(0) UNION ALL SELECT i + 1 FROM seq WHERE i + 1 < \(assetCount))
                INSERT INTO assets (id, created_at, updated_at)
                SELECT printf('a%05d', i), '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z' FROM seq;
                INSERT INTO photos (id, session_id, filepath, filename, asset_id, created_at, updated_at)
                SELECT id, 's', '/s/' || id || '.jpg', id || '.jpg', id, created_at, updated_at
                FROM assets ORDER BY id;
                INSERT INTO photo_metadata_cache
                  (photo_id, session_id, date_taken, rating, keywords, cached_at, updated_at)
                SELECT id, session_id, created_at, (rowid - 1) % 6, '[]', created_at, updated_at FROM photos;
                INSERT INTO triage_suggestions
                  (photo_id, session_id, verdict, score, confidence, reasons_json,
                   group_id, policy_version, input_fingerprint, computed_at)
                SELECT id, session_id, 'review', 0.5, ((rowid - 1) % 100) / 100.0,
                       '[]', NULL, 'triage-v1', 'fp', created_at FROM photos;
                """)
        }
        let query = CullingAssetPageQuery(connection: db)
        try #require(try query.countFiltered(sessionId: "s", filter: .init()) == assetCount)

        var summary = "constraint=\(assetCount / 1_000)k-sorted-pages"
        func measure(
            _ label: String, _ sort: CullingSort, filter: CullingPageFilter = .init(),
            expectedIndex: (Int) -> Int
        ) throws {
            var cursor: CullingPageCursor?
            var durations: [Double] = []
            let pageSize = 200
            for pageNumber in 0..<10 {
                let started = DispatchTime.now().uptimeNanoseconds
                let page = try query.pageSorted(
                    sessionId: "s", scope: .filtered, filter: filter,
                    similarity: nil, sort: sort, cursor: cursor, limit: pageSize)
                durations.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)

                // 计时外逐页比对完整 ID 序列，重复、缺行和跨页跳号都不能算有效样本。
                let start = pageNumber * pageSize
                let expected = (start..<(start + pageSize)).map { String(format: "a%05d", expectedIndex($0)) }
                try #require(page.rows.map(\.id) == expected, "\(label) 第 \(pageNumber + 1) 页顺序错误")
                let last = expectedIndex(start + pageSize - 1)
                var next = CullingPageCursor(sort: sort, rowId: Int64(last + 1))
                switch sort {
                case .captureAsc, .captureDesc: next.dateKey = "2026-01-01T00:00:00"
                case .ratingDesc: next.numberKey = Double(last % 6)
                case .triageConfidenceAsc: next.numberKey = Double(last % 100) / 100
                case .importOrder: break
                }
                try #require(page.cursor == next, "\(label) 第 \(pageNumber + 1) 页游标错误")
                cursor = page.cursor
            }
            // Nearest rank，10 次取第 10 个样本，避免漏掉最慢的一页。
            let rank = Int(ceil(Double(durations.count) * 0.95))
            let p95 = durations.sorted()[rank - 1]
            summary += " \(label)P95=\(String(format: "%.1f", p95))ms"
            #expect(p95 < budgetMs, "\(label) p95 超过 \(budgetMs)ms：\(p95)ms")
        }

        // 拍摄时间全部相同；前 2,000 张评分均为 5；每档置信度的张数固定。
        try measure("capture", .captureDesc) { $0 }
        try measure("rating", .ratingDesc) { 5 + 6 * $0 }
        let bucket = assetCount / 100
        try measure("triage", .triageConfidenceAsc) { ($0 % bucket) * 100 + $0 / bucket }
        if large {
            print("PERF \(summary)")
            return
        }
        // 复用照片数据。逐张扫描交付记录的相关子查询会在此放大为数亿次检查。
        try db.exec("""
            INSERT INTO deliveries (xmp_path, photo_path, status, created_at, updated_at)
            SELECT filepath || '.xmp', filepath, CASE WHEN rowid % 8 = 0 THEN 'conflict' ELSE 'synced' END,
                   created_at, updated_at FROM photos;
            INSERT INTO delivery_sessions (delivery_id, session_id) SELECT id, 's' FROM deliveries;
            """)
        let conflicts = CullingPageFilter(metadataConflictOnly: true)
        #expect(try query.countFiltered(sessionId: "s", filter: conflicts) == 2500)
        try measure("conflict", .importOrder, filter: conflicts) { ($0 + 1) * 8 - 1 }
        print("PERF \(summary)")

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
