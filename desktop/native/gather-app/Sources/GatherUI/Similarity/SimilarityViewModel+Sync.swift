import Foundation
import GatherProtocol

extension SimilarityViewModel {

    /// 仅最新一次查询可发布状态，重载回执与批次一并更新。
    public func refreshSyncState() {
        guard !isShutdown else { return }
        syncStateRequestID += 1
        let requestID = syncStateRequestID
        syncStateTask?.cancel()
        syncStateTask = Task { [weak self] in
            await self?.reloadSyncState(requestID: requestID)
        }
    }

    /// 需要等待结果的内部调用（load / 写回动作）：自增代数后查询，只有最新
    /// 一代响应可以落地。
    func reloadSyncState() async {
        syncStateRequestID += 1
        await reloadSyncState(requestID: syncStateRequestID)
    }

    func reloadSyncState(requestID: Int) async {
        guard !isShutdown, !Task.isCancelled else { return }
        let items: [WritebackItem]
        let snapshot: KeywordDelivery?
        do {
            snapshot = try await KeywordDelivery.read(sessionId, from: deliveryAPI)
            items = try await similarity.writebackItems(sessionId)
        } catch {
            guard !isShutdown, !Task.isCancelled, requestID == syncStateRequestID else { return }
            delivery = nil
            syncView = nil
            reloadAcked = false
            actionError = CommandError(error)
            return
        }
        guard !isShutdown, !Task.isCancelled, requestID == syncStateRequestID else { return }
        delivery = snapshot
        reloadAcked = snapshot?.ready == true && snapshot?.batch.requiresReload == true
        var counts: [String: Int] = [:]
        for item in items {
            counts[item.xmpStatus, default: 0] += 1
        }
        // R7：判定函数在 GatherProtocol（唯一实现）；UI 直接调用，无 registry。
        let state = aggregateSessionState(
            counts: counts,
            reloadAckedAt: snapshot?.ready == true ? "x" : nil
        )
        syncedKeywordCount = counts["synced"] ?? 0
        syncView = SimilaritySyncView(state: state, written: counts["written"] ?? 0)
    }

    /// 三按钮可用性 + 禁用提示 + 状态文案（deriveSyncControls /
    /// deriveSyncControlHints / syncStatusCopy 逐分支移植）。
    public var syncControls: SimilaritySyncControls {
        let state = syncView?.state
        let hasWritten = (syncView?.written ?? 0) > 0
        let acked = delivery?.ready ?? reloadAcked

        var canLoadMetadata = false
        var canConfirmSync = false
        var canCleanup = false
        if let state {
            let loadable = state == .syncing || state == .c1Read || state == .safeToCleanup
            canLoadMetadata = loadable && delivery?.batch.requiresReload != false && delivery?.batch.reloadable != false
            let confirmable = (state == .c1Read && hasWritten && acked) || state == .safeToCleanup
            canConfirmSync = confirmable
            canCleanup = state == .safeToCleanup
        }

        let loadHint: LocalizedText?
        if canLoadMetadata {
            loadHint = nil
        } else if state == .synced {
            loadHint = LocalizedText("已完成同步，无需再次加载元数据")
        } else if state == .failed {
            loadHint = LocalizedText("存在写入失败项，请先重试")
        } else if state == .conflict {
            loadHint = LocalizedText("存在 XMP 冲突，请先裁决")
        } else {
            loadHint = LocalizedText("没有可加载的已写入元数据")
        }
        let confirmHint: LocalizedText?
        if canConfirmSync {
            confirmHint = nil
        } else if state == .synced {
            confirmHint = LocalizedText("已完成同步")
        } else if !acked {
            confirmHint = LocalizedText("请先在 Capture One 中加载元数据，再确认同步")
        } else {
            confirmHint = LocalizedText("请先等待写入完成或处理失败项")
        }
        let cleanupHint: LocalizedText?
        if canCleanup {
            cleanupHint = nil
        } else if state == .synced {
            cleanupHint = LocalizedText("已完成清理")
        } else {
            cleanupHint = delivery?.batch.requiresReload == false
                ? LocalizedText("「清理备份」会在确认同步后开放。") : LocalizedText("请先加载元数据并确认同步，再执行清理")
        }

        let statusText: LocalizedText
        switch state {
        case .syncing: statusText = LocalizedText("同步中：Gather 正在写入 XMP…")
        case .c1Read: statusText = delivery?.ready == true
            ? LocalizedText("已写入 XMP，等待确认") : LocalizedText("Gather 已写入，等待 C1 读取")
        case .safeToCleanup: statusText = delivery?.batch.requiresReload == false
            ? LocalizedText("已同步且可安全清理备份") : LocalizedText("C1 已读取，可安全清理")
        case .synced: statusText = LocalizedText("已同步")
        case .failed: statusText = LocalizedText("有写入失败项，请先重试")
        case .conflict: statusText = LocalizedText("存在 XMP 冲突，请先裁决")
        case .disconnected: statusText = LocalizedText("Capture One 未连接")
        case .connected: statusText = LocalizedText("已连接 Capture One，暂无写入")
        case nil: statusText = LocalizedText("同步状态加载中…")
        }

        return SimilaritySyncControls(
            canLoadMetadata: canLoadMetadata,
            canConfirmSync: canConfirmSync,
            canCleanup: canCleanup,
            loadHint: loadHint,
            confirmHint: confirmHint,
            cleanupHint: cleanupHint,
            statusText: statusText
        )
    }

}
