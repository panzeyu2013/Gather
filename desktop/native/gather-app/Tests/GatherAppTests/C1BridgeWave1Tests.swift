// desktop/native/gather-app/Tests/GatherAppTests/C1BridgeWave1Tests.swift
// Wave1 / task-6（G1/G2/G10）的回归测试：C1 桥脚本契约、reload 的"无选中不盲发"、
// 手动 Load Metadata 的显式 ack（含 Live API 落库），以及 VM 的三条新动作。
//
// 全程不 spawn osascript：脚本契约走文本断言，reload 语义走注入的假 AppleScript
// 运行器（CaptureOneBridge.appleScriptRunner 测试接缝），Live API 用例只碰内存 SQLite。
//
// 为什么脚本要按文本断言：G1 的根因不是"脚本不存在"而是"对象归属/属性归属错"，
// 静态字典核对照样会过；这里把 sdef 依据（application 级 selected variants、
// parent image.path、variant 级 reload metadata、document+variants 的 select）
// 钉成断言，改坏契约会直接红。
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

// MARK: - 脚本契约（G1 / G2）

@Suite("C1BridgeWave1 脚本契约（G1/G2）")
struct C1BridgeWave1ScriptContractTests {
    @Test("选中读取：application 级 selected variants + parent image.path，且不吞错")
    func selectedVariantsScriptUsesApplicationLevelSelection() {
        let script = CaptureOneBridge.selectedVariantsScript(appName: "Capture One")
        // sdef: selected variants code=csev 挂在 application 上（CaptureOne.sdef:244-247）。
        #expect(script.contains("selected variants"))
        #expect(!script.contains("selected variants of current document"))
        // variant 没有 path：路径经 parent image 的 path（:1081 / :1541）。
        #expect(script.contains("parent image of v"))
        #expect(script.contains("path of parentImage"))
        // G1 的一半是"错误被吞"：不得再有旧版 `on error return ""` 的整体吞错。
        #expect(!script.contains("on error return"))
        // P2（Wave4b）：允许**受控回退** primary variant（属性不可读时单张降级），
        // 但空选中仍然是空（不能把"没选片"变成"导入当前主图"）。
        #expect(script.contains("on error"))
        #expect(script.contains("primary variant"))
        #expect(script.contains("set selectedVariantsList to {}"))
    }

    @Test("在 C1 中选中：按 image.path 匹配 + document/variants 参数形式")
    func selectVariantsScriptMatchesSelectContract() {
        let script = CaptureOneBridge.selectVariantsScript(
            appName: "Capture One", paths: ["/shoot/a.cr2"])
        // variant 没有 path（旧脚本 every variant whose path 必然报错）。
        #expect(!script.contains("every variant of targetDoc whose path"))
        #expect(script.contains("every image of targetDoc whose path is p"))
        // sdef: select 的直接参数是 document，variant/variants 是具名参数（:1956-1966）。
        #expect(script.contains("select targetDoc variants variantsToSelect"))
        // C7 的 error 报告必须保留：脚本失败不能被当成"没匹配到"或落到 open -a。
        #expect(script.contains("error:"))
    }

    @Test("reload：对选中 variant 逐个调用，document 级调用已删除")
    func reloadMetadataScriptIsPerVariant() {
        let script = CaptureOneBridge.reloadMetadataScript(appName: "Capture One")
        // sdef: reload metadata 的直接参数是 variant（:1852-1855），document 不响应。
        #expect(script.contains("reload metadata v"))
        #expect(!script.contains("reload metadata of current document"))
        // 无选中时返回 0（宿主抛 .noSelection），不向任何对象盲发。
        #expect(script.contains("count of selectedVariantsList"))
        #expect(script.contains("return \"0\""))
    }

    @Test("reload 报告解析：数字才是成功，未知形状返回 nil")
    func reloadedVariantCountParsing() {
        #expect(CaptureOneBridge.reloadedVariantCount(from: "3") == 3)
        #expect(CaptureOneBridge.reloadedVariantCount(from: " 0 ") == 0)
        #expect(CaptureOneBridge.reloadedVariantCount(from: "") == nil)
        #expect(CaptureOneBridge.reloadedVariantCount(from: "ok") == nil)
    }

