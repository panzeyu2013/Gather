// desktop/native/gather-app/Tests/GatherAppTests/Support/StubCullingAPI.swift
// Cut 1 / B8.1a 测试共享：CullingAPI / NavigationAPI 的类型化替身。
//
// 与 StubAPIs.swift（B5b）、StubExportMetadataAPIs.swift（B6b）同款结构：
// final class + LockedBox（@unchecked Sendable），方法可在任意隔离域调用；
// 记录每个类型化入参供断言，可注入错误或控制放行时机。Culling/Face/Similarity 相关
// 测试不再以字符串命令 + JSONValue 为骨架。
//
// 命名带 B8 前缀：CullingViewModelAPITests / APIFaceUITests / APISimilarityUITests
// 已有同名 private 替身，模块级同名会触发 invalid redeclaration。

import Foundation
import GatherProtocol
import GatherTestSupport

// MARK: - 摘要/实体夹具

func b8SyncSummary(
    sessionId: String = "s1",
    pending: Int = 0,
    writing: Int = 0,
    written: Int = 0,
    failed: Int = 0,
    conflict: Int = 0,
    synced: Int = 0,
    items: [MetadataSyncItem] = []
) -> MetadataSyncSummary {
    MetadataSyncSummary(
        sessionId: sessionId, pending: pending, writing: writing, written: written,
        failed: failed, conflict: conflict, synced: synced, items: items
    )
}

func b8CullingPhoto(_ id: String, sessionId: String = "s1") -> PhotoData {
    PhotoData(
        id: id,
        sessionId: sessionId,
        filepath: "/shoot/\(id).jpg",
        filename: "\(id).jpg",
        checksum: "",
        hasExistingXmp: false,
        faceCount: 0,
        width: 100,
        height: 100,
        metadata: [:],
        result: [:],
        status: "ready",
        createdAt: "2026-01-01T00:00:00.000Z",
        updatedAt: "2026-01-01T00:00:00.000Z"
    )
}

func b8CullingState(
    _ id: String,
    revision: Int = 1,
    pickState: PickState = .unreviewed,
    rating: Double = 0,
    colorLabel: CaptureOneColorLabel = .none
) -> AssetCullingState {
    AssetCullingState(
        photoId: id,
        pickState: pickState,
        rating: rating,
        colorLabel: colorLabel,
        source: .manual,
        revision: revision,
        updatedAt: "2026-01-01T00:00:00.000Z"
    )
}

func b8CullingAsset(
    _ id: String,
    revision: Int = 1,
    pickState: PickState = .unreviewed,
    sessionId: String = "s1",
    keywords: [String] = [],
    people: [String] = [],
    qualityScore: Double? = nil
) -> CullingAsset {
    CullingAsset(
        photo: b8CullingPhoto(id, sessionId: sessionId),
        state: b8CullingState(id, revision: revision, pickState: pickState),
        xmpPath: "/shoot/\(id).xmp",
        syncStatus: .clean,
        people: people,
        keywords: keywords,
        linkedVariantCount: 1,
        faceBboxes: [],
        quality: qualityScore.map {
            CullingQuality(status: .succeeded, score: $0, sharpness: $0, exposure: $0, warnings: [])
        }
    )
}

func b8CullingPage(_ assets: [CullingAsset]) -> CullingPage {
    CullingPage(assets: assets, total: assets.count)
}

func b8CullingGroup(
    groupId: String = "g1",
    photoIds: [String] = ["p1", "p2"]
) -> CullingGroup {
    CullingGroup(
        groupId: groupId,
        groupIndex: 0,
        images: photoIds.map {
            CullingImage(
                photoId: $0,
                filepath: "/shoot/\($0).jpg",
                filename: "\($0).jpg",
                decision: .pending
            )
        },
        keepCount: 0,
        rejectCount: 0,
        pendingCount: photoIds.count
    )
}

// MARK: - CullingAPI

