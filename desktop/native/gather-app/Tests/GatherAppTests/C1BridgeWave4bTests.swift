// desktop/native/gather-app/Tests/GatherAppTests/C1BridgeWave4bTests.swift
// Wave4b / task-41 回归（C1 P2）：自动 reload 先 select 写盘照片、primary variant 回退文案、
// malformed 行计数、latestScanJob 稳定选择、Hot Folder 安装判定、MetadataSyncBar 动作注入。
// Wave5 / task-11：增补 R12「在 C1 中显示」的 deselect-first 契约（见下方 R12 套件）。
//
// 不连真 C1（注入 appleScriptRunner）、不跑 GUI；扫描 job 用 DTO 直接构造。
import Foundation
import Testing

/// 脚本/ack 收集器（LockedBox 的动态成员只能映射到 State 的具名属性）。
private struct ScriptLog {
    var items: [String] = []
}
import GatherProtocol
import GatherPersistence
import GatherApplication
import GatherTestSupport
@testable import GatherUI
@testable import GatherHost

// MARK: - 已写盘照片重载

@Suite("Capture One 交付重载")
struct C1BridgeWave4bPreselectTests {
    private static func reloadReport(_ flags: String, document: String = "fixture-document") -> String {
        "RELOAD\t\(document)\t/fixtures/Library.cocatalog\tfixture-collection\tColor=Red\n"
            + flags.trimmingCharacters(in: .newlines) + "\nEND\n"
    }

    private func makeBridge(
        scripts: LockedBox<ScriptLog>,
        ack: LockedBox<ScriptLog>,
        written: @escaping (String) throws -> [String] = { _ in [] },
        rating: Int? = 3,
        reply: @escaping @Sendable (String) -> String = { _ in "1\n1" },
        document: @escaping @Sendable (String) -> String = { _ in "fixture-document" }
    ) -> CaptureOneBridge {
        CaptureOneBridge(
            reloadSettleDelay: .zero,
            prepareReload: { id, _ in
                let targets = try written(id).map { CaptureOneReloadTarget(photoPath: $0, rating: rating) }
                return CaptureOneReloadPlan(targets: targets) {
                    ack.lock.withLock { ack.items.append(id) }
                }
            },
            appleScriptRunner: { script in
                scripts.lock.withLock { scripts.items.append(script) }
                if script.contains("System Events") { return "Capture One" }
                let flags = reply(script)
                if script.contains("set targetsToReload"), !flags.hasPrefix("ERROR\t") {
                    return Self.reloadReport(flags, document: document(script))
                }
                return flags
            })
    }

    @Test("重载交付的具体照片，跳过选中状态")
    func reloadsDeliveredPhotos() async throws {
        let scripts = LockedBox(ScriptLog())
        let ack = LockedBox(ScriptLog())
        let bridge = makeBridge(scripts: scripts, ack: ack, written: { _ in
            ["/shoot/a.cr2", "/shoot/b.cr2"]
        })
        try await bridge.reloadMetadata(sessionId: "s1")
        let commands = scripts.lock.withLock { scripts.items }
        let reload = try #require(commands.first { $0.contains("reload metadata v") })
        #expect(reload.contains("/shoot/a.cr2") && reload.contains("/shoot/b.cr2"))
        #expect(!reload.contains("selected variants"))
        #expect(ack.lock.withLock { ack.items } == ["s1"])
    }

    @Test("没有待确认交付时允许手动重载当前选中项")
    func emptyDeliveryReloadsSelection() async throws {
        let scripts = LockedBox(ScriptLog())
        let ack = LockedBox(ScriptLog())
        let bridge = makeBridge(scripts: scripts, ack: ack, reply: { _ in "1" })
        try await bridge.reloadMetadata(sessionId: "s1")
        #expect(scripts.lock.withLock { scripts.items }.contains { $0.contains("selected variants") })
    }

    @Test("快照读取失败时直接报告错误")
    func snapshotFailureDoesNotReload() async {
        let scripts = LockedBox(ScriptLog())
        let ack = LockedBox(ScriptLog())
        let bridge = makeBridge(scripts: scripts, ack: ack, written: { _ in
            throw GatherError(code: .SESSION_NOT_FOUND)
        })
        await #expect(throws: GatherError.self) { try await bridge.reloadMetadata(sessionId: "s1") }
        #expect(scripts.lock.withLock { scripts.items }.isEmpty)
        #expect(ack.lock.withLock { ack.items }.isEmpty)
    }