    @Test("无文档措辞归一：Can't get current document → C1_NO_DOCUMENT")
    func currentDocumentErrorsMapToNoDocument() {
        let error = CaptureOneBridge.classifyMessage("Capture One got an error: Can't get current document.")
        #expect(error == .noDocument)
        #expect(error.description == GatherErrorCode.C1_NO_DOCUMENT.rawValue)
    }

    @Test("错误码：.noSelection 走 C1_NO_SELECTED_PHOTOS，且满足 CodedError")
    func noSelectionCarriesStableCode() {
        let error = CaptureOneBridgeError.noSelection
        #expect(error.code == .C1_NO_SELECTED_PHOTOS)
        #expect(error.description == GatherErrorCode.C1_NO_SELECTED_PHOTOS.rawValue)
    }
}

// MARK: - reload 语义（G2）与选中读取的路径过滤

/// 组装注入式桥：app 名探测回固定值，其余脚本回给定输出/抛给定错误。
private func makeWave1Bridge(
    ack: LockedBox<Wave1AckState>,
    scriptOutput: @escaping @Sendable (String) throws -> String
) -> CaptureOneBridge {
    CaptureOneBridge(
        reloadSettleDelay: .zero, prepareReload: { sessionId, _ in
            CaptureOneReloadPlan(targets: []) { ack.lock.withLock { ack.ids.append(sessionId) } }
        },
        appleScriptRunner: { script in
            // 应用名探测（System Events）必须回一个安全名字，否则桥会在预检阶段退出。
            if script.contains("System Events") { return "Capture One" }
            return try scriptOutput(script)
        })
}

private struct Wave1AckState {
    var ids: [String] = []
}

private struct Wave1AckStamp {
    var at: Date?
}

@Suite("C1BridgeWave1 reload 语义（G2）")
struct C1BridgeWave1ReloadTests {
    @Test("reloadSettleDelay：生产默认 500ms，测试接缝可注入 .zero")
    func reloadSettleDelayIsInjectable() {
        #expect(CaptureOneBridge().reloadSettleDelay == .milliseconds(500))
        #expect(CaptureOneBridge(reloadSettleDelay: .zero).reloadSettleDelay == .zero)
    }

    @Test("settle 窗口先于 durable ack（顺序回归）")
    func reloadSettlesBeforeWritingAck() async throws {
        let start = Date()
        let ack = LockedBox(Wave1AckStamp())
        let bridge = CaptureOneBridge(
            reloadSettleDelay: .milliseconds(80),
            prepareReload: { _, _ in
                CaptureOneReloadPlan(targets: []) { ack.lock.withLock { ack.at = Date() } }
            },
            appleScriptRunner: { script in
                if script.contains("System Events") { return "Capture One" }
                return "1"
            })
        try await bridge.reloadMetadata(sessionId: "s")
        let ackAt = try #require(ack.lock.withLock { ack.at })
        let elapsed = ackAt.timeIntervalSince(start)
        #expect(elapsed >= 0.05, "ack 必须在 settle 窗口之后写入（实测 \(elapsed) s）")
    }

    @Test("无选中（脚本回 0）→ 抛 .noSelection，且不写 durable ack")
    func noSelectionDoesNotWriteAck() async {
        let ack = LockedBox(Wave1AckState())
        let bridge = makeWave1Bridge(ack: ack) { _ in "0" }
        do {
            try await bridge.reloadMetadata(sessionId: "s1")
            Issue.record("无选中时 reload 必须失败，不能假装成功")
        } catch let error as CaptureOneBridgeError {
            #expect(error == .noSelection)
        } catch {
            Issue.record("意外的错误类型：\(error)")
        }
        #expect(ack.lock.withLock { ack.ids }.isEmpty)
    }

    @Test("脚本报告形状不认识 → C1_SCRIPT_FAILED，且诊断保留原文")
    func unrecognizedReportSurfacesScriptFailed() async {
        let ack = LockedBox(Wave1AckState())
        let bridge = makeWave1Bridge(ack: ack) { _ in "reloaded" }
        do {
            try await bridge.reloadMetadata(sessionId: "s1")
            Issue.record("未知报告形状必须当脚本契约失败")
        } catch let error as CaptureOneBridgeError {
            guard case .scriptFailed(let message) = error else {
                Issue.record("期望 scriptFailed，实际 \(error)")
                return
            }
            #expect(message.contains("reloaded"))
        } catch {
            Issue.record("意外的错误类型：\(error)")
        }
        #expect(ack.lock.withLock { ack.ids }.isEmpty)
    }

