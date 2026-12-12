// 宿主按工作区合并交付通知。手动和自动重载共用串行队列，脚本准备和回执均核对批次。
import Foundation
import GatherProtocol
import GatherUI

// MARK: - 输入/输出

/// 一次交付状态快照（由组合根从 culling.syncStatus 映射，见 signal(from:)）。
public struct C1DeliverySignal: Equatable, Sendable {
    public let sessionId: String
    public let written: Int
    public let failed: Int
    public let pending: Int
    public let writing: Int
    public let conflict: Int

    public init(
        sessionId: String,
        written: Int,
        failed: Int,
        pending: Int,
        writing: Int,
        conflict: Int
    ) {
        self.sessionId = sessionId
        self.written = written
        self.failed = failed
        self.pending = pending
        self.writing = writing
        self.conflict = conflict
    }

    /// 本批至少 1 条成功写回（plan §3.10.1 的门禁之一）。
    public var hasWork: Bool { written > 0 }

    /// 批次收敛：没有待写/在写/冲突。失败行不阻塞 reload（已写成功的行仍要刷新）。
    public var isSettled: Bool { pending == 0 && writing == 0 && conflict == 0 }
}

public struct C1AutoReloadSettings: Equatable, Sendable {
    /// c1_auto_reload == "1"（默认 1）。
    public var enabled: Bool
    /// 同一批状态事件的合并窗口（默认 1.5s，plan §3.10.1）。
    public var debounceMilliseconds: Int

    public init(enabled: Bool = true, debounceMilliseconds: Int = 1_500) {
        self.enabled = enabled
        self.debounceMilliseconds = max(0, debounceMilliseconds)
    }

    public static let `default` = C1AutoReloadSettings()
}

public enum C1AutoReloadSkipReason: String, Equatable, Sendable {
    /// c1_auto_reload=0。
    case autoReloadDisabled
    /// 本机没装 Capture One（P1-10）：连 debounce/preflight 都不做，绝不 spawn osascript。
    case c1Unavailable
    /// 预检不可达/无文档/未授权。
    case preflightUnavailable
    /// 本批没有成功写回的行。
    case noWrittenRows
    case alreadyAcknowledged
    /// 仍在写入或存在冲突：等下一次状态事件。
    case notSettled
    /// 同一批已经失败过：不重试（避免风暴），等新批次或用户手动重试。
    case suppressedAfterFailure
}

public enum C1RoundTripOutcome: Equatable, Sendable {
    case reloaded(written: Int)
    case skipped(C1AutoReloadSkipReason)
    case failed(code: String, message: String)
}

protocol C1BatchReloadingBridge: CaptureOneBridging {
    func reloadMetadata(sessionId: String, batch: DeliveryBatch?) async throws
}

public struct C1RoundTripExtras: Sendable {
    public let select: @Sendable ([String]) async throws -> C1SelectionOutcome
    public let hints: @Sendable ([String]) -> [C1AdjustmentHint]

    public init(
        select: @escaping @Sendable ([String]) async throws -> C1SelectionOutcome = { _ in
            C1SelectionOutcome(method: .appleScript, paths: [], notFound: [], appName: nil)
        },
        hints: @escaping @Sendable ([String]) -> [C1AdjustmentHint] = { paths in
            paths.map { C1AdjustmentHint.none(photoPath: $0) }
        }
    ) {
        self.select = select
        self.hints = hints
    }
}

@MainActor
public final class C1RoundTripCoordinator: C1RoundTripReloading {
    /// C4：notSettled 的自动重试上限（每批）。按 debounce 1.5s 算约 7.5s 的收敛窗口，
    /// 再晚就交给下一次状态事件或手动 reload，不允许无限自旋。
    public static let maxSettleRetries = 5

    private enum BatchKey: Equatable {
        case delivery(DeliveryBatch)
        case legacyCount(Int)
    }

    private struct SettleRetry {
        let batch: BatchKey
        var attempts: Int
    }

    private let bridge: any CaptureOneBridging
    private let syncStatus: @MainActor (String) async throws -> CullingSyncStatus
    /// 未安装时跳过预检，避免触发系统自动化授权。
    private let isC1Installed: @Sendable () -> Bool
    private let settings: @MainActor () -> C1AutoReloadSettings
    private let clock: @MainActor () -> String
    private let extras: C1RoundTripExtras

    /// debounce 定时器（同一批只保留最后一个）。
    private var debounceTask: Task<Void, Never>?
    /// 串行队列尾（手动/自动共用：任何时刻最多一个 reload 在飞）。
    private var lastOperation: Task<Void, Never>?
    private var isClosed = false
    private var deliveryObserver: NSObjectProtocol?
    /// 待 reload 的会话（合并同一批的多次事件；同一会话只排一次）。
    private var pendingSessions: [String] = []
    private var suppressed: [String: BatchKey] = [:]
    private var settleRetries: [String: SettleRetry] = [:]

