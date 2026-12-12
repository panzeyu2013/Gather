import Foundation
import GatherProtocol

/// 人脸和相似度只确认各自的关键词，但 C1 读取的是整个工作区的 XMP。
struct KeywordDelivery {
    let batch: DeliveryBatch
    let ready: Bool

    static func read(_ sessionId: String, from api: (any CullingAPI)?) async throws -> Self? {
        guard let status = try await api?.syncStatus(sessionId), let batch = status.batch,
              batch.sessionId == sessionId else { return nil }
        return Self(batch: batch, ready: !batch.requiresReload || status.reloadAckedAt?.isEmpty == false)
    }

    @MainActor
    static func reload(_ sessionId: String, batch: DeliveryBatch, using bridge: any CaptureOneBridging,
                       acknowledgeOnly: Bool, api: (any CullingAPI)?) async throws {
        if acknowledgeOnly {
            guard let api else { throw GatherError(code: .XMP_CONFIRM_REQUIRES_SYNC) }
            _ = try await api.acknowledgeManualReload(sessionId, batch: batch)
            GatherEventCenter.shared.postC1SyncStatusChange(sessionId: sessionId)
            return
        }
        guard let coordinator = bridge as? any C1RoundTripReloading else { throw GatherError(code: .C1_SCRIPT_FAILED) }
        try await coordinator.reloadMetadata(sessionId: sessionId, batch: batch)
    }

    static func checkCleanup(_ result: CleanupResult) throws {
        if !result.errors.isEmpty {
            throw GatherError(code: .XMP_CONFIRM_INCOMPLETE, params: ["detail": result.errors.prefix(3).joined(separator: " · ")])
        }
    }
}

/// 两次确认即使数量相同也必须各自保留按钮按下时的版本。
struct PendingKeywordDelivery: Identifiable {
    let id = UUID()
    let batch: DeliveryBatch
    var cleanupCount: Int?

    func scopeText(with l10n: L10n) -> String {
        if let cleanupCount {
            return l10n.format("将恢复或移除 %lld 个已确认同步的关键词附属文件。取消不会改动任何文件。", cleanupCount)
        }
        return batch.requiresReload
            ? l10n("确认后 Gather 认为 Capture One 已完成「加载元数据」，之后才会开放清理备份。若尚未在 Capture One 中加载，请取消。")
            : l10n("结清本次写回，之后才可清理备份")
    }
}
