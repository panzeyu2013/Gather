// desktop/native/gather-app/Tests/GatherAppTests/AppRuntimeTests.swift
// Cut 1 / B8.3b-1：AppRuntime 生命周期契约。
//
// 覆盖：
// 1. start()：注册全部 8 个 AnalysisJobType 并真正启动 JobService 调度器
//    （入队 thumbnail.build 能跑到 succeeded，未注册/未启动会永远 queued）；
// 2. shutdown()：关闭 SQLite，重复调用幂等；
// 3. Capture One 回执通过共享交付快照写入持久化库；
// 4. start → shutdown → start：抛 AppRuntimeError.alreadyShutDown（失败可见）；
// 5. 组合根：AppServices 与 runtime 共用同一 db/jobService；
//    reload ack 由 runtime 直接写库，停机由 runtime.shutdown 完成
//    （S5c-2b-3b-2b-1 起 runtime 不再持有/排空 MetadataSyncCoordinator）。
//
// 夹具只构造真实 GatherCore 服务 + 内存 SQLite，不引用字符串命令面（B8.3b-2b 起
// 生产路径已无字符串命令面），保证 start() 的注册/启动可独立观测。
import Foundation
import Testing
import GatherProtocol
import GatherPersistence
import GatherAnalysis
import GatherApplication
import GatherDelivery
@testable import GatherUI
@testable import GatherHost
import GatherTestSupport

// MARK: - 夹具依赖（空实现只用于不触碰文件系统的用例）

// MARK: - 装配夹具

private struct AppRuntimeFixture {
    let db: DBConnection
    let jobService: JobService
    let sessionRepo: SessionRepo
    let runtime: AppRuntime

    init() throws {
        let db = try makeTestDB()
        let sessionRepo = SessionRepo(connection: db)
        let photoRepo = PhotoRepo(connection: db)
        let assetRepo = AssetRepo(connection: db)
        let faceRepo = FaceRepo(connection: db)
        let personRepo = PersonRepo(connection: db)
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
            // 运行时不跑模型段（provider 注入假值，避免测试触达 Vision）。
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
            exportService: ExportService(photoRepo: photoRepo, sessionRepo: sessionRepo, connection: db),
            outputService: OutputService(
                exportService: ExportService(photoRepo: photoRepo, sessionRepo: sessionRepo, connection: db),
                presentationSource: OutputPresentationRepo(connection: db)),
            sessionService: SessionService(
                sessionRepo: sessionRepo, photoRepo: photoRepo, faceRepo: faceRepo,
                connection: db, dimensionsProvider: { _ in (width: 100, height: 100) })
        )
        let jobService = JobService(repo: AnalysisJobRepo(connection: db))
        self.db = db
        self.jobService = jobService
        self.sessionRepo = sessionRepo
        self.runtime = AppRuntime(
            db: db,
            jobService: jobService,
            delivery: DeliveryCoordinator(
                connection: db, xmp: NoopXMPProvider(), fileLock: XMPFileLock()),
            executorDeps: deps
        )
    }
}

/// 夹具统一收尾：无论断言/抛错都走一次 shutdown（幂等，重复调用无副作用）。
private func withAppRuntimeFixture(
    _ body: (AppRuntimeFixture) async throws -> Void
) async throws {
    let fixture = try AppRuntimeFixture()
    do {
        try await body(fixture)
        await fixture.runtime.shutdown()
    } catch {
        await fixture.runtime.shutdown()
        throw error
    }
}