    /// 最近一次自动 reload 失败（nil = 没有未处理的失败）。
    public private(set) var lastFailure: C1AutoReloadFailure?
    /// 观测回调（组合根接日志/事件；测试断言用）。
    public var onStatus: (@MainActor (String, C1RoundTripOutcome) -> Void)?
    /// 实际执行成功的 reload 次数（验收：批次结束只 reload 一次）。
    public private(set) var reloadCount = 0

    public init(
        bridge: any CaptureOneBridging,
        syncStatus: @escaping @MainActor (String) async throws -> CullingSyncStatus,
        // 默认 true = "当作装了"：保持既有调用点（含测试替身）的语义不变；
        // 生产由 AppBootstrap 注入 C1Installation.isInstalled。
        isC1Installed: @escaping @Sendable () -> Bool = { true },
        settings: @escaping @MainActor () -> C1AutoReloadSettings = { .default },
        clock: @escaping @MainActor () -> String = C1RoundTripCoordinator.defaultNow,
        extras: C1RoundTripExtras = C1RoundTripExtras()
    ) {
        self.bridge = bridge
        self.syncStatus = syncStatus
        self.isC1Installed = isC1Installed
        self.settings = settings
        self.clock = clock
        self.extras = extras
    }

    /// 订阅者属于应用运行时，页面离开或未创建时仍能处理交付。
    func observeDeliveries(_ channel: TypedEventChannel<String> = GatherEventChannel.c1SyncStatus) {
        guard deliveryObserver == nil, !isClosed else { return }
        deliveryObserver = channel.observe(queue: nil) { [weak self] id in
            Task { @MainActor [weak self] in self?.noteDeliveryStateChanged(sessionId: id) }
        }
    }

    func noteDeliveryStateChanged(sessionId: String) {
        guard !isClosed, !sessionId.isEmpty else { return }
        guard isC1Installed() else {
            // 报原因时优先反映用户设置：显式关掉自动 reload 时"没装 C1"不是重点。
            publish(
                sessionId: sessionId,
                outcome: .skipped(settings().enabled ? .c1Unavailable : .autoReloadDisabled))
            return
        }
        scheduleAutoReload(
            sessionId: sessionId, delayMilliseconds: settings().debounceMilliseconds)
    }