    @Test("部分重载或报告缺行均不写会话回执", arguments: ["1\n0", "1"])
    func incompleteReloadDoesNotAck(report: String) async {
        let scripts = LockedBox(ScriptLog())
        let ack = LockedBox(ScriptLog())
        let bridge = makeBridge(scripts: scripts, ack: ack, written: { _ in
            ["/shoot/a.cr2", "/shoot/b.cr2"]
        }, reply: { _ in report })
        await #expect(throws: CaptureOneBridgeError.self) {
            try await bridge.reloadMetadata(sessionId: "s1")
        }
        #expect(ack.lock.withLock { ack.items }.isEmpty)
    }

    @Test("匹配照片但星级未载入时，保留缺失与值不符的计数，拒绝会话回执")
    func unverifiedMetadataDoesNotAck() async {
        let scripts = LockedBox(ScriptLog())
        let ack = LockedBox(ScriptLog())
        let bridge = makeBridge(scripts: scripts, ack: ack, written: { _ in
            ["/shoot/a.jpg", "/shoot/b.jpg", "/shoot/c.jpg"]
        }, rating: 4, reply: { _ in "1\n2\n0" })
        await #expect(throws: CaptureOneBridgeError.reloadIncomplete(verified: 1, missing: 1, mismatched: 1)) {
            try await bridge.reloadMetadata(sessionId: "s1")
        }
        #expect(scripts.lock.withLock {
            scripts.items.contains { $0.contains("{{\"/shoot/a.jpg\"}, 4, missing value, missing value, true}") && $0.contains("rating of v") }
        })
        #expect(ack.lock.withLock { ack.items }.isEmpty)
    }

    @Test("关键词和标题必须回读，无法验证层级时即使收到成功标记也保持待确认")
    func verifiesKeywordAndTextAndWithholdsAmbiguousHierarchy() async {
        let scripts = LockedBox(ScriptLog())
        let ack = LockedBox(ScriptLog())
        let targets = [
            CaptureOneReloadTarget(photoPath: "/shoot/a.jpg", keywords: ["beach"],
                                   textFields: [.title: "one\ntwo"]),
            CaptureOneReloadTarget(photoPath: "/shoot/b.jpg", keywords: ["People|Alice"]),
        ]
        let bridge = CaptureOneBridge(
            reloadSettleDelay: .zero,
            prepareReload: { _, _ in
                CaptureOneReloadPlan(targets: targets) {
                    ack.lock.withLock { ack.items.append("s1") }
                }
            },
            appleScriptRunner: { script in
                scripts.lock.withLock { scripts.items.append(script) }
                return script.contains("System Events") ? "Capture One" : Self.reloadReport("1\n1")
            })
        await #expect(throws: CaptureOneBridgeError.reloadIncomplete(verified: 1, missing: 0, mismatched: 1)) {
            try await bridge.reloadMetadata(sessionId: "s1")
        }
        let script = scripts.lock.withLock { scripts.items.last ?? "" }
        #expect(script.contains("keywords of v"))
        #expect(script.contains("status title of v"))
        #expect(script.contains("(character id 10)"))
        #expect(ack.lock.withLock { ack.items }.isEmpty)
    }

    @Test("大批量跨脚本重载，所有批完成后记一次回执")
    func largeDeliveryReloadsAllBatches() async throws {
        let scripts = LockedBox(ScriptLog())
        let ack = LockedBox(ScriptLog())
        let limit = CaptureOneBridge.maxVariantWritebackItems
        let bridge = makeBridge(scripts: scripts, ack: ack, written: { _ in
            (0...limit).map { "/shoot/\($0).cr2" }
        }, reply: { script in
            script.contains("/shoot/\(limit).cr2") ? "1" : String(repeating: "1\n", count: limit)
        })
        try await bridge.reloadMetadata(sessionId: "s1")
        let batches = scripts.lock.withLock { scripts.items }.filter { $0.contains("reload metadata v") }
        #expect(batches.count == 2)
        #expect(batches.last?.contains("/shoot/\(limit).cr2") == true)
        #expect(batches.last?.contains("\"fixture-document\" & (character id 9)") == true)
        #expect(ack.lock.withLock { ack.items } == ["s1"])
    }

    @Test("Reject receipts from a second Capture One document even when every row reports success")
    func rejectsMixedDocumentReceipts() async {
        let scripts = LockedBox(ScriptLog())
        let ack = LockedBox(ScriptLog())
        let limit = CaptureOneBridge.maxVariantWritebackItems
        let bridge = makeBridge(scripts: scripts, ack: ack, written: { _ in
            (0...limit).map { "/shoot/\($0).cr2" }
        }, reply: { script in
            script.contains("/shoot/\(limit).cr2") ? "1" : String(repeating: "1\n", count: limit)
        }, document: { script in
            script.contains("/shoot/\(limit).cr2") ? "another-document" : "fixture-document"
        })
        await #expect(throws: CaptureOneBridge.reloadContextChanged) {
            try await bridge.reloadMetadata(sessionId: "s1")
        }
        #expect(ack.lock.withLock { ack.items }.isEmpty)
    }

    @Test("A bound workspace reloads only its active Capture One document",
          arguments: ["fixture-document", "another-document"])
    func checksWorkspaceBindingBeforeReload(activeDocument: String) async throws {
        let scripts = LockedBox(ScriptLog())
        let ack = LockedBox(ScriptLog())
        let binding = CaptureOneHandoffDocument(
            scriptID: "fixture-document", name: "Project", path: "/fixtures/Library.cocatalog").id
        let bridge = CaptureOneBridge(
            reloadSettleDelay: .zero,
            prepareReload: { _, _ in
                CaptureOneReloadPlan(targets: [
                    CaptureOneReloadTarget(photoPath: "/shoot/same-in-both-catalogs.cr2", rating: 4),
                ], documentBinding: binding) {
                    ack.lock.withLock { ack.items.append("s1") }
                }
            },
            appleScriptRunner: { script in
                scripts.lock.withLock { scripts.items.append(script) }
                if script.contains("System Events") { return "Capture One" }
                if script.contains("reload metadata v") {
                    return Self.reloadReport("1", document: activeDocument)
                }
                return Self.reloadReport("", document: activeDocument).replacingOccurrences(of: "\n\nEND", with: "\nEND")
            })
        if activeDocument == "fixture-document" {
            try await bridge.reloadMetadata(sessionId: "s1")
            #expect(ack.lock.withLock { ack.items } == ["s1"])
            let writeScript = try #require(scripts.lock.withLock {
                scripts.items.first { $0.contains("reload metadata v") }
            })
            #expect(writeScript.contains("\"fixture-document\" & (character id 9)"))
        } else {
            await #expect(throws: CaptureOneBridgeError.self) {
                try await bridge.reloadMetadata(sessionId: "s1")
            }
            #expect(ack.lock.withLock { ack.items }.isEmpty)
            #expect(!scripts.lock.withLock { scripts.items }.contains { $0.contains("reload metadata v") })
        }
    }

    @Test("Report changed collection or variant membership without acknowledging the delivery",
          arguments: ["context", "variants"])
    func membershipChangesStopAcknowledgement(reason: String) async {
        let scripts = LockedBox(ScriptLog())
        let ack = LockedBox(ScriptLog())
        let bridge = makeBridge(
            scripts: scripts, ack: ack, written: { _ in ["/shoot/p1.cr2"] },
            reply: { _ in "ERROR\t" + reason })
        await #expect(throws: CaptureOneBridgeError.self) {
            try await bridge.reloadMetadata(sessionId: "s1")
        }
        let script = scripts.lock.withLock { scripts.items.last ?? "" }
        #expect(script.contains("every document whose id is documentID"))
        #expect(script.contains("filters of activeDocument"))
        #expect(script.contains("if actualIDs does not contain (contents of expectedID)"))
        #expect(script.contains("id of targetVariant"))
        #expect(ack.lock.withLock { ack.items }.isEmpty)
    }

    @Test("Unframed or incomplete Capture One receipts are rejected",
          arguments: ["1\n", "RELOAD\t\t/fixture\tcollection\n1\nEND", "RELOAD\tdoc\t/fixture\tcollection\n1"])
    func rejectsUnscopedReports(report: String) {
        #expect(throws: CaptureOneBridgeError.self) {
            try CaptureOneBridge.parseDeliveredReloadReport(report, expected: 1)
        }
    }
}

