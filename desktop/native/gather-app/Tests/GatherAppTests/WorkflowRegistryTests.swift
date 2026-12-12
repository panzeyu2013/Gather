// desktop/native/gather-app/Tests/GatherAppTests/WorkflowRegistryTests.swift
// Cut 1 / B8.3a / #3：WorkflowRegistry（原 ExecutorRegistry）的注册/执行契约。
//
// 覆盖：
// 1. register 返回并实际注册全部 8 个 AnalysisJobType；JobService 能把每种
//    type 的 job 交给对应 executor（未注册会永远停在 queued）；
// 2. 成功路径：quality.score / checksum.backfill / thumbnail.build /
//    duplicate.scan 在空会话上成功；output.run 空会话成功并落 checkpoint；
// 3. 失败路径：similarity.analyze（SIM_NO_PHOTOS）、face.analyze（SESSION_NOT_FOUND）、
//    metadata.scan（SESSION_NOT_FOUND）、output.run（EXPORT_ALL_FAILED）。
//
// 夹具使用真实 GatherCore 服务 + 内存 SQLite，只把文件系统内容降到空会话/
// 缺失源文件；不引用已删除的命令面，验证注册入口与开工路径共用同一套闭包。
import Foundation
import Synchronization
import Testing
import GatherProtocol
import GatherPersistence
import GatherAnalysis
import GatherApplication
import GatherDelivery
@testable import GatherUI
@testable import GatherHost
import GatherTestSupport

// MARK: - 装配夹具

private struct WorkflowFixture {
    let root: URL
    let exportRoot: URL
    let db: DBConnection
    let sessionId: String
    let jobService: JobService
    let registeredTypes: [AnalysisJobType]
    let sessionAPI: LiveSessionAPI

    init(
        truncatedImport: Bool,
        persistentCatalog: Bool = false,
        ingestDimensions: @escaping (String) throws -> (width: Int, height: Int) = { _ in (100, 100) }
    ) throws {
        let root = testTempRoot()
            .appendingPathComponent("gather-executor-registry-\(UUID().uuidString)", isDirectory: true)
        let exportRoot = root.appendingPathComponent("export", isDirectory: true)
        try FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)

        let db: DBConnection
        if persistentCatalog {
            db = try DBConnection(path: root.appendingPathComponent("catalog.sqlite").path)
            try db.exec(SchemaCurrent.createSQL)
        } else {
            db = try makeTestDB()
        }
        let sessionRepo = SessionRepo(connection: db)
        let photoRepo = PhotoRepo(connection: db)
        let assetRepo = AssetRepo(connection: db)
        let faceRepo = FaceRepo(connection: db)
        let personRepo = PersonRepo(connection: db)
        let session = try sessionRepo.create(name: "B8.3a", source: "test", truncatedImport: truncatedImport)
        // 唯一实例：ExportService 持有 runId/cancelledRuns 账本，OutputService 必须共用它。
        let exportService = ExportService(
            photoRepo: photoRepo, sessionRepo: sessionRepo, connection: db)