struct B8CullingState {
    var pageResult = CullingPage(assets: [], total: 0)
    var historyResult: [CullingHistoryOperation] = []
    var applyHistoryResults: [CullingUpdateResult] = []
    var updateResult = CullingUpdateResult(states: [], xmpPath: "", syncStatus: .clean)
    var batchUpdateResults: [CullingUpdateResult] = []
    var decideGroupResults: [CullingUpdateResult] = []
    var groupsResult: [CullingGroup] = []
    var summaryResult = CullingSummary(
        totalGroups: 0, totalPhotos: 0, kept: 0, rejected: 0, pending: 0, rated: 0, labeled: 0
    )
    var syncStatusResult = CullingSyncStatus(summary: b8SyncSummary())
    var resetResult = true
    var writebackResult = WritebackResult(
        totalAffected: 0, written: 0, failed: 0, skipped: 0, errors: [], failedItems: [], report: ""
    )
    var flushSummary = b8SyncSummary()
    var retrySyncSummary = b8SyncSummary()
    var retryFailedResult = WritebackResult(
        totalAffected: 0, written: 0, failed: 0, skipped: 0, errors: [], failedItems: [], report: ""
    )
    var cleanupResult = CleanupResult(deletedCount: 0, errors: [])
    var finalizeSummary = b8SyncSummary(synced: 1)
    var confirmSyncResult = true

    var triageSummaryResult: TriageSummary?
    var triageGenerateError: (any Error)?
    var triageGenerateInputs: [TriageGenerateInput] = []
    var applyTriageResult = TriageApplyResult()
    var applyTriageError: (any Error)?
    var modelReviewResult: ModelReviewResult?
    var clientSelectionResult = ClientSelectionImportResult(picked: 0, applied: 0, skipped: 0)
    var applyTriageInputs: [Confirmed<TriageApplyInput>] = []

    var pageError: (any Error)?
    var historyError: (any Error)?
    var applyHistoryError: (any Error)?
    var updateError: (any Error)?
    var batchUpdateError: (any Error)?
    var decideGroupError: (any Error)?
    var groupsError: (any Error)?
    var summaryError: (any Error)?
    var selectionError: (any Error)?
    var selectionResult = CullingSelectionIds(ids: [])
    /// nil = 回显请求里的 photoIds（旧行为）。
    var moveRejectedResult: CullingMoveRejectedResult?

    var syncStatusError: (any Error)?
    var resetError: (any Error)?
    var writebackError: (any Error)?
    var flushError: (any Error)?
    var retrySyncError: (any Error)?
    var retryFailedError: (any Error)?
    var cleanupError: (any Error)?
    var finalizeError: (any Error)?
    var confirmSyncError: (any Error)?
    /// Wave1 / G2：手动 reload ack 的调用记录与可注入错误。
    /// Wave1 / G2：手动 reload ack 的调用记录。
    var acknowledgeManualReloadCalls: [String] = []
    var deliveryActions: [DeliveryBatch.Action] = []
    var acknowledgeManualReloadError: (any Error)?
    /// 请求在锁内记录入参并快照结果，锁外等待测试放行。
    var pageGate: AsyncGate?
    var selectionGate: AsyncGate?
    var batchFailureOnCall: Int?
    /// 模拟挑片决定联动同一逻辑资产的所有文件。nil 保留自定义返回值。
    var pickVariants: [String: [String]]?
    var updateGate: AsyncGate?
    var batchUpdateGate: AsyncGate?
    var syncStatusGate: AsyncGate?

    var pageQueries: [CullingPageQuery] = []
    var historyQueries: [CullingHistoryQuery] = []
    var applyHistoryInputs: [CullingApplyHistoryInput] = []
    var updateInputs: [CullingUpdateInput] = []
    var batchUpdateInputs: [CullingBatchUpdateInput] = []
    var decideGroupInputs: [CullingDecideGroupInput] = []
    var groupCalls: [String] = []
    var summaryCalls: [String] = []
    var selectionQueries: [CullingSelectionQuery] = []
    var moveRejectedInputs: [Confirmed<CullingMoveRejectedInput>] = []
    var syncStatusCalls: [String] = []
    var resetInputs: [Confirmed<CullingResetInput>] = []
    var writebackInputs: [Confirmed<CullingWritebackInput>] = []
    var flushCalls: [String] = []
    var retrySyncCalls: [String] = []
    var retryFailedInputs: [Confirmed<SessionReference>] = []
    var cleanupInputs: [Confirmed<SessionReference>] = []
    var finalizeInputs: [Confirmed<SessionReference>] = []
    var confirmSyncCalls: [String] = []
}

/// 可配置 CullingAPI：默认空页/零摘要/空历史；记录全部类型化入参。
@dynamicMemberLookup
final class B8CullingAPIStub: CullingAPI, @unchecked Sendable {
    private let box = LockedBox(B8CullingState())

