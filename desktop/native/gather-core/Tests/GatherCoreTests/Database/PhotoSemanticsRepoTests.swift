// desktop/native/gather-core/Tests/GatherCoreTests/Database/PhotoSemanticsRepoTests.swift
// P0-3 / P1：photo_semantics 的模型版本过滤与分批清理（真库 SQL）回归锚点。
//
// 覆盖：① 只取当前版本（indexedPhotoIds 2 参 + SemanticIndex.vectors 端到端）；
// ② clearStaleRows 清掉旧版本后 indexedPhotoIds 不再含它们，当前版本行保留（幂等）；
// ③ 2,100 行旧版本分 2 批清（批大小 2,000，每批一个隐式事务）；
// ④ 中途被打断：已提交的批不回滚，只有当前批回滚（"每批一事务"的边界证据）。
import Foundation
import Testing
import GatherTestSupport
@testable import GatherProtocol
@testable import GatherPersistence
@testable import GatherApplication

@Suite("photo_semantics 版本过滤与分批清理")
struct PhotoSemanticsRepoTests {
    private static let current = ImageSemanticsExtractor.modelVersion
    private static let legacy = "vision.fp0"

    private func makeRepo() throws -> (db: DBConnection, repo: PhotoSemanticsRepo) {
        let db = try makeTestDB()
        try insertSession(db, "s1")
        return (db, PhotoSemanticsRepo(connection: db))
    }

    /// 批量建照片行：一次事务，避免 2,100 行逐条 autocommit（约为其 1/N 耗时）。
    private func insertPhotos(_ db: DBConnection, ids: [String]) throws {
        try db.transaction {
            for id in ids { try insertPhoto(db, id: id, sessionId: "s1") }
        }
    }

    private func semanticsRow(_ photoId: String, modelVersion: String) -> PhotoSemanticsInsert {
        let vector: [Float] = [1, 0, 0]
        return PhotoSemanticsInsert(
            photoId: photoId, sessionId: "s1",
            labelsJson: SemanticIndex.encodeLabels([
                SemanticLabel(label: "beach", confidence: 0.9),
            ]),
            feature: SemanticFeatureCodec.encode(vector), featureDim: vector.count,
            modelVersion: modelVersion, computedAt: "2026-11-24T00:00:00.000Z")
    }