    @Test("成功重载（脚本回 2）→ 写 durable ack")
    func successWritesAck() async throws {
        let ack = LockedBox(Wave1AckState())
        let bridge = makeWave1Bridge(ack: ack) { _ in "2" }
        try await bridge.reloadMetadata(sessionId: "s1")
        #expect(ack.lock.withLock { ack.ids } == ["s1"])
    }

    @Test("脚本执行失败直接上浮 C1_SCRIPT_FAILED（不被吞成\"没有选中\"）")
    func scriptFailurePropagates() async {
        let ack = LockedBox(Wave1AckState())
        let bridge = makeWave1Bridge(ack: ack) { _ in
            throw CaptureOneBridgeError.scriptFailed("-1728 handled by host")
        }
        do {
            try await bridge.reloadMetadata(sessionId: "s1")
            Issue.record("脚本失败必须上浮")
        } catch let error as CaptureOneBridgeError {
            #expect(error == .scriptFailed("-1728 handled by host"))
        } catch {
            Issue.record("意外的错误类型：\(error)")
        }
        #expect(ack.lock.withLock { ack.ids }.isEmpty)
    }
}

@Suite("C1BridgeWave1 选中读取（G1）")
struct C1BridgeWave1SelectionReadTests {
    @Test("只返回存在且绝对路径；不存在的条目被过滤")
    func filtersMissingAndRelativePaths() async throws {
        let existing = testTempRoot()
            .appendingPathComponent("gather-c1-\(UUID().uuidString).cr2").path
        #expect(FileManager.default.createFile(atPath: existing, contents: Data()))
        defer { try? FileManager.default.removeItem(atPath: existing) }
        let ack = LockedBox(Wave1AckState())
        let bridge = makeWave1Bridge(ack: ack) { _ in
            "\(existing)\n/definitely/not/exists.cr2\nrelative/file.cr2\n"
        }
        let paths = try await bridge.selectedPhotoPaths()
        #expect(paths == [existing])
    }

    @Test("脚本失败不再返回空数组（旧 on error 行为）")
    func scriptFailureDoesNotLookLikeEmptySelection() async {
        let ack = LockedBox(Wave1AckState())
        let bridge = makeWave1Bridge(ack: ack) { _ in
            throw CaptureOneBridgeError.scriptFailed("Can't get parent image")
        }
        do {
            _ = try await bridge.selectedPhotoPaths()
            Issue.record("脚本失败必须以错误上浮，而不是空选中")
        } catch let error as CaptureOneBridgeError {
            #expect(error == .scriptFailed("Can't get parent image"))
        } catch {
            Issue.record("意外的错误类型：\(error)")
        }
    }
}

// MARK: - Live API：手动 ack 落库（G2）

private final class Wave1WritebackPort: CullingWritebackPort {
    func preview(
        sessionId: String,
        module: String,
        options: WritebackOptions,
        photoIds: Set<String>?,
        keywordAdditions: [String: [String]]?
    ) async throws -> WritebackPreview {
        WritebackPreview(items: [], totalCount: 0, affectedPhotos: 0)
    }

    func persistAttributes(items: [WritebackItem]) throws {}

    func execute(
        sessionId: String, module: String, items: [WritebackItem]
    ) async throws -> WritebackResult {
        WritebackResult(
            totalAffected: 0, written: 0, failed: 0, skipped: 0,
            errors: [], failedItems: [], report: "Written: 0, Failed: 0, Skipped: 0")
    }

    func retryFailed(sessionId: String, module: String) async throws -> WritebackResult {
        try await execute(sessionId: sessionId, module: module, items: [])
    }

    func getItems(sessionId: String, module: String, status: String?) throws -> [WritebackItem] {
        []
    }
}

private struct Wave1CullingFixture {
    let db: DBConnection
    let sessionRepo: SessionRepo
    let sessionId: String
    let api: LiveCullingAPI