    private func scheduleAutoReload(sessionId: String, delayMilliseconds: Int) {
        guard !isClosed else { return }
        debounceTask?.cancel()
        if !pendingSessions.contains(sessionId) { pendingSessions.append(sessionId) }
        debounceTask = Task { @MainActor [weak self] in
            if delayMilliseconds > 0 {
                do { try await Task.sleep(for: .milliseconds(delayMilliseconds)) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            // 新通知只替换尚未启动的定时器，不取消已进入串行队列的脚本。
            self.debounceTask = nil
            await self.drainAutoReloads()
        }
    }

    private func scheduleSettleRetry(sessionId: String, batch: BatchKey) {
        var retry = settleRetries[sessionId] ?? SettleRetry(batch: batch, attempts: 0)
        if retry.batch != batch { retry = SettleRetry(batch: batch, attempts: 0) }
        guard retry.attempts < Self.maxSettleRetries else {
            // attempts 先自增到"上限 + 1"作为已记账标记：同一批后续的 notSettled
            // 事件不再排重试、也不再重复刷日志。
            if retry.attempts == Self.maxSettleRetries {
                retry.attempts += 1
                settleRetries[sessionId] = retry
                GatherLogger.log(
                    "c1.auto_reload session=\(sessionId) result=skipped reason=notSettled"
                        + " retries=\(Self.maxSettleRetries)"
                        + " 已停止自动等待：写回批次仍未收敛，等下一次状态事件或手动 reload",
                    level: .info)
            }
            return
        }
        retry.attempts += 1
        settleRetries[sessionId] = retry
        scheduleAutoReload(
            sessionId: sessionId, delayMilliseconds: settings().debounceMilliseconds)
    }

    /// 立刻处理已排队的事件（测试/退出/设置变更后调用；不等 debounce）。
    public func flushPendingReloads() async {
        debounceTask?.cancel()
        debounceTask = nil
        await drainAutoReloads()
        await lastOperation?.value
    }

    /// 手动 reload（按钮）：与自动 reload 共用串行队列，失败抛错。
    public func reloadMetadata(sessionId: String) async throws {
        try await reloadMetadata(sessionId: sessionId, batch: nil)
    }

    public func reloadMetadata(sessionId: String, batch: DeliveryBatch?) async throws {
        let outcome = await enqueue { await self.performManualReload(sessionId: sessionId, batch: batch) }
        publish(sessionId: sessionId, outcome: outcome)
        switch outcome {
        case .reloaded:
            return
        case .skipped(.preflightUnavailable):
            let status = await bridge.preflight()
            throw C1RoundTripError.preflightUnavailable(
                appRunning: status.appRunning, documentOpen: status.documentOpen)
        case .skipped:
            throw C1RoundTripError.bridgeFailed(
                code: GatherErrorCode.C1_SCRIPT_FAILED.rawValue, message: "reload 被跳过")
        case .failed(let code, let message):
            throw C1RoundTripError.bridgeFailed(code: code, message: message)
        }
    }

    /// 最近一次自动 reload 失败（UI 读它显示非阻塞提示）。
    public func currentAutoReloadFailure() -> C1AutoReloadFailure? { lastFailure }

    /// 清掉失败提示（用户已手动处理 / 回到同步条）。
    public func clearAutoReloadFailure() { lastFailure = nil }

    /// 关闭：取消定时器与排队（会话关闭时调用，避免晚到 reload）。
    public func shutdown() {
        debounceTask?.cancel()
        debounceTask = nil
        pendingSessions.removeAll()
        settleRetries.removeAll()
        isClosed = true
        if let deliveryObserver { NotificationCenter.default.removeObserver(deliveryObserver) }
        deliveryObserver = nil
    }

    func stopAndDrain() async {
        shutdown()
        await lastOperation?.value
    }

    // MARK: 自动路径

    private func drainAutoReloads() async {
        guard !pendingSessions.isEmpty else { return }
        let sessions = pendingSessions
        pendingSessions.removeAll()
        for sessionId in sessions {
            let outcome = await enqueue { await self.performAutoReload(sessionId: sessionId) }
            publish(sessionId: sessionId, outcome: outcome)
        }
    }

    private func performAutoReload(sessionId: String) async -> C1RoundTripOutcome {
        let config = settings()
        guard config.enabled else { return .skipped(.autoReloadDisabled) }
        guard isC1Installed() else { return .skipped(.c1Unavailable) }
        let status: CullingSyncStatus
        do {
            status = try await syncStatus(sessionId)
        } catch {
            // 读状态失败不是 reload 失败：不写 lastFailure、不抑制（下次事件再来）。
            return .failed(
                code: GatherErrorCode.C1_SCRIPT_FAILED.rawValue,
                message: "读取同步状态失败: " + String(describing: error))
        }
        // 排队期间用户可能已经在其他页面加载并确认了本批。
        if status.reloadAckedAt?.isEmpty == false {
            suppressed.removeValue(forKey: sessionId)
            settleRetries.removeValue(forKey: sessionId)
            return .skipped(.alreadyAcknowledged)
        }
        let signal = Self.signal(from: status, sessionId: sessionId)
        if let batch = status.batch {
            guard batch.sessionId == sessionId, batch.requiresReload, batch.reloadable else {
                suppressed[sessionId] = nil
                settleRetries[sessionId] = nil
                return .skipped(.noWrittenRows)
            }
        } else if !signal.hasWork { return .skipped(.noWrittenRows) }
        let key = status.batch.map(BatchKey.delivery) ?? .legacyCount(signal.written)
        guard signal.isSettled else {
            scheduleSettleRetry(sessionId: sessionId, batch: key)
            return .skipped(.notSettled)
        }
        if suppressed[sessionId] == key { return .skipped(.suppressedAfterFailure) }
        let statusPreflight = await bridge.preflight()
        guard statusPreflight.reachable, statusPreflight.appRunning,
              statusPreflight.automationAuthorized, statusPreflight.documentOpen else {
            return .skipped(.preflightUnavailable)
        }
        do {
            try await runReload(sessionId: sessionId, batch: status.batch)
            reloadCount += 1
            suppressed.removeValue(forKey: sessionId)
            settleRetries.removeValue(forKey: sessionId)
            lastFailure = nil
            return .reloaded(written: signal.written)
        } catch {
            let failure = Self.failure(
                sessionId: sessionId, error: error, attemptedAt: clock())
            suppressed[sessionId] = key
            lastFailure = failure
            NotificationCenter.default.post(
                name: GatherEventCenter.c1AutoReloadFailed, object: sessionId)
            return .failed(code: failure.code, message: failure.message)
        }
    }

    // MARK: 手动路径

    private func runReload(sessionId: String, batch: DeliveryBatch?) async throws {
        try Task.checkCancellation()
        guard !isClosed else { throw CancellationError() }
        if let batch {
            guard sessionId == batch.sessionId, batch.requiresReload, batch.reloadable,
                  let bridge = bridge as? any C1BatchReloadingBridge else {
                throw CaptureOneBridgeError.scriptFailed("Reload the current delivery batch.")
            }
            try await bridge.reloadMetadata(sessionId: sessionId, batch: batch)
        } else {
            try await bridge.reloadMetadata(sessionId: sessionId)
        }
    }

    private func performManualReload(sessionId: String, batch: DeliveryBatch?) async -> C1RoundTripOutcome {
        let status = await bridge.preflight()
        guard status.reachable, status.appRunning, status.documentOpen else {
            return .skipped(.preflightUnavailable)
        }
        do {
            try await runReload(sessionId: sessionId, batch: batch)
            reloadCount += 1
            suppressed.removeValue(forKey: sessionId)
            settleRetries.removeValue(forKey: sessionId)
            lastFailure = nil
            return .reloaded(written: 0)
        } catch {
            let failure = Self.failure(sessionId: sessionId, error: error, attemptedAt: clock())
            // 手动失败不进入抑制表：用户随时可以再点一次。
            lastFailure = failure
            return .failed(code: failure.code, message: failure.message)
        }
    }

    // MARK: 串行队列

    private func enqueue(
        _ operation: @escaping @MainActor () async -> C1RoundTripOutcome
    ) async -> C1RoundTripOutcome {
        (try? await performC1Operation(operation)) ?? .skipped(.suppressedAfterFailure)
    }

    func performC1Operation<Value: Sendable>(
        _ operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let previous = lastOperation
        guard !isClosed else { throw CancellationError() }
        let task = Task<Value, Error> { @MainActor in
            await previous?.value
            try Task.checkCancellation()
            guard !self.isClosed else { throw CancellationError() }
            return try await operation()
        }
        lastOperation = Task { @MainActor in _ = await task.result }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func publish(sessionId: String, outcome: C1RoundTripOutcome) {
        onStatus?(sessionId, outcome)
        switch outcome {
        case .reloaded(let written):
            GatherLogger.log(
                "c1.auto_reload session=\(sessionId) written=\(written) result=reloaded",
                level: .info)
        case .skipped(let reason):
            GatherLogger.log(
                "c1.auto_reload session=\(sessionId) result=skipped reason=\(reason.rawValue)",
                level: .info)
        case .failed(let code, let message):
            GatherLogger.log(
                "c1.auto_reload session=\(sessionId) result=failed code=\(code) detail=\(message)",
                level: .warn)
        }
    }

    // MARK: 映射/工具

    /// CullingSyncStatus → 交付信号（组合根/测试共用同一映射）。
    public static func signal(from status: CullingSyncStatus, sessionId: String) -> C1DeliverySignal {
        let summary = status.summary
        return C1DeliverySignal(
            sessionId: sessionId,
            written: summary.written,
            failed: summary.failed,
            pending: summary.pending,
            writing: summary.writing,
            conflict: summary.conflict)
    }

    static func failure(sessionId: String, error: Error, attemptedAt: String) -> C1AutoReloadFailure {
        let code = (error as? any CodedError)?.code.rawValue
            ?? GatherErrorCode.C1_SCRIPT_FAILED.rawValue
        return C1AutoReloadFailure(
            sessionId: sessionId,
            code: code,
            message: String(describing: error),
            attemptedAt: attemptedAt)
    }

    public static func defaultNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

// MARK: - 扩展能力（§3.10.2 / §3.10.3）

extension C1RoundTripCoordinator: C1RoundTripExtending {
    public func selectVariants(paths: [String]) async throws -> C1SelectionOutcome {
        try await performC1Operation { try await self.extras.select(paths) }
    }

    public func adjustmentHints(paths: [String]) -> [C1AdjustmentHint] {
        extras.hints(paths)
    }
}

// MARK: - 纯委托（让手动/自动 reload 共用同一串行队列）

extension C1RoundTripCoordinator: CaptureOneBridging {
    public func selectedPhotoPaths() async throws -> [String] {
        try await bridge.selectedPhotoPaths()
    }

    public func checkHealth() async -> Result<String, CaptureOneBridgeError> {
        await bridge.checkHealth()
    }

    public func preflight() async -> C1PreflightStatus {
        await bridge.preflight()
    }

    public nonisolated static func documentProbeScript(appName: String) -> String {
        CaptureOneBridge.documentProbeScript(appName: appName)
    }
}