    @Test("只取当前版本：vectors() 不混旧版本，indexedPhotoIds(2 参) 同口径")
    func onlyCurrentModelVersion() throws {
        let (db, repo) = try makeRepo()
        defer { db.close() }
        try insertPhotos(db, ids: ["p1", "p2"])
        try repo.upsert([
            semanticsRow("p1", modelVersion: Self.current),
            semanticsRow("p2", modelVersion: Self.legacy),
        ])

        #expect(try repo.indexedPhotoIds(sessionId: "s1") == ["p1", "p2"])
        #expect(
            try repo.indexedPhotoIds(sessionId: "s1", modelVersion: Self.current) == ["p1"],
            "2 参重载只算 model_version 相符的行")
        let index = SemanticIndex(store: repo)
        let decoded = try index.vectors(sessionId: "s1")
        #expect(decoded.vectors.map(\.photoId) == ["p1"], "vectors() 不能混两种向量空间")
        #expect(decoded.skipped == 1, "旧版本行计入 skipped")
    }

    @Test("SQL applies the model version before the ordered limit")
    func limitsCurrentRowsAfterVersionFilter() throws {
        let (db, repo) = try makeRepo()
        defer { db.close() }
        try insertPhotos(db, ids: ["p0", "p1", "p2"])
        try repo.upsert([
            semanticsRow("p0", modelVersion: Self.legacy),
            semanticsRow("p1", modelVersion: Self.current),
            semanticsRow("p2", modelVersion: Self.current),
        ])
        #expect(try repo.loadRows(sessionId: "s1", limit: 2, modelVersion: Self.current)
            .map(\.photoId) == ["p1", "p2"])
    }

    @Test("标签搜索的轻量投影保留向量有效性、版本、可见性及顺序")
    func labelSearchWithoutFeaturePayload() throws {
        let (db, repo) = try makeRepo()
        defer { db.close() }
        let ids = ["a", "b", "other-dim", "bad-length", "missing-blob", "text", "archived", "offline", "old"]
        try insertPhotos(db, ids: ids)
        try repo.upsert(ids.map { semanticsRow($0, modelVersion: $0 == "old" ? Self.legacy : Self.current) })
        try db.exec("""
            UPDATE photo_semantics SET feature_dim = 0 WHERE photo_id = 'a';
            UPDATE photo_semantics SET feature = X'00003c003c0000' WHERE photo_id = 'b';
            UPDATE photo_semantics SET feature = X'00003c00', feature_dim = 2 WHERE photo_id = 'other-dim';
            UPDATE photo_semantics SET feature_dim = 5 WHERE photo_id = 'bad-length';
            UPDATE photo_semantics SET feature = NULL WHERE photo_id = 'missing-blob';
            UPDATE photo_semantics SET feature = 'abcdef' WHERE photo_id = 'text';
            UPDATE photos SET archived_at = '2026-12-11' WHERE id = 'archived';
            UPDATE photos SET status = 'missing' WHERE id = 'offline';
            """)

        let rows = try repo.loadLabelRows(sessionId: "s1", photoIds: Array(ids.reversed()))
        #expect(rows.map(\.photoId) == ["a", "b", "bad-length", "missing-blob", "old", "other-dim", "text"])
        #expect(rows.map(\.featureByteCount) == [6, 7, 6, 0, 6, 4, 0])

        let index = SemanticIndex(store: repo)
        let outcome = try index.search(sessionId: "s1", labels: ["Beach"], limit: 2)
        #expect(outcome.hits.map(\.photoId) == ["a", "b"])
        #expect(outcome.hits.map(\.matchedLabels) == [["beach"], ["beach"]])
        #expect(outcome.scanned == 2)
        #expect(outcome.skipped == 4)
        #expect(outcome.unavailableReason == nil)
    }

    @Test("语义检索的读快照跨并发写入保持一致")
    func searchesKeepOneReadSnapshot() throws {
        let directory = try makeTempDir(prefix: "gather-semantics-snapshot")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/gather.sqlite"
        let database = try Database.open(at: path, options: .init(readPoolSize: 1))
        defer { database.close() }
        let writer = try Database.open(at: path)
        defer { writer.close() }
        try insertSession(writer.connection, "s1")
        try insertPhotos(writer.connection, ids: ["a", "b"])
        let writes = PhotoSemanticsRepo(connection: writer.connection)
        try writes.upsert(["a", "b"].map { semanticsRow($0, modelVersion: Self.current) })
        let store: any PhotoSemanticsStore = PhotoSemanticsRepo(connection: database.connection)

        try store.withReadSnapshot { view in
            #expect(try view.indexedPhotoIds(sessionId: "s1", modelVersion: Self.current) == ["a", "b"])
            try writes.upsert([PhotoSemanticsInsert(
                photoId: "b", sessionId: "s1",
                labelsJson: SemanticIndex.encodeLabels([SemanticLabel(label: "city", confidence: 0.9)]),
                feature: SemanticFeatureCodec.encode([0, 1, 0]), featureDim: 3,
                modelVersion: Self.current, computedAt: "later")])
            let index = SemanticIndex(store: view)
            #expect(try index.search(sessionId: "s1", labels: ["beach"]).hits.map(\.photoId) == ["a", "b"])
            #expect(try index.similar(to: "a", sessionId: "s1").hits.map(\.photoId) == ["b"])
        }

        let current = SemanticIndex(store: store)
        #expect(try current.search(sessionId: "s1", labels: ["beach"]).hits.map(\.photoId) == ["a"])
        #expect(try current.search(sessionId: "s1", labels: ["city"]).hits.map(\.photoId) == ["b"])
        #expect(try current.similar(to: "a", sessionId: "s1").hits.isEmpty)
    }

    @Test("a reindex invalidates old semantics and rejects an in-flight stale insert")
    func reindexInvalidatesStaleInFlightSemanticArtifact() throws {
        let (db, repo) = try makeRepo()
        defer { db.close() }
        try insertPhotos(db, ids: ["p1"])
        let old = try #require(try PhotoRepo(connection: db).getBySessionProjection(sessionId: "s1").first)
        let row = semanticsRow("p1", modelVersion: Self.current)
        let computedBeforeChange = PhotoSemanticsInsert(
            photoId: row.photoId, sessionId: row.sessionId, labelsJson: row.labelsJson,
            feature: row.feature, featureDim: row.featureDim,
            modelVersion: row.modelVersion, computedAt: row.computedAt, source: .init(photo: old)
        )
        try repo.upsert([computedBeforeChange])
        #expect(try repo.count(sessionId: "s1") == 1)

        try db.transaction {
            try db.exec("UPDATE photos SET checksum_file_size = 100, checksum_file_mtime_ms = 1 WHERE id = 'p1'")
            try IndexerRepo(connection: db).deletePhotoInputs(photoIds: ["p1"])
        }
        try repo.upsert([computedBeforeChange])
        #expect(try repo.count(sessionId: "s1") == 0)
    }

    @Test("clearStaleRows 清掉旧版本：indexedPhotoIds 不再含它们，当前版本行保留")
    func clearStaleRowsDropsLegacyRows() throws {
        let (db, repo) = try makeRepo()
        defer { db.close() }
        try insertPhotos(db, ids: ["keep", "old1", "old2"])
        try repo.upsert([
            semanticsRow("keep", modelVersion: Self.current),
            semanticsRow("old1", modelVersion: Self.legacy),
            semanticsRow("old2", modelVersion: "vision.fp-1"),
        ])

        #expect(try repo.clearStaleRows(sessionId: "s1", keepingModelVersion: Self.current) == 2)
        #expect(try repo.indexedPhotoIds(sessionId: "s1") == ["keep"], "旧版本行已被清掉")
        #expect(try repo.count(sessionId: "s1") == 1)
        #expect(
            try repo.clearStaleRows(sessionId: "s1", keepingModelVersion: Self.current) == 0,
            "再跑一次必须幂等（0 行可删）")
    }

    @Test("2,100 行旧版本一次清完：批大小 2,000 → 恰好 2 批")
    func clearStaleRowsInTwoBatches() throws {
        let (db, repo) = try makeRepo()
        defer { db.close() }
        let legacyIds = (0..<2_100).map { "legacy\($0)" }
        try insertPhotos(db, ids: legacyIds + ["keep"])
        try repo.upsert(
            legacyIds.map { semanticsRow($0, modelVersion: Self.legacy) }
                + [semanticsRow("keep", modelVersion: Self.current)])

        #expect(try repo.clearStaleRows(sessionId: "s1", keepingModelVersion: Self.current) == 2_100)
        #expect(try repo.indexedPhotoIds(sessionId: "s1") == ["keep"])
        #expect(try repo.count(sessionId: "s1") == 1)
    }

    @Test("中途被打断：第一批 2,000 行已提交、第二批整批回滚")
    func clearStaleRowsCommitsPerBatch() throws {
        let (db, repo) = try makeRepo()
        defer { db.close() }
        let legacyIds = (0..<2_100).map { "legacy\($0)" }
        try insertPhotos(db, ids: legacyIds)
        try repo.upsert(legacyIds.map { semanticsRow($0, modelVersion: Self.legacy) })

        // 触发器：第 2,001 次删除（第二批的第一行）中止语句，模拟"清到一半被打断"。
        try db.exec("""
            CREATE TABLE delete_probe (n INTEGER NOT NULL);
            INSERT INTO delete_probe VALUES (0);
            CREATE TRIGGER trg_probe AFTER DELETE ON photo_semantics
            BEGIN
                UPDATE delete_probe SET n = n + 1;
                SELECT RAISE(ABORT, 'probe') WHERE (SELECT n FROM delete_probe) = 2001;
            END;
            """)
        #expect(throws: DBError.self) {
            _ = try repo.clearStaleRows(sessionId: "s1", keepingModelVersion: Self.current)
        }
        // 第二批那条 DELETE（连同触发器的计数）整体回滚 → 计数停在第 2,000。
        #expect(try rowCount(db, "SELECT n FROM delete_probe") == 2_000, "批大小 2,000")
        #expect(try repo.count(sessionId: "s1") == 100, "已提交的第一批不回滚")
    }
}