    /// 状态字段经 LockedBox 动态转发：与逐属性访问器同一把锁、同一份状态；
    /// 测试侧原有的赋值（记录数组/错误注入）语义不变。
    subscript<T>(dynamicMember keyPath: WritableKeyPath<B8CullingState, T>) -> T {
        get { box.lock.withLock { box[dynamicMember: keyPath] } }
        set { box.lock.withLock { box[dynamicMember: keyPath] = newValue } }
    }

    func page(_ query: CullingPageQuery) async throws -> CullingPage {
        let (error, result, gate): ((any Error)?, CullingPage, AsyncGate?) = box.lock.withLock {
            box.pageQueries.append(query)
            return (box.pageError, box.pageResult, box.pageGate)
        }
        await gate?.wait()
        if let error { throw error }
        return result
    }

    func history(_ query: CullingHistoryQuery) async throws -> [CullingHistoryOperation] {
        let (error, result): ((any Error)?, [CullingHistoryOperation]) = box.lock.withLock {
            box.historyQueries.append(query)
            return (box.historyError, box.historyResult)
        }
        if let error { throw error }
        return result
    }

    func applyHistory(_ input: CullingApplyHistoryInput) async throws -> [CullingUpdateResult] {
        let (error, result): ((any Error)?, [CullingUpdateResult]) = box.lock.withLock {
            box.applyHistoryInputs.append(input)
            return (box.applyHistoryError, box.applyHistoryResults)
        }
        if let error { throw error }
        return result
    }

    func update(_ input: CullingUpdateInput) async throws -> CullingUpdateResult {
        let (error, result, gate): ((any Error)?, CullingUpdateResult, AsyncGate?) = box.lock.withLock {
            box.updateInputs.append(input)
            return (box.updateError, box.updateResult, box.updateGate)
        }
        await gate?.wait()
        if let error { throw error }
        return result
    }

    func batchUpdate(_ input: CullingBatchUpdateInput) async throws -> [CullingUpdateResult] {
        let (error, result): ((any Error)?, [CullingUpdateResult]) = box.lock.withLock {
            box.batchUpdateInputs.append(input)
            let shouldFail = box.batchFailureOnCall == nil || box.batchFailureOnCall == box.batchUpdateInputs.count
            if shouldFail, let error = box.batchUpdateError { return (error, []) }
            if let variants = box.pickVariants, let state = input.patch.pickState {
                let states = input.photoIds.flatMap { variants[$0] ?? [$0] }.map {
                    b8CullingState($0, revision: 2, pickState: state)
                }
                return (nil, [CullingUpdateResult(states: states, xmpPath: "", syncStatus: .clean)])
            }
            return (nil, box.batchUpdateResults)
        }
        await self.batchUpdateGate?.wait()
        if let error { throw error }
        return result
    }

    func updateSelection(
        _ input: CullingSelectionUpdateInput
    ) async throws -> CullingSelectionUpdateResult {
        return CullingSelectionUpdateResult(
            requested: input.expectedCount,
            applied: 0,
            truncated: false)
    }

    func decideGroup(_ input: CullingDecideGroupInput) async throws -> [CullingUpdateResult] {
        let (error, result): ((any Error)?, [CullingUpdateResult]) = box.lock.withLock {
            box.decideGroupInputs.append(input)
            return (box.decideGroupError, box.decideGroupResults)
        }
        if let error { throw error }
        return result
    }

    func groups(_ sessionId: String) async throws -> [CullingGroup] {
        let (error, result): ((any Error)?, [CullingGroup]) = box.lock.withLock {
            box.groupCalls.append(sessionId)
            return (box.groupsError, box.groupsResult)
        }
        if let error { throw error }
        return result
    }

    func summary(_ sessionId: String) async throws -> CullingSummary {
        let (error, result): ((any Error)?, CullingSummary) = box.lock.withLock {
            box.summaryCalls.append(sessionId)
            return (box.summaryError, box.summaryResult)
        }
        if let error { throw error }
        return result
    }