    init() throws {
        let db = try makeTestDB()
        let sessionRepo = SessionRepo(connection: db)
        let session = try sessionRepo.create(name: "wave1-c1", source: "test")
        let decisionRepo = CullingDecisionRepo(connection: db)
        let service = CullingServiceFactory.make(
            photoRepo: PhotoRepo(connection: db),
            cullingDecisionRepo: decisionRepo,
            similarityResultRepo: SimilarityResultRepo(connection: db),
            metadataCacheRepo: MetadataCacheRepo(connection: db),
            connection: db,
            metadataMutations: NoopMetadataMutationPort(),
            writeback: Wave1WritebackPort(),
            cullingHistoryRepo: CullingHistoryRepo(connection: db))
        let triage = TriageService(
            repository: TriageRepo(connection: db),
            decisions: decisionRepo,
            history: CullingHistoryRepo(connection: db),
            transactions: db)
        self.db = db
        self.sessionRepo = sessionRepo
        self.sessionId = session.id
        self.api = LiveCullingAPI(
            cullingService: service, triageService: triage, sessionRepo: sessionRepo)
    }
}

private func wave1GatherError(_ body: () async throws -> Void) async -> GatherError? {
    do {
        try await body()
        return nil
    } catch let error as GatherError {
        return error
    } catch {
        return nil
    }
}

@Suite("C1BridgeWave1 手动 ack（Live API）")
struct C1BridgeWave1ManualAckAPITests {
    @Test("acknowledgeManualReload：写 sessions.reload_acked_at，syncStatus 可见")
    func ackWritesDurableColumn() async throws {
        let fixture = try Wave1CullingFixture()
        #expect(try fixture.sessionRepo.get(id: fixture.sessionId)?.reloadAckedAt == nil)
        let before = try await fixture.api.syncStatus(fixture.sessionId)
        #expect(before.reloadAckedAt == nil)

        _ = try fixture.db.prepare("""
            INSERT INTO deliveries (xmp_path, photo_path, status, created_at, updated_at)
            VALUES ('/shoot/a.xmp', '/shoot/a.cr2', 'written', 'now', 'now')
            """).run([])
        _ = try DeliveryRepo(connection: fixture.db).linkSession(
            xmpPath: "/shoot/a.xmp", sessionId: fixture.sessionId)
        await #expect(throws: GatherError.self) {
            try await fixture.api.acknowledgeManualReload(fixture.sessionId, batch: before.batch)
        }
        let current = try await fixture.api.syncStatus(fixture.sessionId)
        #expect(try await fixture.api.acknowledgeManualReload(fixture.sessionId, batch: current.batch))

        #expect(try fixture.sessionRepo.get(id: fixture.sessionId)?.reloadAckedAt != nil)
        let after = try await fixture.api.syncStatus(fixture.sessionId)
        #expect(after.reloadAckedAt != nil)
    }

    @Test("acknowledgeManualReload：会话不存在 → SESSION_NOT_FOUND（不写孤儿列）")
    func missingSessionReportsNotFound() async throws {
        let fixture = try Wave1CullingFixture()
        let error = await wave1GatherError {
            _ = try await fixture.api.acknowledgeManualReload("missing-session")
        }
        #expect(error?.code == .SESSION_NOT_FOUND)
    }

    @Test("acknowledgeManualReload：空 sessionId → INVALID_PARAM")
    func blankSessionReportsInvalidParam() async throws {
        let fixture = try Wave1CullingFixture()
        let error = await wave1GatherError {
            _ = try await fixture.api.acknowledgeManualReload("   ")
        }
        #expect(error?.code == .INVALID_PARAM)
    }
}

// MARK: - VM 三条新动作（G2 手动 ack / G2 失败提示 / G10 在 C1 中显示）

/// C1 往返三协议的测试替身（可注入 reload/select 错误与自动 reload 失败）。
///
/// 与生产的 C1RoundTripCoordinator 同一形状：一个 @MainActor 类同时满足
/// C1RoundTripReloading / C1RoundTripExtending / CaptureOneBridging，这样 VM 的
/// "协调器优先"分支与"在 C1 中显示"分支都能被覆盖。
@MainActor
private final class Wave1FakeC1RoundTrip: C1RoundTripReloading, C1RoundTripExtending, CaptureOneBridging {
    var reloadCalls: [String] = []
    var reloadError: (any Error)?
    var autoReloadFailure: C1AutoReloadFailure?
    var selectCalls: [[String]] = []
    var selectError: (any Error)?
    var selectResult = C1SelectionOutcome(
        method: .appleScript, paths: [], notFound: [], appName: "Capture One")