// MARK: - primary variant 回退（三个读取脚本）

@Suite("C1BridgeWave4b 选中读取回退")
struct C1BridgeWave4bSelectionFallbackTests {
    @Test("三段读取脚本都允许受控回退 primary variant（受控 ≠ 整体吞错）")
    func readScriptsFallBackToPrimaryVariant() {
        let scripts = [
            CaptureOneBridge.selectedVariantsScript(appName: "Capture One"),
            CaptureOneBridge.reloadMetadataScript(appName: "Capture One"),
            CaptureOneBridge.selectedVariantJudgementsScript(appName: "Capture One"),
        ]
        for script in scripts {
            #expect(script.contains("primary variant"))
            #expect(script.contains("on error"))
            #expect(!script.contains("on error return"))
        }
        // 空选中不是错误：fallback 只在 on error 分支（空列表仍按空处理）。
        let readScript = CaptureOneBridge.selectedVariantsScript(appName: "Capture One")
        #expect(readScript.contains("set selectedVariantsList to {}"))
    }

    @Test("G3 畸形行计数进快照（不再静默丢弃）")
    func malformedLinesAreCounted() async throws {
        let bridge = CaptureOneBridge(reloadSettleDelay: .zero, appleScriptRunner: { script in
            if script.contains("System Events") { return "Capture One" }
            return "P/no-such-file.cr2\tR3\tT0\tK1\nBROKEN\n"
        })
        let snapshot = try await bridge.selectedVariantSnapshot()
        #expect(snapshot.malformedLines == 1)
        #expect(snapshot.paths.isEmpty)
    }
}

// MARK: - R12：在 C1 中显示 = 替换选中（select 前先 deselect）