        let sessionService = SessionService(
            sessionRepo: sessionRepo, photoRepo: photoRepo, faceRepo: faceRepo,
            connection: db, dimensionsProvider: ingestDimensions)
        let deps = WorkflowRegistry.Dependencies(
            similarityService: SimilarityService(
                photoRepo: photoRepo,
                sessionRepo: sessionRepo,
                similarityResultRepo: SimilarityResultRepo(connection: db),
                clusterStateRepo: SimilarityClusterStateRepo(connection: db),
                connection: db
            ),
            duplicateService: DuplicateService(connection: db),
            faceKwService: FaceKwService(
                photoRepo: photoRepo,
                sessionRepo: sessionRepo,
                faceRepo: faceRepo,
                personRepo: personRepo,
                connection: db
            ),
            qualityService: QualityService(photoRepo: photoRepo, connection: db),
            modelReviewService: ModelReviewService(
                photoRepo: photoRepo,
                modelReviewRepo: ModelReviewRepo(connection: db),
                faceBoxes: { _, _ in [] },
                previewProvider: { _, _ in throw RuntimeNoopError.unsupported }),
            modelReviewEnabled: { false },
            triageAutoGenerateEnabled: { false },
            indexerService: IndexerService(
                connection: db,
                sessionRepo: sessionRepo,
                photoRepo: photoRepo,
                assetRepo: assetRepo,
                faceRepo: faceRepo
            ),
            metadataService: MetadataService(
                metadataCacheRepo: MetadataCacheRepo(connection: db),
                xmp: NoopXMPProvider(),
                connection: db,
                mutations: NoopMetadataMutationPort(xmpPathSuffix: ".xmp")
            ),
            photoRepo: photoRepo,
            assetRepo: assetRepo,
            imagePreloadService: ImagePreloadService(),
            exportService: exportService,
            // 必须与 deps.exportService 同一实例：否则取消/runId 账本被拆成两份，
            // 测试永远暴露不了「取消没传到编排层」这类错配。
            outputService: OutputService(exportService: exportService,
                                         presentationSource: OutputPresentationRepo(connection: db)),
            sessionService: sessionService,
            ingestCatalogPath: db.storagePath
        )

        let jobService = JobService(repo: AnalysisJobRepo(connection: db))
        self.root = root
        self.exportRoot = exportRoot
        self.db = db
        self.sessionId = session.id
        self.jobService = jobService
        self.sessionAPI = LiveSessionAPI(
            sessionService: sessionService,
            workspaceStatusService: WorkspaceStatusService(connection: db, sessionRepo: sessionRepo, photoRepo: photoRepo),
            jobService: jobService
        )
        self.registeredTypes = WorkflowRegistry.register(jobService: jobService, deps: deps)
        jobService.start()
    }

    func cleanup() {
        db.close()
        try? FileManager.default.removeItem(at: root)
    }
}

private func withRegistryFixture(
    truncatedImport: Bool = false,
    persistentCatalog: Bool = false,
    ingestDimensions: @escaping (String) throws -> (width: Int, height: Int) = { _ in (100, 100) },
    _ body: (WorkflowFixture) async throws -> Void
) async throws {
    let fixture = try WorkflowFixture(
        truncatedImport: truncatedImport, persistentCatalog: persistentCatalog, ingestDimensions: ingestDimensions)
    do {
        try await body(fixture)
        await fixture.jobService.stop()
        fixture.cleanup()
    } catch {
        await fixture.jobService.stop()
        fixture.cleanup()
        throw error
    }
}

private func createJob(
    _ jobService: JobService,
    type: AnalysisJobType,
    sessionId: String,
    checkpoint: [String: JSONValue]? = nil
) throws -> AnalysisJobData {
    try jobService.create(JobCreateParams(
        type: type,
        scopeType: "session",
        scopeId: sessionId,
        dedupeKey: "b8.3a:\(type.rawValue):\(sessionId)",
        checkpoint: checkpoint
    ))
}

private func waitForTerminal(
    _ jobService: JobService,
    jobId: String,
    timeout: TimeInterval = 15
) async throws -> AnalysisJobData? {
    let terminal = try await waitUntilCondition(timeout: timeout) {
        guard let job = try jobService.list(includeCheckpoint: true).first(where: { $0.id == jobId }) else {
            return false
        }
        return job.status == .succeeded || job.status == .failed || job.status == .cancelled
    }
    guard terminal else { return nil }
    return try jobService.list(includeCheckpoint: true).first(where: { $0.id == jobId })
}