private func intentCount(_ db: DBConnection) throws -> Int {
    Int(try db.prepare("SELECT COUNT(*) FROM delivery_intents").get()?[0].intValue ?? -1)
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

/// 运行时测试里模型段不触达 Vision 的诊断错误。
enum RuntimeNoopError: Error, Equatable {
    case unsupported
}

// MARK: - 用例

@Suite("B8.3b-1 AppRuntime")
struct AppRuntimeTests {
    @Test("start：注册 8 个 executor 并启动 JobService")
    func startRegistersAllExecutorsAndStartsScheduler() async throws {
        try await withAppRuntimeFixture { fixture in
            let types = try fixture.runtime.start()
            #expect(types.count == 8)
            #expect(Set(types) == Set(AnalysisJobType.allCases))

            // 未注册 executor 或未启动调度器时，job 会永远停在 queued。
            let job = try fixture.jobService.create(JobCreateParams(
                type: .thumbnailBuild,
                scopeType: "session",
                scopeId: "runtime-start",
                dedupeKey: "b8.3b-1:thumbnail:\(UUID().uuidString)",
                checkpoint: ["paths": .array([]), "size": .number(256)]
            ))
            let terminal = try await waitForTerminal(fixture.jobService, jobId: job.id)
            #expect(terminal?.status == .succeeded)
        }
    }

    @Test("shutdown：关闭 SQLite，并发/重复调用幂等")
    func shutdownClosesDatabaseAndIsIdempotent() async throws {
        try await withAppRuntimeFixture { fixture in
            _ = try fixture.runtime.start()

            // 并发调用共享同一个停机 Task：只 stop/shutdown/close 一次。
            // 先取出 Sendable 的 runtime，避免把非 Sendable 的测试夹具送进 async let。
            let runtime = fixture.runtime
            async let first: Void = runtime.shutdown()
            async let second: Void = runtime.shutdown()
            _ = await (first, second)
            #expect(fixture.db.isClosed)

            // 完成后的重复调用必须直接返回，不重复 stop/close、不崩。
            await fixture.runtime.shutdown()
            #expect(fixture.db.isClosed)
        }
    }

    @Test("维护与关键词回填仅启动一次，退出取消两者并等待最后一次数据库访问")
    func shutdownDrainsMaintenance() async throws {
        try await withAppRuntimeFixture { fixture in
            let runtime = fixture.runtime
            let gate = AsyncGate()
            let cancelled = LockedBox(0)
            let work: @Sendable () async -> Void = {
                await withTaskCancellationHandler {
                    await gate.wait()
                } onCancel: {
                    cancelled.lock.withLock { cancelled[dynamicMember: \.self] += 1 }
                }
                #expect(Task.isCancelled)
                #expect(!runtime.db.isClosed)
            }
            #expect(!runtime.startMaintenance(retention: work, keywordBackfill: work))
            try runtime.start()
            #expect(runtime.startMaintenance(retention: work, keywordBackfill: work))
            #expect(!runtime.startMaintenance(retention: work, keywordBackfill: work))
            let running = await waitUntilCondition { gate.waitingCount == 2 }
            #expect(running)
            let shutdown = Task { await runtime.shutdown() }
            let stopping = await waitUntilCondition {
                cancelled.lock.withLock { cancelled[dynamicMember: \.self] == 2 }
            }
            #expect(stopping)
            #expect(!runtime.db.isClosed)
            gate.release()
            await shutdown.value
            #expect(runtime.db.isClosed)
            #expect(!runtime.startMaintenance(retention: work, keywordBackfill: work))
        }
    }

    @Test("start：jobService.start 之后回放 delivery_intents（applied 终态被清扫）")
    func startReplaysDeliveryIntents() async throws {
        try await withAppRuntimeFixture { fixture in
            // applied 是 replayAll() 的确定性清扫对象：不需要真实文件阶段即可验证
            // 「start 触发了回放」。
            _ = try fixture.db.prepare("""
                INSERT INTO delivery_intents (kind, xmp_path, phase, payload_json, created_at, updated_at)
                VALUES ('cleanup', '/shoot/p1.xmp', 'applied', '{}',
                        '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')
            """).run()
            #expect(try intentCount(fixture.db) == 1)

            _ = try fixture.runtime.start()
            await fixture.runtime.waitForDeliveryReplay()

            #expect(try intentCount(fixture.db) == 0, "启动回放必须清扫 applied intent")
            #expect(fixture.runtime.deliveryReplayFailure == nil)
        }
    }

    @Test("交付快照：只确认重载时的交付修订")
    func acknowledgesOnlyCurrentDeliverySnapshot() async throws {
        try await withAppRuntimeFixture { fixture in
            let session = try fixture.sessionRepo.create(name: "runtime-ack", source: "test")
            #expect(session.reloadAckedAt == nil)

            let db = fixture.runtime.db
            let repo = SessionReloadAckRepo(connection: db)
            let empty = try repo.prepare(sessionId: session.id)
            _ = try db.prepare("""
                INSERT INTO deliveries (id, xmp_path, photo_path, status, created_at, updated_at, base_values_json)
                VALUES (1, '/shoot/a.xmp', '/shoot/a.cr2', 'written', 'now', 'now', '{"rating":4,"label":"Blue"}')
                """).run()
            _ = try db.prepare("INSERT INTO delivery_sessions (delivery_id, session_id) VALUES (1, ?)")
                .run([.text(session.id)])
            #expect(try !repo.acknowledge(empty))
            let original = try repo.prepare(sessionId: session.id)
            #expect(original.photos == [CaptureOneReloadTarget(photoPath: "/shoot/a.cr2", rating: 4, colorTag: 5)])
            _ = try db.prepare("UPDATE deliveries SET revision = 1 WHERE id = 1").run()
            #expect(try !repo.acknowledge(original))
            #expect(try repo.reloadAck(sessionId: session.id) == nil)
            #expect(try repo.acknowledge(repo.prepare(sessionId: session.id)))

            let updated = try #require(try fixture.sessionRepo.get(id: session.id))
            let ack = try #require(updated.reloadAckedAt)
            #expect(!ack.isEmpty)
            #expect(ack.hasSuffix("Z"))
        }
    }

    @Test("新链接的共享交付需要独立回执，升级仅清理旧回执一次")
    func sharedDeliveryInvalidatesLegacyReceipt() async throws {
        try await withAppRuntimeFixture { fixture in
            let session = try fixture.sessionRepo.create(name: "linked", source: "test")
            let db = fixture.runtime.db
            _ = try db.prepare("""
                INSERT INTO deliveries (xmp_path, photo_path, status, created_at, updated_at, base_values_json)
                VALUES ('/shoot/shared.xmp', '/shoot/shared.cr2', 'synced', 'now', 'now', '{"rating":0}')
                """).run()
            #expect(try fixture.sessionRepo.setReloadAckedAt(sessionId: session.id, iso: "legacy"))
            let receipts = SessionReloadAckRepo(connection: db)
            let beforeLink = try receipts.prepare(sessionId: session.id)
            _ = try DeliveryRepo(connection: db).linkSession(xmpPath: "/shoot/shared.xmp", sessionId: session.id)
            #expect(try receipts.reloadAck(sessionId: session.id) == nil)
            #expect(try !receipts.acknowledge(beforeLink))
            let linked = try receipts.prepare(sessionId: session.id)
            #expect(linked.photos == [CaptureOneReloadTarget(photoPath: "/shoot/shared.cr2", rating: 0)])
            #expect(try fixture.sessionRepo.setReloadAckedAt(sessionId: session.id, iso: "legacy"))
            try receipts.upgradeLegacyReceipts()
            #expect(try receipts.reloadAck(sessionId: session.id) == nil)
            #expect(try receipts.acknowledge(linked))
            try receipts.upgradeLegacyReceipts()
            #expect(try receipts.reloadAck(sessionId: session.id) != nil)
        }
    }

    @Test("关键词与标题来自写后快照，无法读回的交付内容不能生成回执")
    func reloadSnapshotCoversKeywordOnlyAndUnsupportedWrites() async throws {
        try await withAppRuntimeFixture { fixture in
            let session = try fixture.sessionRepo.create(name: "metadata-ack", source: "test")
            let db = fixture.runtime.db
            try insertPhoto(db, id: "p", sessionId: session.id, filepath: "/shoot/a.cr2")
            let deliveries = DeliveryRepo(connection: db)
            _ = try deliveries.createOrGet(xmpPath: "/shoot/a.xmp", photoPath: "/shoot/a.cr2")
            _ = try deliveries.linkSession(xmpPath: "/shoot/a.xmp", sessionId: session.id)
            _ = try deliveries.upsertItem(
                xmpPath: "/shoot/a.xmp", photoId: "p", module: .metadata,
                attributes: ["descriptive": .object(["title": .string("gather")])],
                keywords: ["beach"], status: .written)
            _ = try db.prepare("""
                UPDATE deliveries SET status = 'written', base_values_json =
                    '{"keywords":["beach"],"descriptive":{"title":"gather"}}' WHERE xmp_path = '/shoot/a.xmp'
                """).run([])

            let receipts = SessionReloadAckRepo(connection: db)
            let expected = try #require(receipts.prepare(sessionId: session.id).photos.first)
            #expect(expected.keywords == ["beach"])
            #expect(expected.textFields == [.title: "gather"])
            #expect(expected.canVerify)

            _ = try db.prepare("""
                UPDATE delivery_items SET attributes_json = '{"descriptive":{"modelReleaseID":["ID"]}}'
                """).run([])
            let unsupported = try receipts.prepare(sessionId: session.id)
            #expect(unsupported.photos.first?.hasUnverifiedFields == true)
            #expect(try !receipts.acknowledge(unsupported))
        }
    }

    @Test("start-shutdown-start：失败可见（alreadyShutDown）")
    func startAfterShutdownFails() async throws {
        try await withAppRuntimeFixture { fixture in
            _ = try fixture.runtime.start()
            await fixture.runtime.shutdown()

            do {
                _ = try fixture.runtime.start()
                Issue.record("shutdown 后再次 start 应抛 AppRuntimeError.alreadyShutDown")
            } catch let error as AppRuntimeError {
                #expect(error == .alreadyShutDown)
            } catch {
                Issue.record("意外错误类型：\(error)")
            }
        }
    }

    @Test("组合根：AppServices 与 runtime 共用实例，runtime 写库/停机")
    func appServicesAndRuntimeShareComposition() async throws {
        let db = try makeTestDB()
        let composition = AppComposition.make(db: db)
        let runtime = composition.runtime
        do {
            #expect(runtime.db === db)
            #expect(runtime.jobService === composition.jobService)

            let services = AppServices.live(composition: composition)
            #expect(services.runtime === runtime)

            _ = try runtime.start()
            await runtime.shutdown()
            #expect(db.isClosed)
        } catch {
            await runtime.shutdown()
            throw error
        }
    }

}