/// Wave5（2026-11-11，Batch1 C1 写回正确性）R12 回归。
///
/// C1 的 select 是"加入当前集选中"（sdef:1956 "Add one or more variants to the current
/// collection's selection"），旧脚本只加不减 → UI 提示"已在 C1 中显示 N 张"与 C1
/// 实际选中（旧选中 + N）不符。sdef:1967 有配对的 deselect（直接参数同样是 document、
/// variants 是具名参数），因此 select 前必须先清掉当前选中。
@Suite("C1BridgeWave4b 在 C1 中选中（R12 deselect-first）")
struct C1BridgeWave4bDeselectFirstTests {
    @Test("select 脚本：先 deselect 当前选中，再 select（顺序固定）")
    func deselectsBeforeSelect() throws {
        let script = CaptureOneBridge.selectVariantsScript(
            appName: "Capture One", paths: ["/shoot/a.cr2", "/shoot/b.cr2"])
        // 当前选中经 application 级 selected variants 读出（与读取脚本同一对象归属）。
        #expect(script.contains("set previousSelection to selected variants"))
        #expect(script.contains("deselect targetDoc variants previousSelection"))
        #expect(script.contains("select targetDoc variants variantsToSelect"))
        let deselect = try #require(script.range(of: "deselect targetDoc variants previousSelection"))
        let select = try #require(script.range(of: "select targetDoc variants variantsToSelect"))
        #expect(deselect.lowerBound < select.lowerBound, "deselect 必须在 select 之前执行")
    }

    @Test("deselect 失败是受控降级：包在 try 里，不让整次「显示」变成脚本失败")
    func deselectFailureIsControlled() throws {
        let script = CaptureOneBridge.selectVariantsScript(
            appName: "Capture One", paths: ["/shoot/a.cr2"])
        // 清选中失败不能让 selectVariants 抛 C1_SCRIPT_FAILED（那会落到 open -a 导入）。
        let guardRange = try #require(
            script.range(of: "if (count of previousSelection) > 0 then"))
        let deselectRange = try #require(
            script.range(of: "deselect targetDoc variants previousSelection"))
        let tryRange = try #require(script.range(
            of: "try", range: guardRange.upperBound..<script.endIndex))
        #expect(tryRange.lowerBound < deselectRange.lowerBound)
        // 空选中/读不到选中时也走同一条受控路径（空列表按空处理，不报错）。
        #expect(script.contains("set previousSelection to {}"))
    }
}


// MARK: - Wave5 / R1+R3：写回报告 → UI 提示（多变体 / 不在当前集合）

/// Wave5：报告字段 consumed by UI —— 多变体与「不在当前集合」必须是两句不同的可执行提示。
/// 桥用固定报告替身：本套件只测报告 → UI 文案的映射，不碰脚本。
private struct Wave5ReportBridge: CaptureOneBridging {
    let report: C1VariantWritebackReport
    func selectedPhotoPaths() async throws -> [String] { [] }
    func reloadMetadata(sessionId: String) async throws {}
    func checkHealth() async -> Result<String, CaptureOneBridgeError> { .success("fake") }
    func preflight() async -> C1PreflightStatus {
        C1PreflightStatus(
            reachable: true, appRunning: true, automationAuthorized: true,
            documentOpen: true, timedOut: false, appName: "Capture One")
    }
    nonisolated static func documentProbeScript(appName: String) -> String { "wave5:" + appName }
    func writeVariantJudgements(
        sessionId: String?,
        items: [C1VariantWritebackItem]
    ) async throws -> C1VariantWritebackReport { report }
}

@MainActor
private func makeWave5CullingVM(bridge: Wave5ReportBridge) -> CullingViewModel {
    CullingViewModel(
        sessionId: "s1",
        culling: B8CullingAPIStub(),
        navigation: B8NavigationAPIStub(),
        metadata: B6bMetadataAPIStub(),
        jobs: B5bJobAPIStub(),
        quality: B5bQualityAPIStub(),
        captureOne: bridge)
}

@Suite("C1BridgeWave5 写回报告 → UI 提示（R1/R3）")
@MainActor
struct C1BridgeWave5WritebackNoticeTests {
    @Test("R1：多变体未写回 → 明说「回 C1 选变体重试或写回 XMP」，且不谎报全成功")
    func multiVariantNotice() async {
        let bridge = Wave5ReportBridge(report: C1VariantWritebackReport(
            written: 1, skippedMultiVariant: ["/shoot/b.cr2"]))
        let vm = makeWave5CullingVM(bridge: bridge)
        vm.page = b8CullingPage([b8CullingAsset("a"), b8CullingAsset("b")])
        vm.selectedPhotoIds = ["a", "b"]
        await vm.writeVariantJudgementsToCaptureOne()
        // 可执行提示落在 errorMessage（notice 只报计数）。
        #expect(vm.errorMessage?.code.contains("多变体未写回") == true)
        #expect(vm.errorMessage?.params == ["1"])
        guard case .text(let text)? = vm.notice?.payload else {
            Issue.record("期望文本 notice，实际 \(String(describing: vm.notice))")
            return
        }
        // 计数顺序：written / skippedMultiVariant / notFound / skipped。
        #expect(text.params == ["1", "1", "0", "0"])
        #expect(text.key.contains("多变体未写回"))
    }

    @Test("R3：notFound → 明说「C1 当前集合未包含这些照片」")
    func notFoundNotice() async {
        let bridge = Wave5ReportBridge(report: C1VariantWritebackReport(
            written: 0, notFound: ["/shoot/a.cr2"]))
        let vm = makeWave5CullingVM(bridge: bridge)
        vm.page = b8CullingPage([b8CullingAsset("a")])
        vm.selectedPhotoIds = ["a"]
        await vm.writeVariantJudgementsToCaptureOne()
        #expect(vm.errorMessage?.code.contains("C1 当前集合未包含这些照片") == true)
    }
}