private func seedMissingSourcePhoto(_ fixture: WorkflowFixture, photoId: String) throws {
    let path = fixture.root.appendingPathComponent("\(photoId).jpg").path
    let now = "2026-01-01T00:00:00.000Z"
    _ = try fixture.db.prepare("""
        INSERT INTO asset_files (id, normalized_path, filename, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?)
      """).run([
        .text("af-\(photoId)"), .text(path), .text("\(photoId).jpg"), .text(now), .text(now),
    ])
    _ = try fixture.db.prepare("""
        INSERT INTO photos (
          id, session_id, filepath, filename, asset_file_id, width, height,
          created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, 100, 80, ?, ?)
      """).run([
        .text(photoId), .text(fixture.sessionId), .text(path), .text("\(photoId).jpg"),
        .text("af-\(photoId)"), .text(now), .text(now),
      ])
}

// MARK: - 用例

@Suite("B8.3a WorkflowRegistry")
struct WorkflowRegistryTests {
    @Test("move ingest retries the same job and retains originals until registration")
    func moveIngestResumesOriginalJobAfterPartialRegistration() async throws {
        let canRegisterSecond = Mutex(false)
        try await withRegistryFixture(persistentCatalog: true, ingestDimensions: { path in
            if path.hasSuffix("second-02.jpg"), !canRegisterSecond.withLock({ $0 }) {
                throw RuntimeNoopError.unsupported
            }
            return (100, 100)
        }) { fixture in
            let fileManager = FileManager.default
            let card = fixture.root.appendingPathComponent("card", isDirectory: true)
            let workspace = fixture.root.appendingPathComponent("workspace", isDirectory: true)
            let mirror = fixture.root.appendingPathComponent("mirror", isDirectory: true)
            for directory in [card, workspace, mirror] {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            _ = try fixture.db.prepare("UPDATE sessions SET source_path = ? WHERE id = ?")
                .run([.text(workspace.path), .text(fixture.sessionId)])
            let first = card.appendingPathComponent("first.jpg")
            let second = card.appendingPathComponent("second.jpg")
            let firstBytes = Data("first image".utf8)
            let secondBytes = Data("second image".utf8)
            try firstBytes.write(to: first)
            try secondBytes.write(to: second)
            let contents = ["first-01.jpg": firstBytes, "second-02.jpg": secondBytes]
            let payload = try SessionIngestInput(
                sessionId: fixture.sessionId, sourcePaths: [card.path], destinationRoot: workspace.path,
                renameTemplate: "{orig}-{seq:2}.{ext}", secondDestinationRoot: mirror.path,
                verifyChecksum: false, moveInsteadOfCopy: true)
            let params = try JobCreateParams.ingestRun(payload)
            #expect(payload.verifyChecksum)
            #expect(try SessionIngestRunner.decode(params.checkpoint ?? [:]) == payload)
            #expect(try JobCreateParams.ingestRun(payload).dedupeKey == params.dedupeKey)

            await #expect(throws: (any Error).self) {
                try await fixture.sessionAPI.ingest(Confirmed(payload))
            }
            let firstJobs = try fixture.jobService.list()
            let originalJob = try #require(firstJobs.first { $0.dedupeKey == params.dedupeKey })
            #expect(originalJob.status == .failed)
            #expect(!fileManager.fileExists(atPath: first.path))
            #expect(try Data(contentsOf: second) == secondBytes)
            let journal = fixture.root.appendingPathComponent(
                "catalog.sqlite.move-journals/\(originalJob.id).json")
            #expect(fileManager.fileExists(atPath: journal.path))
            #expect(originalJob.checkpoint["moveJournal"]?.stringValue.flatMap(UUID.init(uuidString:)) != nil)

            // Without the journal this retry would start at second-01.jpg and
            // publish a duplicate for the second photo left on the card.
            let savedJournal = fixture.root.appendingPathComponent("saved-move.json")
            try fileManager.moveItem(at: journal, to: savedJournal)
            canRegisterSecond.withLock { $0 = true }
            await #expect(throws: (any Error).self) {
                try await fixture.sessionAPI.ingest(Confirmed(payload))
            }
            let missingJournalJob = try #require(fixture.jobService.list().first { $0.id == originalJob.id })
            #expect(missingJournalJob.errorMessage.contains("Restore the original move journal"))
            #expect(try Data(contentsOf: second) == secondBytes)
            #expect(try Set(fileManager.contentsOfDirectory(atPath: workspace.path)) == Set(contents.keys))
            #expect(try Set(fileManager.contentsOfDirectory(atPath: mirror.path)) == Set(contents.keys))
            try fileManager.moveItem(at: savedJournal, to: journal)

            let late = card.appendingPathComponent("00-late.jpg")
            try Data("new file for another operation".utf8).write(to: late)
            let outcome = try await fixture.sessionAPI.ingest(Confirmed(payload))
            #expect(outcome.registered == 2)
            #expect(outcome.failed.isEmpty)
            #expect(!fileManager.fileExists(atPath: second.path))
            #expect(fileManager.fileExists(atPath: late.path))
            let jobs = try fixture.jobService.list().filter { $0.dedupeKey == params.dedupeKey }
            #expect(jobs.map(\.id) == [originalJob.id])
            #expect(jobs.first?.status == .succeeded)
            for (name, bytes) in contents {
                #expect(try Data(contentsOf: workspace.appendingPathComponent(name)) == bytes)
                #expect(try Data(contentsOf: mirror.appendingPathComponent(name)) == bytes)
            }
            #expect(try Set(fileManager.contentsOfDirectory(atPath: workspace.path)) == Set(contents.keys))
            let rows = try PhotoRepo(connection: fixture.db).getBySessionProjection(sessionId: fixture.sessionId)
            #expect(Set(rows.map(\.filename)) == Set(contents.keys))
        }
    }

    @Test("register：8 个 type 全部注册，JobService 逐 type 执行")
    func registersAllEightExecutors() async throws {
        try await withRegistryFixture { fixture in
            #expect(fixture.registeredTypes.count == 8)
            #expect(Set(fixture.registeredTypes) == Set(AnalysisJobType.allCases))

            // 未知会话：已注册的 executor 会被调度并落到终态；未注册则永远 queued。
            // 期望终态同时记录每类 executor 的缺省行为（成功/失败都算「执行过」）。
            let expected: [AnalysisJobType: AnalysisJobStatus] = [
                .similarityAnalyze: .failed, // SIM_NO_PHOTOS（无照片）
                .duplicateScan: .succeeded, // 空会话扫描
                .faceAnalyze: .failed, // SESSION_NOT_FOUND
                .qualityScore: .succeeded, // 空照片集合
                .metadataScan: .failed, // SESSION_NOT_FOUND
                .checksumBackfill: .succeeded, // 0 条待回填
                .thumbnailBuild: .succeeded, // 空 paths
                .outputRun: .failed, // checkpoint 缺 options → 解码失败
            ]

            for type in AnalysisJobType.allCases {
                let job = try createJob(
                    fixture.jobService, type: type, sessionId: "missing-\(type.rawValue)")
                let terminal = try await waitForTerminal(fixture.jobService, jobId: job.id)
                #expect(terminal != nil, "\(type.rawValue) 未被 JobService 执行（可能未注册）")
                #expect(
                    terminal?.status == expected[type],
                    "\(type.rawValue) 终态异常：\(String(describing: terminal?.status))"
                )
            }
        }
    }

    @Test("output.run：空会话成功并落交付摘要")
    func outputRunSucceedsOnEmptySession() async throws {
        try await withRegistryFixture { fixture in
            let options = ExportOptions(
                scope: .session,
                format: .original,
                naming: ExportNaming(pattern: "{original}"),
                includeXmp: false,
                destination: fixture.exportRoot.path
            )
            let job = try createJob(
                fixture.jobService,
                type: .outputRun,
                sessionId: fixture.sessionId,
                checkpoint: ["options": try JSONValue(from: options)]
            )
            let terminal = try await waitForTerminal(fixture.jobService, jobId: job.id)

            #expect(terminal?.status == .succeeded)
            #expect(terminal?.checkpoint["exported"]?.numberValue == 0)
            #expect(terminal?.checkpoint["failed"]?.numberValue == 0)
            #expect(terminal?.checkpoint["totalFiles"]?.numberValue == 0)
        }
    }

    @Test("output.run：源文件全缺失 → job failed（EXPORT_ALL_FAILED）")
    func outputRunFailsWhenEveryFileFails() async throws {
        try await withRegistryFixture { fixture in
            try seedMissingSourcePhoto(fixture, photoId: "missing-1")

            let options = ExportOptions(
                scope: .session,
                format: .original,
                naming: ExportNaming(pattern: "{original}"),
                includeXmp: false,
                destination: fixture.exportRoot.path
            )
            let job = try createJob(
                fixture.jobService,
                type: .outputRun,
                sessionId: fixture.sessionId,
                checkpoint: ["options": try JSONValue(from: options)]
            )
            let terminal = try await waitForTerminal(fixture.jobService, jobId: job.id)

            #expect(terminal?.status == .failed)
            #expect(terminal?.errorCode == "EXPORT_ALL_FAILED")
            #expect(terminal?.checkpoint["exported"]?.numberValue == 0)
            #expect((terminal?.checkpoint["failed"]?.numberValue ?? 0) >= 1)
        }
    }

    @Test("metadata.scan：目录范围只刷新覆盖照片，截断库仍刷新全部", arguments: [false, true])
    func metadataRefreshRespectsRequestedDirectory(truncatedImport: Bool) async throws {
        try await withRegistryFixture(truncatedImport: truncatedImport) { fixture in
            try seedMissingSourcePhoto(fixture, photoId: "outside")
            let directory = fixture.root.appendingPathComponent("selection", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let input = directory.appendingPathComponent("pixel.png")
            let png = try #require(Data(base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="))
            try png.write(to: input)
            let job = try fixture.jobService.create(.metadataScan(
                sessionId: fixture.sessionId, scope: .paths([directory.path])))
            let terminal = try await waitForTerminal(fixture.jobService, jobId: job.id)

            #expect(terminal?.status == .succeeded)
            #expect(terminal?.progressTotal == (truncatedImport ? 2 : 1))
            let photos = try PhotoRepo(connection: fixture.db).getBySessionProjection(sessionId: fixture.sessionId)
            #expect(photos.contains { ScanPath.canonical($0.filepath) == ScanPath.canonical(input.path) })
            #expect(photos.first { $0.id == "outside" }?.status != "missing")
        }
    }

    @Test("metadata.scan：显式空集合刷新零张照片")
    func emptyPathSelectionDoesNotRefreshSession() async throws {
        try await withRegistryFixture(truncatedImport: true) { fixture in
            try seedMissingSourcePhoto(fixture, photoId: "outside")
            let job = try fixture.jobService.create(.metadataScan(
                sessionId: fixture.sessionId, scope: .paths([])))
            let terminal = try await waitForTerminal(fixture.jobService, jobId: job.id)

            #expect(terminal?.status == .succeeded)
            #expect(terminal?.progressTotal == 0)
        }
    }

    @Test("metadata.scan：空目录成功（checkpoint 落 result）")
    func metadataScanSucceedsOnEmptyDirectory() async throws {
        try await withRegistryFixture { fixture in
            let job = try createJob(
                fixture.jobService,
                type: .metadataScan,
                sessionId: fixture.sessionId,
                checkpoint: ["requestedPaths": .array([.string(fixture.exportRoot.path)])]
            )
            let terminal = try await waitForTerminal(fixture.jobService, jobId: job.id)

            #expect(terminal?.status == .succeeded)
            #expect(terminal?.checkpoint["result"] != nil)
        }
    }
}