    func reloadMetadata(sessionId: String) async throws {
        reloadCalls.append(sessionId)
        if let reloadError { throw reloadError }
    }

    var reloadBatch: DeliveryBatch?
    func reloadMetadata(sessionId: String, batch: DeliveryBatch?) async throws {
        reloadBatch = batch
        try await reloadMetadata(sessionId: sessionId)
    }

    func currentAutoReloadFailure() -> C1AutoReloadFailure? { autoReloadFailure }

    func clearAutoReloadFailure() { autoReloadFailure = nil }

    func selectVariants(paths: [String]) async throws -> C1SelectionOutcome {
        selectCalls.append(paths)
        if let selectError { throw selectError }
        return selectResult
    }

    func adjustmentHints(paths: [String]) -> [C1AdjustmentHint] {
        paths.map { C1AdjustmentHint.none(photoPath: $0) }
    }

    func selectedPhotoPaths() async throws -> [String] { [] }

    func checkHealth() async -> Result<String, CaptureOneBridgeError> { .success("fake") }

    func preflight() async -> C1PreflightStatus {
        C1PreflightStatus(
            reachable: true, appRunning: true, automationAuthorized: true,
            documentOpen: true, timedOut: false, appName: "Capture One")
    }

    nonisolated static func documentProbeScript(appName: String) -> String {
        "wave1-probe:" + appName
    }
}

@MainActor
private func makeWave1CullingStack(
    captureOne: any CaptureOneBridging
) -> (CullingViewModel, B8CullingAPIStub) {
    let culling = B8CullingAPIStub()
    let viewModel = CullingViewModel(
        sessionId: "s1",
        culling: culling,
        navigation: B8NavigationAPIStub(),
        metadata: B6bMetadataAPIStub(),
        jobs: B5bJobAPIStub(),
        quality: B5bQualityAPIStub(),
        captureOne: captureOne)
    return (viewModel, culling)
}

/// 重载成功后的投影：ack 已写 + 仍有待确认行（confirm 按钮在状态条里可用）。
private func wave1AckedSyncStatus() -> CullingSyncStatus {
    CullingSyncStatus(
        summary: b8SyncSummary(sessionId: "s1", written: 2),
        reloadAckedAt: "2026-11-11T08:00:00.000Z")
}

@Suite("C1BridgeWave1 VM 动作（G2/G10）")
@MainActor
struct C1BridgeWave1ViewModelTests {
    @Test("没有安装 Capture One 时使用服务门禁，不需要伪造回执或发起自动重载")
    func noCaptureOneDoesNotRequireAcknowledgement() async {
        let fake = Wave1FakeC1RoundTrip()
        let (viewModel, culling) = makeWave1CullingStack(captureOne: fake)
        viewModel.reloadAckGateEnabled = { false }
        culling.syncStatusResult = CullingSyncStatus(summary: b8SyncSummary(written: 2))
        await viewModel.refreshSyncStatus()
        #expect(!viewModel.reloadAcked)
        #expect(!viewModel.needsReloadAck)
        #expect(!viewModel.canLoadMetadata)
        #expect(viewModel.canConfirmSync)
        #expect(fake.reloadCalls.isEmpty)
        #expect(culling.acknowledgeManualReloadCalls.isEmpty)

        culling.syncStatusResult = CullingSyncStatus(summary: b8SyncSummary(pending: 1, written: 2))
        await viewModel.refreshSyncStatus()
        #expect(!viewModel.canConfirmSync)
        viewModel.reloadAckGateEnabled = { true }
        culling.syncStatusResult = CullingSyncStatus(summary: b8SyncSummary(written: 2), reloadAckedAt: "")
        await viewModel.refreshSyncStatus()
        #expect(viewModel.needsReloadAck)
        #expect(!viewModel.canConfirmSync)
        #expect(fake.reloadCalls.isEmpty)
    }