// MARK: - latestScanJob 稳定选择

private func wave4bJob(
    id: String,
    updatedAt: String,
    status: AnalysisJobStatus = .running,
    sessionId: String = "s1",
    type: AnalysisJobType = .metadataScan
) -> AnalysisJobData {
    AnalysisJobData(
        id: id,
        type: type,
        scopeType: "session",
        scopeId: sessionId,
        dedupeKey: "\(type.rawValue):\(sessionId)",
        status: status,
        priority: 0,
        progressCurrent: 0,
        progressTotal: 0,
        progressMessage: "",
        inputFingerprint: "",
        modelId: "",
        modelVersion: "",
        checkpoint: [:],
        attemptCount: 0,
        leaseOwner: "",
        heartbeatAt: "",
        errorCode: "",
        errorMessage: "",
        createdAt: updatedAt,
        startedAt: "",
        finishedAt: "",
        updatedAt: updatedAt)
}

@Suite("C1BridgeWave4b scan job 稳定选择")
struct C1BridgeWave4bScanJobOrderingTests {
    @Test("同毫秒并列用 id 做稳定 tie-break；过滤其它会话/类型")
    func picksDeterministically() {
        let sameTime = "2026-11-11T08:00:00.000Z"
        let jobs = [
            wave4bJob(id: "job-a", updatedAt: sameTime, status: .running),
            wave4bJob(id: "job-b", updatedAt: sameTime, status: .succeeded),
            wave4bJob(id: "job-c", updatedAt: "2026-11-11T07:00:00.000Z", status: .failed),
            wave4bJob(id: "job-x", updatedAt: "2026-11-11T09:00:00.000Z", sessionId: "other"),
            wave4bJob(id: "job-y", updatedAt: "2026-11-11T09:00:00.000Z", type: .thumbnailBuild),
        ]
        #expect(C1ScanJobSelection.latestScanStatus(jobs: jobs, sessionId: "s1")
            == AnalysisJobStatus.succeeded.rawValue)
        #expect(C1ScanJobSelection.latestScanStatus(jobs: [], sessionId: "s1") == nil)
        #expect(C1ScanJobSelection.latestScanStatus(
            jobs: [wave4bJob(id: "only", updatedAt: sameTime)],
            sessionId: "missing") == nil)
    }
}

// MARK: - Hot Folder / 安装判定

@Suite("C1BridgeWave4b Hot Folder 安装判定")
struct C1BridgeWave4bInstalledTests {
    @Test("c1Installed 走注入接缝；协议默认 false（未接线不显示 C1 专属提示）")
    func installedFlag() {
        #expect(CaptureOneBridge(isC1Installed: { true }).c1Installed)
        #expect(!CaptureOneBridge(isC1Installed: { false }).c1Installed)
        #expect(!Wave4bStubBridge().c1Installed)
    }
}

private struct Wave4bStubBridge: CaptureOneBridging {
    func selectedPhotoPaths() async throws -> [String] { [] }
    func reloadMetadata(sessionId: String) async throws {}
    func checkHealth() async -> Result<String, CaptureOneBridgeError> { .success("stub") }
    func preflight() async -> C1PreflightStatus {
        C1PreflightStatus(
            reachable: false, appRunning: false, automationAuthorized: false,
            documentOpen: false, timedOut: false)
    }
    nonisolated static func documentProbeScript(appName: String) -> String { "stub:" + appName }
}

// MARK: - MetadataSyncBar：待重载判定 + 动作注入

@Suite("C1BridgeWave4b MetadataSyncBar")
@MainActor
struct C1BridgeWave4bMetadataSyncBarTests {
    @Test("C1 重载与确认分步完成，无 C1 的会话直接确认")
    func reloadAndConfirmationAreExclusive() {
        var delivery = MetadataDeliveryState(written: 2, requiresReloadAck: true)
        let waiting = MetadataSyncControls(delivery)
        #expect(waiting.needsReload && !waiting.canConfirm)
        #expect(!waiting.canFinalize && !waiting.canClean)
        delivery.requiresReloadAck = false
        let ready = MetadataSyncControls(delivery)
        #expect(!ready.needsReload && ready.canConfirm)
        #expect(!ready.canFinalize && !ready.canClean)
        delivery.written = 0
        delivery.synced = 2
        let synced = MetadataSyncControls(delivery)
        #expect(!synced.needsReload && !synced.canConfirm)
        #expect(synced.canFinalize && synced.canClean)
    }

    @Test("未完成的写入阻止确认，已确认记录仍可按门禁独立清理")
    func blockedAndMixedBatches() {
        for delivery in [
            MetadataDeliveryState(pending: 1, written: 1),
            MetadataDeliveryState(written: 1, failed: 1),
            MetadataDeliveryState(written: 1, conflict: 1),
            MetadataDeliveryState(requiresReloadAck: true)
        ] {
            let controls = MetadataSyncControls(delivery)
            #expect(!controls.needsReload && !controls.canConfirm)
            #expect(!controls.canFinalize && !controls.canClean)
        }
        let mixed = MetadataSyncControls(MetadataDeliveryState(
            written: 1, synced: 1, requiresReloadAck: true))
        #expect(mixed.needsReload && !mixed.canConfirm)
        #expect(!mixed.canFinalize && mixed.canClean)
    }