    // P1 / D：淘汰移动（stub：默认回显成功，不碰文件系统）。
    func moveRejected(_ input: Confirmed<CullingMoveRejectedInput>) async throws -> CullingMoveRejectedResult {
        let configured: CullingMoveRejectedResult? = box.lock.withLock {
            box.moveRejectedInputs.append(input)
            return box.moveRejectedResult
        }
        return configured
            ?? CullingMoveRejectedResult(moved: input.value.photoIds, newPaths: [], failed: [])
    }

    func selection(_ query: CullingSelectionQuery) async throws -> CullingSelectionIds {
        let (error, result, gate): ((any Error)?, CullingSelectionIds, AsyncGate?) = box.lock.withLock {
            box.selectionQueries.append(query)
            return (box.selectionError, box.selectionResult, box.selectionGate)
        }
        await gate?.wait()
        if let error { throw error }
        return result
    }

    func syncStatus(_ sessionId: String) async throws -> CullingSyncStatus {
        let (error, result, gate): ((any Error)?, CullingSyncStatus, AsyncGate?) = box.lock.withLock {
            box.syncStatusCalls.append(sessionId)
            return (box.syncStatusError, box.syncStatusResult, box.syncStatusGate)
        }
        await gate?.wait()
        if let error { throw error }
        return result
    }

    func reset(_ input: Confirmed<CullingResetInput>) async throws -> Bool {
        let (error, result): ((any Error)?, Bool) = box.lock.withLock {
            box.resetInputs.append(input)
            return (box.resetError, box.resetResult)
        }
        if let error { throw error }
        return result
    }

    func writeback(_ input: Confirmed<CullingWritebackInput>) async throws -> WritebackResult {
        let (error, result): ((any Error)?, WritebackResult) = box.lock.withLock {
            box.writebackInputs.append(input)
            return (box.writebackError, box.writebackResult)
        }
        if let error { throw error }
        return result
    }

    func flush(_ sessionId: String) async throws -> MetadataSyncSummary {
        let (error, result): ((any Error)?, MetadataSyncSummary) = box.lock.withLock {
            box.flushCalls.append(sessionId)
            return (box.flushError, box.flushSummary)
        }
        if let error { throw error }
        return result
    }

    func retrySync(_ sessionId: String) async throws -> MetadataSyncSummary {
        let (error, result): ((any Error)?, MetadataSyncSummary) = box.lock.withLock {
            box.retrySyncCalls.append(sessionId)
            return (box.retrySyncError, box.retrySyncSummary)
        }
        if let error { throw error }
        return result
    }

    func retryFailedWriteback(_ input: Confirmed<SessionReference>) async throws -> WritebackResult {
        let (error, result): ((any Error)?, WritebackResult) = box.lock.withLock {
            box.retryFailedInputs.append(input)
            return (box.retryFailedError, box.retryFailedResult)
        }
        if let error { throw error }
        return result
    }

    func cleanup(_ input: Confirmed<SessionReference>) async throws -> CleanupResult {
        let (error, result): ((any Error)?, CleanupResult) = box.lock.withLock {
            box.cleanupInputs.append(input)
            return (box.cleanupError, box.cleanupResult)
        }
        if let error { throw error }
        return result
    }

    func finalizeSync(_ input: Confirmed<SessionReference>) async throws -> MetadataSyncSummary {
        let (error, result): ((any Error)?, MetadataSyncSummary) = box.lock.withLock {
            box.finalizeInputs.append(input)
            return (box.finalizeError, box.finalizeSummary)
        }
        if let error { throw error }
        return result
    }

    func updateDelivery(_ sessionId: String, action: DeliveryBatch.Action) async throws -> Bool {
        box.lock.withLock { box.deliveryActions.append(action) }
        switch action {
        case .confirm: return try await confirmSync(sessionId)
        case .manualReload: return try await acknowledgeManualReload(sessionId)
        case .setTarget: return true
        }
    }

    func confirmSync(_ sessionId: String) async throws -> Bool {
        let (error, result): ((any Error)?, Bool) = box.lock.withLock {
            box.confirmSyncCalls.append(sessionId)
            return (box.confirmSyncError, box.confirmSyncResult)
        }
        if let error { throw error }
        return result
    }

    // Wave1 / G2：手动 reload ack（默认成功；记录 sessionId，可注入错误）。
    func acknowledgeManualReload(_ sessionId: String) async throws -> Bool {
        let error: (any Error)? = box.lock.withLock {
            box.acknowledgeManualReloadCalls.append(sessionId)
            return box.acknowledgeManualReloadError
        }
        if let error { throw error }
        return true
    }

