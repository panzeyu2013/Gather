// 运行时复用组合根的连接与服务。依赖构造后不变，生命周期、任务句柄与回放结果
// 均由 lock 保护。重复退出请求等待同一次停机，取消和等待都在锁外执行。
import Foundation
import GatherProtocol
import GatherPersistence
import GatherAnalysis
import GatherApplication
import GatherDelivery

/// 运行时生命周期错误（调用方可见的稳定语义）。
public enum AppRuntimeError: Error, Equatable, Sendable {
    /// shutdown 之后再次 start：运行时不可复活（SQLite 已关闭、JobService 已停机）。
    /// 调用方必须重建组合根（新 db + 新服务 + 新 runtime），不得复用旧实例。
    case alreadyShutDown
}

/// 宿主运行时：组合根持有、GatherApp 驱动 start/shutdown 的唯一生命周期对象。
public final class AppRuntime: @unchecked Sendable {
    /// 组合根构造的共享 SQLite 连接（停机时关闭；测试可直接断言同一指针）。
    public let db: DBConnection
    /// 生产入口打开的库门面（GatherApp 经 Database.open 打开；测试夹具可为 nil）。
    private let ownedDatabase: Database?
    /// 组合根构造的唯一 JobService（start 启动调度器、shutdown 停机）。
    public let jobService: JobService
    /// 8 个 executor 的依赖集合（与 AppServices 共用同一批服务实例）。
    let executorDeps: WorkflowRegistry.Dependencies
    /// 唯一的交付编排器（启动回放的执行者；与四域注入的是同一实例）。
    private let delivery: DeliveryCoordinator

    private let lock = NSLock()
    private var lifecycle: Lifecycle = .idle
    private var shutdownTask: Task<Void, Never>?
    private var registeredTypes: [AnalysisJobType] = []
    /// 启动回放（start 后至多一次；测试可 await）。
    private var replayTask: Task<Void, Never>?
    private var maintenanceTask: Task<Void, Never>?
    /// 最近一次启动回放的失败描述（nil = 未执行 / 成功）。
    private var replayFailure: String?

    private enum Lifecycle {
        case idle
        case running
        case stopped
    }

    init(
        db: DBConnection,
        database: Database? = nil,
        jobService: JobService,
        delivery: DeliveryCoordinator,
        executorDeps: WorkflowRegistry.Dependencies
    ) {
        self.db = db
        self.ownedDatabase = database
        self.jobService = jobService
        self.delivery = delivery
        self.executorDeps = executorDeps
    }

    /// 启动：注册 8 个 executor → 启动 JobService 调度器。
    ///
    /// - 已启动：幂等 no-op，返回首次注册的 type 列表；
    /// - shutdown 后：抛 `AppRuntimeError.alreadyShutDown`（失败可见，避免在已关闭
    ///   的连接上“看起来启动成功”）。
    /// - 返回值只用于装配期自检与测试断言，生产调用方可忽略。
    @discardableResult
    public func start() throws -> [AnalysisJobType] {
        lock.lock()
        switch lifecycle {
        case .stopped:
            lock.unlock()
            throw AppRuntimeError.alreadyShutDown
        case .running:
            let types = registeredTypes
            lock.unlock()
            return types
        case .idle:
            let types = registerExecutors()
            jobService.start()
            registeredTypes = types
            lifecycle = .running
            scheduleDeliveryReplayLocked()
            lock.unlock()
            return types
        }
    }

    // MARK: - 启动回放（S5c-2b-3b-2b-3）

    /// 最近一次启动回放的失败描述（nil = 未执行或成功）。失败可见、不阻塞启动。
    public var deliveryReplayFailure: String? {
        lock.lock()
        defer { lock.unlock() }
        return replayFailure
    }

    /// 等待启动回放结束（测试与宿主停机前使用；未启动时立即返回）。
    public func waitForDeliveryReplay() async {
        await replayTaskSnapshot()?.value
    }

    /// 同步取回放 Task 的快照（Swift 6：async 上下文不得直接 lock/unlock）。
    private func replayTaskSnapshot() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return replayTask
    }

    /// 在启动临界区内发布回放句柄，保证并发 start 返回时可以等待它。
    private func scheduleDeliveryReplayLocked() {
        let delivery = self.delivery
        let task = Task { [weak self] in
            do {
                let summary = try await delivery.replayPendingDeliveries()
                GatherLogger.log(
                    "delivery replay: applied=\(summary.appliedCount) skipped=\(summary.skippedCount) "
                        + "failed=\(summary.failedCount)",
                    level: summary.failedCount == 0 ? .info : .warn
                )
                for error in summary.errors {
                    GatherLogger.log("delivery replay item failed: \(error)", level: .warn)
                }
            } catch {
                GatherLogger.log("delivery replay failed: \(error)", level: .error)
                self?.recordDeliveryReplayFailure(error)
            }
        }
        replayTask = task
    }

    private func recordDeliveryReplayFailure(_ error: Error) {
        lock.lock()
        replayFailure = String(describing: error)
        lock.unlock()
    }

    /// 回放结束后同时执行两项维护。结构化子任务共享取消，父任务等待二者收尾。
    @discardableResult
    func startMaintenance(
        retention: @escaping @Sendable () async -> Void,
        keywordBackfill: @escaping @Sendable () async -> Void
    ) -> Bool {
        lock.withLock {
            guard lifecycle == .running, maintenanceTask == nil else { return false }
            let replay = replayTask
            maintenanceTask = Task.detached(priority: .utility) {
                await replay?.value
                guard !Task.isCancelled else { return }
                async let cleanup: Void = retention()
                async let backfill: Void = keywordBackfill()
                _ = await (cleanup, backfill)
            }
            return true
        }
    }

    /// 退出先取消并等待维护与回放，再停调度器、关库。
    public func shutdown() async {
        let task = beginShutdown()
        await task?.value
    }

    /// executor 注册的唯一入口（装配期自检与 start() 共用，避免两份清单）。
    @discardableResult
    func registerExecutors() -> [AnalysisJobType] {
        WorkflowRegistry.register(jobService: jobService, deps: executorDeps)
    }

    /// 停机临界区（同步）：返回本次（或已在进行的）停机 Task。
    /// 必须在同步函数里拿锁，避免 Swift 6 async 上下文直接调用 NSLock。
    private func beginShutdown() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        if let shutdownTask {
            return shutdownTask
        }
        guard lifecycle != .stopped else {
            return nil
        }
        lifecycle = .stopped
        // 只捕获 Sendable 依赖（Task/Database/DBConnection/JobService），避免停机
        // Task 反向持有 runtime（成环）。
        let jobService = self.jobService
        let replay = replayTask
        let maintenance = maintenanceTask
        maintenanceTask = nil
        let ownedDatabase = self.ownedDatabase
        let db = self.db
        let task = Task {
            maintenance?.cancel()
            await maintenance?.value
            await replay?.value
            await jobService.stop()
            if let ownedDatabase {
                ownedDatabase.close()
            } else {
                db.close()
            }
        }
        shutdownTask = task
        return task
    }
}