    @Test("删除前拒绝相同数量的新交付或新修订，结束同步仍需重载回执")
    func removalScopeCannotChangeWhilePresented() {
        let batch = DeliveryBatch(sessionId: "s1", target: .folder, requiresReload: false, revisions: [1: 7])
        let state = MetadataDeliveryState(synced: 1, rows: [
            MetadataDeliveryRow(xmpPath: "a.xmp", status: "synced", modules: ["metadata"], updatedAt: "t1")
        ], batch: batch)
        let cleanup = MetadataRemovalRequest(action: .cleanup, snapshot: state)
        let finalize = MetadataRemovalRequest(action: .finalize, snapshot: state)
        #expect(cleanup.isCurrent(state) && finalize.isCurrent(state))
        var latest = state
        latest.batch = DeliveryBatch(sessionId: "s1", target: .folder, requiresReload: false, revisions: [1: 8])
        #expect(!cleanup.isCurrent(latest) && !finalize.isCurrent(latest))
        latest = state
        latest.requiresReloadAck = true
        #expect(!finalize.isCurrent(latest))
        latest.rows[0].updatedAt = "t2"
        #expect(!cleanup.isCurrent(latest))
        latest = state
        latest.rows[0].xmpPath = "b.xmp"
        #expect(!cleanup.isCurrent(latest) && !finalize.isCurrent(latest))
    }

    @Test("迟到的读取失效，命令互斥，期间收到的刷新合并为一次")
    func refreshOrderingAndCommandExclusion() throws {
        var requests = MetadataSyncRequests()
        let firstRead = requests.beginRead()
        let secondRead = requests.beginRead()
        let first = try #require(firstRead)
        let second = try #require(secondRead)
        #expect(!requests.accepts(first) && requests.accepts(second))
        let started = requests.beginAction()
        let overlapped = requests.beginAction()
        #expect(started && !overlapped)
        #expect(!requests.accepts(second))
        let queued = [requests.beginRead(), requests.beginRead()]
        #expect(queued == [nil, nil])
        let shouldRefresh = requests.endAction()
        #expect(shouldRefresh)
        let nextStarted = requests.beginAction()
        let nextRefresh = requests.endAction()
        #expect(nextStarted && !nextRefresh)
        #expect(!requests.isBusy)
    }

    @Test("C1 动作注入后无环境工作区也可用；未注入时不可用")
    func injectedActionsWorkWithoutWorkspace() {
        let actions = MetadataSyncBarC1Actions(
            reload: { _ in },
            acknowledgeManualLoad: { _ in },
            setTarget: { _ in })
        let bar = MetadataSyncBar(
            sessionId: "s1", api: B6bMetadataAPIStub(), c1Actions: actions)
        #expect(bar.c1ActionsAvailable)
        let envOnly = MetadataSyncBar(sessionId: "s1", api: B6bMetadataAPIStub())
        #expect(!envOnly.c1ActionsAvailable)
    }
}

// MARK: - Wave5 batch6 / R6 + G11：淘汰红标文案与 C1 调整徽标（纯映射）