    // P0 / T0：可配置返回/错误，并记录入参。
    func generateTriage(_ input: TriageGenerateInput) async throws -> TriageSummary {
        let (error, result): ((any Error)?, TriageSummary?) = box.lock.withLock {
            box.triageGenerateInputs.append(input)
            return (box.triageGenerateError, box.triageSummaryResult)
        }
        if let error { throw error }
        return result ?? TriageSummary(
            counts: TriageCounts(keep: 0, reject: 0, review: 0, total: 0, coverage: 0),
            stale: false,
            policyVersion: "triage-v1",
            inputFingerprint: "",
            generatedAt: ""
        )
    }

    func modelReview(_ photoId: String) async throws -> ModelReviewResult? {
        return box.lock.withLock { box.modelReviewResult }
    }

    func importClientSelection(
        _ input: Confirmed<ClientSelectionImportInput>
    ) async throws -> ClientSelectionImportReport {
        let result = box.lock.withLock { box.clientSelectionResult }
        return ClientSelectionImportReport(
            picked: result.picked, applied: result.applied,
            skipped: result.skipped, failed: result.failed)
    }

    func applyTriage(_ input: Confirmed<TriageApplyInput>) async throws -> TriageApplyResult {
        let (error, result): ((any Error)?, TriageApplyResult) = box.lock.withLock {
            box.applyTriageInputs.append(input)
            return (box.applyTriageError, box.applyTriageResult)
        }
        if let error { throw error }
        return result
    }
}

// MARK: - NavigationAPI

struct B8NavigationState {
    var listResult: [NavigationGroup] = []
    var splitResult: [NavigationGroup] = []
    var mergeResult: [NavigationGroup] = []
    var analyzeResult: [NavigationGroup] = []
    var listError: (any Error)?
    var splitError: (any Error)?
    var mergeError: (any Error)?
    var analyzeError: (any Error)?
    var responseDelay = Duration.zero
    var listCalls: [String] = []
    var splitInputs: [NavigationSplitParams] = []
    var mergeInputs: [NavigationMergeParams] = []
    var analyzeInputs: [NavigationAnalyzeParams] = []
}

@dynamicMemberLookup
final class B8NavigationAPIStub: NavigationAPI, @unchecked Sendable {
    private let box = LockedBox(B8NavigationState())

    /// 状态字段经 LockedBox 动态转发：与逐属性访问器同一把锁、同一份状态；
    /// 测试侧原有的赋值（记录数组/错误注入）语义不变。
    subscript<T>(dynamicMember keyPath: WritableKeyPath<B8NavigationState, T>) -> T {
        get { box.lock.withLock { box[dynamicMember: keyPath] } }
        set { box.lock.withLock { box[dynamicMember: keyPath] = newValue } }
    }

    private func delayIfNeeded() async throws {
        let delay = box.lock.withLock { box.responseDelay }
        if delay > .zero { try await Task.sleep(for: delay) }
    }

    func list(_ sessionId: String) async throws -> [NavigationGroup] {
        try await delayIfNeeded()
        let (error, result): ((any Error)?, [NavigationGroup]) = box.lock.withLock {
            box.listCalls.append(sessionId)
            return (box.listError, box.listResult)
        }
        if let error { throw error }
        return result
    }

    func split(_ input: NavigationSplitParams) async throws -> [NavigationGroup] {
        try await delayIfNeeded()
        let (error, result): ((any Error)?, [NavigationGroup]) = box.lock.withLock {
            box.splitInputs.append(input)
            return (box.splitError, box.splitResult)
        }
        if let error { throw error }
        return result
    }

    func merge(_ input: NavigationMergeParams) async throws -> [NavigationGroup] {
        try await delayIfNeeded()
        let (error, result): ((any Error)?, [NavigationGroup]) = box.lock.withLock {
            box.mergeInputs.append(input)
            return (box.mergeError, box.mergeResult)
        }
        if let error { throw error }
        return result
    }

    func analyze(_ input: NavigationAnalyzeParams) async throws -> [NavigationGroup] {
        try await delayIfNeeded()
        let (error, result): ((any Error)?, [NavigationGroup]) = box.lock.withLock {
            box.analyzeInputs.append(input)
            return (box.analyzeError, box.analyzeResult)
        }
        if let error { throw error }
        return result
    }
}