    @Test("回执读取失败撤回上一批的确认入口")
    func unreadableAckClearsStaleControls() async {
        let (viewModel, culling) = makeWave1CullingStack(captureOne: Wave1FakeC1RoundTrip())
        culling.syncStatusResult = wave1AckedSyncStatus()
        await viewModel.refreshSyncStatus()
        #expect(viewModel.canConfirmSync)
        culling.syncStatusError = GatherError(code: .SESSION_NOT_FOUND)
        await viewModel.refreshSyncStatus()
        #expect(!viewModel.canConfirmSync)
        #expect(!viewModel.reloadAcked)
        #expect(viewModel.lastSyncError != nil)
    }

    @Test("显式文件夹目标覆盖主机判定，手动回执、确认和清理都使用用户看到的修订")
    func commandsCarryDisplayedRevision() async throws {
        let fake = Wave1FakeC1RoundTrip()
        let (viewModel, culling) = makeWave1CullingStack(captureOne: fake)
        let first = DeliveryBatch(sessionId: "s1", target: .captureOne,
                                  requiresReload: true, revisions: [5: 1], reloadable: true)
        let next = DeliveryBatch(sessionId: "s1", target: .folder,
                                 requiresReload: false, revisions: [5: 2], reloadable: true)
        culling.syncStatusResult = CullingSyncStatus(summary: b8SyncSummary(written: 1), batch: first)
        await viewModel.refreshSyncStatus()
        let displayed = try #require(viewModel.deliveryBatch)
        culling.syncStatusResult = CullingSyncStatus(summary: b8SyncSummary(written: 1), batch: next)
        await viewModel.setDeliveryTarget(.folder)
        #expect(viewModel.deliveryBatch == next)
        #expect(viewModel.canConfirmSync)
        #expect(!viewModel.canLoadMetadata)
        await viewModel.reloadCaptureOne(batch: displayed)
        await viewModel.acknowledgeManualReload(batch: displayed)
        await viewModel.confirmSync(batch: displayed)
        await viewModel.finalizeSync(confirmed: true, batch: displayed)
        await viewModel.cleanup(confirmed: true, l10n: L10n(language: .zhCN), batch: displayed)
        #expect(fake.reloadBatch == first)
        let actions = culling.deliveryActions
        try #require(actions.count == 3)
        guard case .setTarget(.folder) = actions[0],
              case .manualReload(first) = actions[1], case .confirm(first) = actions[2] else {
            Issue.record("交付命令丢失原始批次")
            return
        }
        #expect(culling.finalizeInputs.first?.value.batch == first)
        #expect(culling.cleanupInputs.first?.value.batch == first)
    }

    @Test("人脸关键词写回只在需要重载的工作区提示 Capture One")
    func faceWritebackHintFollowsDeliveryTarget() {
        let dialog = PendingFaceWriteback(clusterCount: 1, affectedPhotos: 2, itemCount: 2, samplePath: nil)
        let l10n = L10n(language: .zhCN)
        #expect(dialog.scopeText(with: l10n, requiresReload: true).contains("Capture One"))
        #expect(!dialog.scopeText(with: l10n, requiresReload: false).contains("Capture One"))
    }