@Suite("C1BridgeWave6 红标结果 → UI 呈现（R6）")
struct C1BridgeWave6PresentationTests {
    @Test("报告 → 结果：全成功 / 部分 / 空 / 未接线")
    func mapsReports() {
        #expect(C1RejectedColorTagOutcome(
            report: C1VariantWritebackReport(written: 3)) == .written(3))
        #expect(C1RejectedColorTagOutcome(
            report: C1VariantWritebackReport()) == .nothing)
        #expect(C1RejectedColorTagOutcome(
            report: C1VariantWritebackReport(
                written: 2, notFound: ["/a.cr2"],
                skipped: 1, skippedMultiVariant: ["/b.cr2"]))
            == .partial(written: 2, notFound: 1, multiVariant: 1, overLimit: 1))
        #expect(C1RejectedColorTagOutcome(
            report: .unsupported("rejected color tag not wired"))
            == .unsupported("rejected color tag not wired"))
        // 只有 notFound / 只有多变体 都是"部分"，不能报成功。
        #expect(C1RejectedColorTagOutcome(
            report: C1VariantWritebackReport(notFound: ["/a.cr2"]))
            == .partial(written: 0, notFound: 1, multiVariant: 0, overLimit: 0))
        #expect(C1RejectedColorTagOutcome(
            report: C1VariantWritebackReport(skippedMultiVariant: ["/a.cr2"]))
            == .partial(written: 0, notFound: 0, multiVariant: 1, overLimit: 0))
    }

    @Test("成功只发 notice（不误报错误）；部分成功给可执行 errorKey + 四个计数参数")
    func presentationBranches() {
        let success = C1RejectedColorTagPresentation.make(.written(4))
        #expect(success.errorKey == nil)
        #expect(success.noticeKey == C1RejectedColorTagCopy.successTemplate)
        #expect(success.noticeParams == ["4"])

        let partial = C1RejectedColorTagPresentation.make(
            .partial(written: 2, notFound: 1, multiVariant: 3, overLimit: 0))
        #expect(partial.noticeKey == nil)
        #expect(partial.errorKey == C1RejectedColorTagCopy.partialTemplate)
        #expect(partial.errorParams == ["2", "1", "3", "0"])

        let unsupported = C1RejectedColorTagPresentation.make(.unsupported("not wired"))
        #expect(unsupported.errorKey == C1RejectedColorTagCopy.unsupportedTemplate)
        #expect(unsupported.errorParams == ["not wired"])
        // 未接线必须给可执行下一步（手动在 C1 标红），不能只说"失败"。
        #expect(C1RejectedColorTagCopy.unsupportedTemplate.contains("手动"))

        #expect(C1RejectedColorTagPresentation.make(.nothing).errorKey
            == C1RejectedColorTagCopy.nothing)
    }

    @Test("确认文案：标题带张数、正文写明覆盖色标且不写星级/关键词/pick")
    func confirmationCopy() {
        #expect(C1RejectedColorTagCopy.menuTitle.contains("红标"))
        #expect(C1RejectedColorTagCopy.menuTitle.contains("覆盖"))
        #expect(C1RejectedColorTagCopy.confirmTitleTemplate.contains("%lld"))
        #expect(C1RejectedColorTagCopy.confirmTitleTemplate.contains("红标"))
        // 覆盖语义 + 不写什么：确认弹窗必须让用户看懂影响面。
        #expect(C1RejectedColorTagCopy.confirmMessage.contains("覆盖"))
        #expect(C1RejectedColorTagCopy.confirmMessage.contains("不写"))
        #expect(C1RejectedColorTagCopy.confirmMessage.contains("variant"))
        #expect(C1RejectedColorTagCopy.emptyHint.contains("没有淘汰"))
        #expect(!C1RejectedColorTagCopy.confirmAction.isEmpty)
        // 成功/部分文案都带计数占位（渲染期插值）。
        #expect(C1RejectedColorTagCopy.successTemplate.contains("%lld"))
        #expect(C1RejectedColorTagCopy.partialTemplate.contains("%lld"))
    }
}

@Suite("C1BridgeWave6 C1 调整徽标（G11）")
struct C1BridgeWave6AdjustmentBadgeTests {
    private func adjustmentHint(
        hasAdjustments: Bool,
        names: [String]
    ) -> C1AdjustmentHint {
        C1AdjustmentHint(
            photoPath: "/shoot/a.cr2",
            xmpPath: "/shoot/a.xmp",
            hasAdjustments: hasAdjustments,
            angle: nil,
            cropRect: nil,
            attributeNames: names)
    }

    @Test("没有调整 / 未接线 / 读不到 → 不显示徽标（nil）")
    func hiddenWithoutAdjustments() {
        #expect(C1AdjustmentBadge(hint: nil) == nil)
        #expect(C1AdjustmentBadge(hint: C1AdjustmentHint.none(photoPath: "/shoot/a.cr2")) == nil)
        #expect(C1AdjustmentBadge(
            hint: adjustmentHint(hasAdjustments: false, names: ["Exposure2012"])) == nil)
    }

    @Test("有调整 → 显示并带属性计数（空列表也按 1 项，不显示 0 项）")
    func visibleWithAdjustments() {
        let badge = C1AdjustmentBadge(
            hint: adjustmentHint(
                hasAdjustments: true, names: ["Exposure2012", "CropTop", "Angle"]))
        #expect(badge?.attributeCount == 3)
        let emptyNames = C1AdjustmentBadge(
            hint: adjustmentHint(hasAdjustments: true, names: []))
        #expect(emptyNames?.attributeCount == 1)
        // hover 文案说明"预览是 ImageIO 渲染"且带计数占位。
        #expect(C1RejectedColorTagCopy.badgeHelpTemplate.contains("ImageIO"))
        #expect(C1RejectedColorTagCopy.badgeHelpTemplate.contains("%lld"))
        #expect(C1RejectedColorTagCopy.badgeLabel.contains("C1"))
        #expect(C1RejectedColorTagCopy.inspectorDetailTemplate.contains("%@"))
    }
}

// MARK: - Wave5 batch7（A2/R5）：Dashboard 新建工作区（C1）走统一 C1 入口

private func wave7SessionData(id: String, name: String, source: String) -> SessionData {
    SessionData(
        id: id, name: name, status: .photosLoaded, photoCount: 2,
        analysisStatus: .idle, writebackStatus: .idle,
        importSource: source, sourcePath: "",
        failedWritebackCount: 0, truncatedImport: false,
        createdAt: "2026-01-01T00:00:00.000Z", updatedAt: "2026-01-01T00:00:00.000Z")
}

/// Wave7：DashboardDataProvider 替身（记录建库入参；轮询走空结果）。
private final class Wave7DashboardProvider: DashboardDataProvider, @unchecked Sendable {
    struct Created: Equatable {
        let name: String
        let source: String
        let filepaths: [String]
    }
    var created: [Created] = []
    var nextOutcome: CreateSessionOutcome?

    func listSessions() async throws -> [SessionData] { [] }

    func createSession(name: String, source: String, sourcePath: String) async throws -> SessionData {
        wave7SessionData(id: "s-local", name: name, source: source)
    }

    func createSessionFromFiles(
        name: String, source: String, filepaths: [String]
    ) async throws -> CreateSessionOutcome {
        created.append(.init(name: name, source: source, filepaths: filepaths))
        return nextOutcome ?? CreateSessionOutcome(
            session: wave7SessionData(id: "s-c1", name: name, source: source),
            failedFiles: [], added: filepaths.count)
    }

    func deleteSession(_ sessionId: String, confirmed: Bool) async throws {}
    func workspaceStatus(sessionId: String) async throws -> WorkspaceStatus? { nil }
    func listJobs(includeCheckpoint: Bool) async throws -> [AnalysisJobData] { [] }
    func cancelJob(_ jobId: String) async throws -> Bool { false }
    func retryJob(_ jobId: String) async throws -> Bool { false }
    func clearCompletedJobs(includeFailed: Bool) async throws -> Int { 0 }
}

/// Wave7：C1 桥替身（Dashboard C1 分支只需要 preflight + selectedPhotoPaths）。
private struct Wave7CaptureOneBridge: CaptureOneBridging {
    let paths: [String]
    func selectedPhotoPaths() async throws -> [String] { paths }
    func reloadMetadata(sessionId: String) async throws {}
    func checkHealth() async -> Result<String, CaptureOneBridgeError> { .success("fake") }
    func preflight() async -> C1PreflightStatus {
        C1PreflightStatus(
            reachable: true, appRunning: true, automationAuthorized: true,
            documentOpen: true, timedOut: false, appName: "Capture One")
    }
    nonisolated static func documentProbeScript(appName: String) -> String { "wave7:" + appName }
}

// 本套件读写进程级 C1DashboardImportBridge 静态注入；串行避免用例互清。
@Suite("C1BridgeWave7 Dashboard C1 建库统一入口（A2/R5）", .serialized)
@MainActor
struct C1DashboardCaptureOneEntryTests {
    private func makePhoto() throws -> URL {
        let url = testTempRoot()
            .appendingPathComponent("wave7-dash-\(UUID().uuidString).jpg")
        try Data("jpeg-fixture".utf8).write(to: url)
        return url
    }

    @Test("有宿主桥：走统一 C1 入口（判断/来源标/命名），不再 provider 直连")
    func usesUnifiedEntryWhenWired() async throws {
        defer {
            C1DashboardImportBridge.createSessionFromSelection = nil
            C1DashboardImportBridge.defaultCaptureOneName = nil
        }
        let photo = try makePhoto()
        defer { try? FileManager.default.removeItem(at: photo) }
        final class Box: @unchecked Sendable {
            var captured: (name: String, paths: [String])?
        }
        let box = Box()
        let session = wave7SessionData(id: "s-unified", name: "自定义", source: "capture-one")
        C1DashboardImportBridge.createSessionFromSelection = { name, paths, _ in
            box.captured = (name, paths)
            return CreateSessionOutcome(session: session, failedFiles: [], added: paths.count)
        }
        C1DashboardImportBridge.defaultCaptureOneName = { _ in "C1 导入 11/16 12:00" }
        let provider = Wave7DashboardProvider()
        let vm = DashboardViewModel(provider: provider)
        vm.captureOne = Wave7CaptureOneBridge(paths: [photo.path])

        let created = await vm.createSessionFromCaptureOne(
            name: "自定义", with: L10n(language: .zhCN))

        #expect(created?.id == "s-unified")
        #expect(box.captured?.name == "自定义")
        #expect(box.captured?.paths == normalizeImportFilepaths([photo.path]))
        #expect(provider.created.isEmpty, "有宿主桥时不得再直连 provider（会丢判断数据）")
    }

    @Test("未接线（单测/预览）：回退 provider 直连，导入照常且来源标仍是 capture-one")
    func fallsBackToProviderWhenUnwired() async throws {
        C1DashboardImportBridge.createSessionFromSelection = nil
        C1DashboardImportBridge.defaultCaptureOneName = nil
        let photo = try makePhoto()
        defer { try? FileManager.default.removeItem(at: photo) }
        let provider = Wave7DashboardProvider()
        let vm = DashboardViewModel(provider: provider)
        vm.captureOne = Wave7CaptureOneBridge(paths: [photo.path])

        let created = await vm.createSessionFromCaptureOne(
            name: "", with: L10n(language: .zhCN))

        #expect(created?.importSource == "capture-one")
        #expect(provider.created.count == 1)
        #expect(provider.created.first?.source == "capture-one")
        #expect(provider.created.first?.filepaths == normalizeImportFilepaths([photo.path]))
    }
}