    @Test("关键词交付使用持久回执，换目标与同量换批不会改写已打开的确认")
    func keywordDeliveryUsesDisplayedRevision() async throws {
        let capture = Wave1FakeC1RoundTrip()
        let status = B8CullingAPIStub()
        let faceAPI = B8FaceAPIStub()
        let similarityAPI = B8SimilarityAPIStub()
        let face = FaceKeywordingViewModel(sessionId: "s1", face: faceAPI, jobs: B5bJobAPIStub(),
                                           captureOne: capture, deliveryAPI: status)
        let similarity = SimilarityViewModel(sessionId: "s1", similarity: similarityAPI, jobs: B5bJobAPIStub(),
                                             captureOne: capture, deliveryAPI: status)
        let first = DeliveryBatch(sessionId: "s1", target: .captureOne, requiresReload: true,
                                  revisions: [7: 1], reloadable: true)
        let next = DeliveryBatch(sessionId: "s1", target: .folder, requiresReload: false, revisions: [7: 2])
        let summary = b8SyncSummary(written: 1)
        status.syncStatusResult = CullingSyncStatus(summary: summary, batch: first)
        similarityAPI.writebackItemsValue = [b8SimilarityWritebackItem(status: "written")]
        await similarity.reloadSyncState()
        #expect(!similarity.syncControls.canConfirmSync)
        #expect(similarity.syncControls.canLoadMetadata)
        status.syncStatusResult = CullingSyncStatus(summary: summary, reloadAckedAt: "ack", batch: first)
        await face.refreshDelivery()
        await similarity.reloadSyncState()
        #expect(similarity.syncControls.canConfirmSync)
        let faceDialog = PendingKeywordDelivery(batch: try #require(face.delivery?.batch))
        let simDialog = PendingKeywordDelivery(batch: try #require(similarity.delivery?.batch))
        await face.confirmSync(batch: faceDialog.batch)
        #expect(face.isSyncConfirmed)
        status.syncStatusResult = CullingSyncStatus(summary: summary, batch: next)
        await face.refreshDelivery()
        await similarity.reloadSyncState()
        #expect(!face.isSyncConfirmed)
        #expect(similarity.syncControls.canConfirmSync)
        #expect(!similarity.syncControls.canLoadMetadata)
        await similarity.loadMetadataInCaptureOne(batch: simDialog.batch)
        #expect(capture.reloadBatch == first)
        await face.reloadCaptureOne(batch: faceDialog.batch)
        #expect(capture.reloadBatch == first)
        await face.reloadCaptureOne(batch: faceDialog.batch, acknowledgeOnly: true)
        await similarity.loadMetadataInCaptureOne(batch: simDialog.batch, acknowledgeOnly: true)
        #expect(status.deliveryActions.count == 2)
        for action in status.deliveryActions {
            guard case .manualReload(first) = action else {
                Issue.record("关键词手动回执沿用了当前批次")
                return
            }
        }
        faceAPI.confirmSyncError = GatherError(code: .INVALID_PARAM)
        similarityAPI.confirmError = GatherError(code: .INVALID_PARAM)
        await face.confirmSync(batch: faceDialog.batch)
        await similarity.confirmSync(batch: simDialog.batch)
        #expect(!face.isSyncConfirmed)
        #expect(faceAPI.confirmBatches == [first, first])
        #expect(similarityAPI.confirmBatches == [first])
        await face.cleanup(confirmed: true, batch: faceDialog.batch)
        await similarity.cleanupKeywordWriteback(confirmed: true, batch: simDialog.batch)
        #expect(faceAPI.cleanupInputs.first?.value.batch == first)
        #expect(similarityAPI.cleanupInputs.first?.value.batch == first)
        status.syncStatusError = GatherError(code: .SESSION_NOT_FOUND)
        await face.refreshDelivery()
        await similarity.reloadSyncState()
        #expect(face.delivery == nil)
        #expect(similarity.delivery == nil)
        #expect(!similarity.syncControls.canConfirmSync)
    }

    @Test("acknowledgeManualReload：写 ack、置 reloadAcked、可确认同步")
    func manualAckRefreshesGate() async {
        let fake = Wave1FakeC1RoundTrip()
        let (viewModel, culling) = makeWave1CullingStack(captureOne: fake)
        culling.syncStatusResult = wave1AckedSyncStatus()

        await viewModel.acknowledgeManualReload()

        #expect(culling.acknowledgeManualReloadCalls == ["s1"])
        #expect(viewModel.reloadAcked)
        #expect(viewModel.canConfirmSync)
        #expect(viewModel.notice != nil)
        #expect(viewModel.errorMessage == nil)
    }

    @Test("acknowledgeManualReload 失败 → 错误码可见，不伪造已确认")
    func manualAckFailureSurfacesCode() async {
        let fake = Wave1FakeC1RoundTrip()
        let (viewModel, culling) = makeWave1CullingStack(captureOne: fake)
        culling.acknowledgeManualReloadError = GatherError(code: .SESSION_NOT_FOUND)

        await viewModel.acknowledgeManualReload()

        #expect(viewModel.errorMessage?.code == GatherErrorCode.SESSION_NOT_FOUND.rawValue)
        #expect(!viewModel.reloadAcked)
    }

    @Test("reload 失败：C1RoundTripError 码值上屏（不再是通用文案）")
    func reloadFailureMapsRoundTripCode() async {
        let fake = Wave1FakeC1RoundTrip()
        fake.reloadError = C1RoundTripError.bridgeFailed(
            code: GatherErrorCode.C1_NO_SELECTED_PHOTOS.rawValue, message: "no selection")
        let (viewModel, _) = makeWave1CullingStack(captureOne: fake)

        await viewModel.reloadCaptureOne()

        #expect(fake.reloadCalls == ["s1"])
        #expect(viewModel.errorMessage?.code == GatherErrorCode.C1_NO_SELECTED_PHOTOS.rawValue)
    }

    @Test("reload 成功：走协调器、reloadAcked 置位、发布提示")
    func reloadSuccessSetsAcked() async {
        let fake = Wave1FakeC1RoundTrip()
        let (viewModel, culling) = makeWave1CullingStack(captureOne: fake)
        culling.syncStatusResult = wave1AckedSyncStatus()

        await viewModel.reloadCaptureOne()

        #expect(fake.reloadCalls == ["s1"])
        #expect(viewModel.reloadAcked)
        #expect(viewModel.notice != nil)
        #expect(viewModel.errorMessage == nil)
    }

    @Test("showInCaptureOne：有选择集时把选择集路径交给 C1")
    func showInCaptureOneUsesSelection() async {
        let fake = Wave1FakeC1RoundTrip()
        fake.selectResult = C1SelectionOutcome(
            method: .appleScript, paths: ["/shoot/p1.jpg"], notFound: [], appName: "Capture One")
        let (viewModel, culling) = makeWave1CullingStack(captureOne: fake)
        culling.pageResult = b8CullingPage([
            b8CullingAsset("p1"), b8CullingAsset("p2"),
        ])
        await viewModel.load()
        viewModel.toggleSelection("p1")

        await viewModel.showInCaptureOne()

        #expect(fake.selectCalls == [["/shoot/p1.jpg"]])
        #expect(viewModel.notice != nil)
    }

    @Test("showInCaptureOne：无选择集时用当前照片")
    func showInCaptureOneFallsBackToCurrentPhoto() async {
        let fake = Wave1FakeC1RoundTrip()
        fake.selectResult = C1SelectionOutcome(
            method: .appleScript, paths: ["/shoot/p2.jpg"], notFound: [], appName: "Capture One")
        let (viewModel, culling) = makeWave1CullingStack(captureOne: fake)
        culling.pageResult = b8CullingPage([b8CullingAsset("p2")])
        await viewModel.load()

        await viewModel.showInCaptureOne()

        #expect(fake.selectCalls == [["/shoot/p2.jpg"]])
    }

    @Test("showInCaptureOne：部分不在当前目录时提示两个计数")
    func showInCaptureOneReportsNotFound() async {
        let fake = Wave1FakeC1RoundTrip()
        fake.selectResult = C1SelectionOutcome(
            method: .appleScript, paths: ["/shoot/p1.jpg"],
            notFound: ["/elsewhere/p9.jpg"], appName: "Capture One")
        let (viewModel, culling) = makeWave1CullingStack(captureOne: fake)
        culling.pageResult = b8CullingPage([b8CullingAsset("p1")])
        await viewModel.load()

        await viewModel.showInCaptureOne()

        let notice = viewModel.notice?.resolve(with: L10n(language: .zhCN)) ?? ""
        #expect(notice.contains("1") && notice.contains("1 张不在"))
        #expect(viewModel.errorMessage == nil)
    }

    @Test("自动 reload 因\"没有选中照片\"失败 → 提示可执行的下一步")
    func autoReloadNoSelectionShowsActionableHint() async {
        let fake = Wave1FakeC1RoundTrip()
        fake.autoReloadFailure = C1AutoReloadFailure(
            sessionId: "s1",
            code: GatherErrorCode.C1_NO_SELECTED_PHOTOS.rawValue,
            message: "no selected variant",
            attemptedAt: "2026-11-11T08:00:00.000Z")
        let (viewModel, _) = makeWave1CullingStack(captureOne: fake)

        viewModel.handleC1AutoReloadFailure()

        #expect(viewModel.errorMessage?.origin == .localValidation)
        #expect(viewModel.errorMessage?.code.contains("Capture One 没有选中的照片") == true)
    }
}
