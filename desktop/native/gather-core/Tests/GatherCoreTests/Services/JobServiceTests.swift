// desktop/native/gather-core/Tests/GatherCoreTests/Services/JobServiceTests.swift
// 单一执行器行为测试：准入预算/优先级（并入旧 JobScheduler 语义）、drain 执行、
// 取消（running/queued/宽限兜底）、心跳（租约丢失 vs SQL 抛错）、自动恢复策略、
// 清理口径、waitForResult 各路径、停机兜底。

import CSQLite
import Synchronization
import Testing
import Foundation
import GatherTestSupport
@testable import GatherProtocol
@testable import GatherPersistence
@testable import GatherApplication

/// 进度帧收集盒（sink 在多个执行线程回调，锁保护 + 值拷贝）。
private final class FrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(jobId: String, update: JobProgressUpdate, status: AnalysisJobStatus)] = []

    func append(job: AnalysisJobData, update: JobProgressUpdate) {
        lock.lock()
        storage.append((job.id, update, job.status))
        lock.unlock()
    }

    var frames: [(jobId: String, update: JobProgressUpdate, status: AnalysisJobStatus)] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// 测试环境：内存 DB + 迁移 + repo + JobService（短心跳/预算/宽限注入）。
/// 线程安全说明（Swift 6 `Sendable`）：全部存储属性构造后不可变
/// （connection/repo/service/box），`defer { Task { await env.service.stop() } }`
/// 会按值捕获整个 env；DBConnection 自带连接锁、JobService 内部状态自有锁。
/// 类无锁、无写者，故标注 `@unchecked`（不可变性即此处承诺）。
private final class Env: @unchecked Sendable {
    let connection: DBConnection
    let repo: AnalysisJobRepo
    let service: JobService
    let box = FrameBox()

    init(
        heartbeatMs: Int64 = 1_000,
        budget: Int = 2,
        leaseMs: Int64 = 30_000,
        graceMs: Int64 = 15_000,
        stopMs: Int64 = 5_000,
        maxAutoResume: Int = 3
    ) throws {
        connection = try makeTestDB()
        repo = AnalysisJobRepo(connection: connection)
        service = JobService(
            repo: repo,
            heartbeatIntervalMs: heartbeatMs,
            weightBudget: budget,
            leaseTimeoutMs: leaseMs,
            cancelGraceMs: graceMs,
            stopTimeoutMs: stopMs,
            maxAutoResumeAttempts: maxAutoResume)
        let box = self.box
        service.setProgressSink { job, update in box.append(job: job, update: update) }
    }

    func makeParams(
        type: AnalysisJobType,
        scopeId: String = "s1",
        priority: Int? = nil,
        dedupeKey: String? = nil
    ) -> JobCreateParams {
        JobCreateParams(
            type: type,
            scopeType: "session",
            scopeId: scopeId,
            dedupeKey: dedupeKey ?? "\(type.rawValue):\(scopeId)",
            priority: priority)
    }
}

/// 可选 Bool 的线程安全盒子（executor 在后台任务里写、测试主流程读；
/// async 上下文不得直接 lock/unlock，临界区收进同步方法）。
private final class BoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?

    func set(_ newValue: Bool?) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }

    var snapshot: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// 任务启动顺序盒（同上：executor 后台写、测试读）。
private final class OrderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var order: [String] = []

    func append(_ scopeId: String) {
        lock.lock()
        defer { lock.unlock() }
        order.append(scopeId)
    }

    var value: [String] {
        lock.lock()
        defer { lock.unlock() }
        return order
    }
}

/// 只计 SQLite 实际交给调用方的结果行。连接为测试独占的内存库。
private final class JobQueryRows: Sendable {
    let count = Mutex(0)
}

/// 计数器（executor 并发峰值）。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var peak = 0

    func enter() {
        lock.lock()
        current += 1
        if current > peak { peak = current }
        lock.unlock()
    }

    func exit() {
        lock.lock()
        current -= 1
        lock.unlock()
    }

    var maxConcurrent: Int {
        lock.lock()
        defer { lock.unlock() }
        return peak
    }
}

struct JobServiceTests {
    /// 以单调时钟等待，将超时报告在调用点。取消后不会在协作线程池里空转。
    private func waitUntil(
        timeoutMs: Int64 = 4_000, sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () -> Bool
    ) async {
        let ready = await waitUntilCondition(timeout: Double(timeoutMs) / 1_000, interval: 0.005, condition)
        #expect(ready, "等待任务状态超时", sourceLocation: sourceLocation)
    }

    // MARK: - 执行与准入

    @Test func createRunsViaDrainAndSucceeds() async throws {
        let env = try Env()
        env.service.registerExecutor(type: .metadataScan, weight: 1) { _, context in
            context.updateProgress(JobProgressUpdate(current: 1, total: 2, message: "scanning"))
            return "ok"
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        let job = try env.service.create(env.makeParams(type: .metadataScan))
        let result: String? = try await env.service.waitForResult(jobId: job.id)
        #expect(result == "ok")

        let persisted = try env.repo.get(job.id)
        #expect(persisted?.status == .succeeded)
        #expect(persisted?.progressCurrent == 1)
        #expect(persisted?.progressTotal == 2)
    }

    /// 等本轮调度扫描完队列，首批执行器保持挂起。此时能同时核对准入数和未获预算的排队数。
    private func checkAdmission(
        type: AnalysisJobType, weight: Int? = nil, budget: Int, jobs: Int = 2, expected: Int
    ) async throws {
        let env = try Env(heartbeatMs: 500, budget: budget)
        let gate = AsyncGate()
        let counter = Counter()
        env.service.registerExecutor(type: type, weight: weight) { _, _ in
            counter.enter()
            await gate.wait()
            counter.exit()
            return nil
        }
        env.service.start()
        defer {
            gate.release()
            Task { await env.service.stop() }
        }
        for index in 0..<jobs {
            _ = try env.service.create(env.makeParams(type: type, scopeId: "s\(index)"))
        }
        #expect(await waitUntilCondition(interval: 0.001) {
            gate.waitingCount >= expected && env.service.lock.withLock { !env.service.pumping }
        })
        #expect(try env.repo.list(status: .running).count == expected)
        #expect(try env.repo.list(status: .queued).count == jobs - expected)
        gate.release()
        #expect(try await waitUntilCondition(interval: 0.001) {
            try env.repo.list(status: .succeeded).count == jobs
        })
        #expect(counter.maxConcurrent == expected)
    }

    @Test func weightBudgetLimitsConcurrency() async throws {
        try await checkAdmission(type: .faceAnalyze, weight: 1, budget: 2, jobs: 3, expected: 2)
    }

    @Test func weightBelowOneClipsToUnit() async throws {
        try await checkAdmission(type: .faceAnalyze, weight: 0, budget: 1, expected: 1)
    }

    @Test func defaultHeavyWeightConsumesTwoBudgetUnits() async throws {
        try await checkAdmission(type: .faceAnalyze, budget: 2, expected: 1)
    }

    @Test func defaultLightWeightAllowsTwoConcurrent() async throws {
        try await checkAdmission(type: .metadataScan, budget: 2, expected: 2)
    }

    @Test func queueAdmitsByAscendingPriorityThenFifo() async throws {
        let env = try Env(heartbeatMs: 500, budget: 1)
        let gate = AsyncGate()
        defer { gate.release() }
        let order = OrderBox()
        env.service.registerExecutor(type: .faceAnalyze, weight: 1) { job, _ in
            order.append(job.scopeId)
            await gate.wait()
            return nil
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        // 先占住唯一预算，排入同一时间的普通任务，再插入紧急任务。
        _ = try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "low", priority: 5))
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 1 })
        let normal = try (0..<24).map {
            try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "normal-\($0)"))
        }
        try env.connection.exec("UPDATE analysis_jobs SET updated_at = '2025-01-01' WHERE status = 'queued'")
        _ = try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "urgent", priority: -1))

        gate.release()
        let last = try #require(normal.last)
        let _: Void? = try await env.service.waitForResult(jobId: last.id, timeoutMs: 2_000)
        #expect(order.value == ["low", "urgent"] + normal.map(\.scopeId))
    }

    @Test("旧库损坏的主键不能阻塞队列或误领同名任务的租约")
    func skipsMalformedQueueKeys() async throws {
        let env = try Env(budget: 1)
        defer { Task { await env.service.stop() } }
        try env.connection.exec("""
            WITH seeds(id, token) AS (VALUES
                (NULL, 'null'), ('', 'empty'), (X'78', 'blob'),
                (CAST(X'780079' AS TEXT), 'nul'), (CAST(X'FF' AS TEXT), 'invalid'),
                ('x', 'first'), (char(65533), 'second'))
            INSERT INTO analysis_jobs (id, type, scope_type, scope_id, dedupe_key, status, created_at, updated_at)
            SELECT id, 'checksum.backfill', 'session', token, token, 'queued', '', '' FROM seeds
            """)
        let jobs: any JobRepository = env.repo
        // 先检查队首，避免回归时进入同步 pump 的无限重试。
        try #require(try jobs.nextQueuedJob(types: [.checksumBackfill], excluding: [])?.scopeId == "first")
        try #require(try jobs.nextQueuedJob(types: [.checksumBackfill], excluding: ["x"])?.scopeId == "second")
        try #require(try jobs.nextQueuedJob(types: [.checksumBackfill], excluding: ["x", "\u{FFFD}"]) == nil)
        env.service.registerExecutor(type: .checksumBackfill) { job, _ in job.scopeId }
        env.service.start()
        let first: String? = try await env.service.waitForResult(jobId: "x", timeoutMs: 2_000)
        let second: String? = try await env.service.waitForResult(jobId: "\u{FFFD}", timeoutMs: 2_000)
        #expect(first == "first" && second == "second")
        #expect(try rowCount(env.connection, "SELECT COUNT(*) FROM analysis_jobs WHERE attempt_count = 0") == 5)
    }

    @Test("跳过无执行器、超预算、同会话互斥及竞争失败的队首，预算释放后重新准入")
    func admitsPastBlockedQueueHeads() async throws {
        let env = try Env(budget: 2)
        let gate = AsyncGate()
        defer {
            gate.release()
            Task { await env.service.stop() }
        }
        env.service.registerExecutor(type: .checksumBackfill) { job, _ in
            if job.scopeId == "hold" { await gate.wait() }
            return job.scopeId
        }
        env.service.registerExecutor(type: .metadataScan) { job, _ in job.scopeId }
        env.service.registerExecutor(type: .faceAnalyze) { job, _ in job.scopeId }
        _ = try env.service.create(env.makeParams(type: .checksumBackfill, scopeId: "hold", priority: -5))
        for i in 0..<24 {
            _ = try env.service.create(env.makeParams(type: .metadataScan, priority: -4, dedupeKey: "blocked-\(i)"))
            _ = try env.service.create(env.makeParams(type: .thumbnailBuild, scopeId: "unregistered-\(i)", priority: -4))
        }
        let scan = try env.service.create(env.makeParams(type: .metadataScan))
        try #require(try env.repo.claim(id: scan.id, leaseOwner: "other"))
        let heavy = try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "heavy", priority: -3))
        let rival = try env.service.create(env.makeParams(type: .checksumBackfill, scopeId: "rival", priority: -2))
        let retry = try env.service.create(env.makeParams(type: .checksumBackfill, scopeId: "retry", priority: -1))
        let light = try env.service.create(env.makeParams(type: .checksumBackfill, scopeId: "light"))
        // 分别模拟对端先拿到租约与本轮瞬时写失败，后者保留在队首，不能阻塞后续领取。
        try env.connection.exec("""
            CREATE TEMP TRIGGER competing_claim BEFORE UPDATE OF status ON analysis_jobs
            WHEN OLD.scope_id = 'rival' AND NEW.status = 'running' AND NEW.lease_owner != 'other'
            BEGIN
                UPDATE analysis_jobs SET status = 'running', lease_owner = 'other' WHERE id = OLD.id;
                SELECT RAISE(IGNORE);
            END;
            CREATE TEMP TRIGGER failed_claim BEFORE UPDATE OF status ON analysis_jobs
            WHEN OLD.scope_id = 'retry' AND NEW.status = 'running'
            BEGIN SELECT RAISE(FAIL, 'claim fault'); END;
            """)
        env.service.start()
        let first: String? = try await env.service.waitForResult(jobId: light.id, timeoutMs: 2_000)
        #expect(first == "light")
        #expect(try env.repo.get(rival.id)?.leaseOwner == "other")
        #expect(try env.repo.get(heavy.id)?.status == .queued)
        #expect(try env.repo.get(retry.id)?.status == .queued)
        try env.connection.exec("DROP TRIGGER failed_claim")
        gate.release()
        let next: String? = try await env.service.waitForResult(jobId: heavy.id, timeoutMs: 2_000)
        #expect(next == "heavy")
        let retried: String? = try await env.service.waitForResult(jobId: retry.id, timeoutMs: 2_000)
        #expect(retried == "retry")
        #expect(try env.repo.list(status: .queued, includeCheckpoint: false).count == 48)
    }

    @Test func failureReleasesBudgetAndRunsNextJob() async throws {
        let env = try Env(heartbeatMs: 500, budget: 1)
        struct Boom: Error {}
        env.service.registerExecutor(type: .duplicateScan, weight: 1) { job, _ in
            if job.scopeId == "bad" { throw Boom() }
            return "second-ok"
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        let bad = try env.service.create(env.makeParams(type: .duplicateScan, scopeId: "bad"))
        let good = try env.service.create(env.makeParams(type: .duplicateScan, scopeId: "good"))
        await waitUntil {
            (try? env.repo.get(bad.id)?.status == .failed) ?? false &&
            (try? env.repo.get(good.id)?.status == .succeeded) ?? false
        }
        #expect(try env.repo.get(bad.id)?.status == .failed)
        #expect(try env.repo.get(good.id)?.status == .succeeded, "失败必须释放预算让后续任务运行")
        let result: String? = try await env.service.waitForResult(jobId: good.id)
        #expect(result == "second-ok")
    }

    @Test func survivesManyConcurrentJobs() async throws {
        let env = try Env(heartbeatMs: 500, budget: 2)
        let gate = AsyncGate()
        env.service.registerExecutor(type: .checksumBackfill, weight: 1) { job, _ in
            await gate.wait()
            return job.id
        }
        let ids = try (0..<64).map { index in
            try env.service.create(env.makeParams(type: .checksumBackfill, scopeId: "s\(index)")).id
        }
        let rows = JobQueryRows()
        let db = try #require(env.connection.rawHandle)
        let rc = sqlite3_trace_v2(db, UInt32(SQLITE_TRACE_ROW), { _, context, _, _ in
            guard let context else { return 0 }
            Unmanaged<JobQueryRows>.fromOpaque(context).takeUnretainedValue().count.withLock { $0 += 1 }
            return 0
        }, Unmanaged.passUnretained(rows).toOpaque())
        try #require(rc == SQLITE_OK)
        defer {
            withExtendedLifetime(rows) { _ = sqlite3_trace_v2(db, 0, nil, nil) }
            gate.release()
            Task { await env.service.stop() }
        }
        env.service.start()
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 2 })
        gate.release()
        for id in ids {
            let result: String? = try await env.service.waitForResult(jobId: id, timeoutMs: 2_000)
            #expect(result == id)
        }
        let done = try env.repo.list(status: .succeeded, includeCheckpoint: false)
        #expect(done.count == ids.count)
        #expect(done.allSatisfy { $0.attemptCount == 1 })
        // 包括领取、等待、取消检查、终态广播和末次核对。每轮全取队列会超过千行。
        let returned = rows.count.withLock { $0 }
        #expect((ids.count...ids.count * 8).contains(returned))
    }

    // MARK: - 取消

    @Test func cancelsRunningJob() async throws {
        let env = try Env(heartbeatMs: 100)
        let gate = AsyncGate()
        defer { gate.release() }
        env.service.registerExecutor(type: .similarityAnalyze, weight: 1) { _, _ in
            await gate.wait()
            return nil
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        let job = try env.service.create(env.makeParams(type: .similarityAnalyze))
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 1 })
        #expect(try env.repo.get(job.id)?.status == .running)

        #expect(try env.service.cancel(job.id))
        gate.release()

        do {
            let _: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
            Issue.record("应抛 JobCancelledError")
        } catch is JobCancelledError {
            // 预期
        }
        #expect(try env.repo.get(job.id)?.status == .cancelled)
    }

    @Test("重复取消不延长宽限期，强制收尾后仍可重试")
    func cancelGraceForcesCancellingToCancelled() async throws {
        let env = try Env(heartbeatMs: 100, budget: 1, graceMs: 200)
        let gate = AsyncGate()
        defer { gate.release() }
        // 无视取消的执行器：走宽限兜底路径，cancelling 必须能离开。
        env.service.registerExecutor(type: .faceAnalyze, weight: 1) { _, _ in
            await gate.wait()
            return "retried"
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        let job = try env.service.create(env.makeParams(type: .faceAnalyze))
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 1 })
        #expect(try env.service.cancel(job.id))
        #expect(try env.repo.get(job.id)?.status == .cancelling)

        let timer = try #require(env.service.lock.withLock { env.service.cancelGraceTasks[job.id] })
        #expect(try env.service.cancel(job.id), "cancelling 行的重复取消必须幂等受理")
        #expect(env.service.lock.withLock { env.service.cancelGraceTasks[job.id] } == timer)
        do {
            let _: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
            Issue.record("应抛 JobCancelledError")
        } catch is JobCancelledError {
            // 预期
        }
        #expect(try env.repo.get(job.id)?.status == .cancelled, "宽限期到点必须强制收尾为 cancelled")

        // SQL 已取消，第一轮执行器仍在等待。重试须等旧执行器退出并清掉旧结果。
        let hasTask = env.service.lock.withLock { env.service.activeRuns[job.id]?.task != nil }
        try #require(hasTask)
        let retry = Task { try await env.service.retryAfterSettling(job.id) }
        gate.release()
        let retried = try await retry.value
        try #require(retried)
        let result: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
        #expect(result == "retried")
        #expect(try env.repo.get(job.id)?.attemptCount == 2)
    }

    @Test func cancelsQueuedJobAndEmitsRealTerminalFrame() async throws {
        let env = try Env(heartbeatMs: 100, budget: 2)
        let gate = AsyncGate()
        defer { gate.release() }
        env.service.registerExecutor(type: .faceAnalyze, weight: 1) { _, _ in
            await gate.wait()
            return nil
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        let first = try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "s1"))
        let second = try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "s2"))
        let third = try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "s3"))
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 2 })
        #expect(try env.repo.get(third.id)?.status == .queued, "预算占满时第三个任务应排队")

        #expect(try env.service.cancel(third.id))
        await waitUntil {
            env.box.frames.contains { $0.jobId == third.id && $0.status == .cancelled }
        }
        let terminal = env.box.frames.first { $0.jobId == third.id && $0.status == .cancelled }
        #expect(terminal != nil, "queued 取消应补发终态帧")
        #expect(terminal?.update.current == 0 && terminal?.update.total == 0,
                "终态帧进度必须来自真实行（不得伪造 1/1 100%）")

        gate.release()
        let _: Void? = try? await env.service.waitForResult(jobId: first.id, timeoutMs: 2_000)
        let _: Void? = try? await env.service.waitForResult(jobId: second.id, timeoutMs: 2_000)
        do {
            let _: String? = try await env.service.waitForResult(jobId: third.id, timeoutMs: 2_000)
            Issue.record("排队任务取消后 waitForResult 应抛 JobCancelledError")
        } catch is JobCancelledError {
            // 预期
        }
    }

    @Test func queuedCancelResultSurvivesDrainClaimFailure() async throws {
        let env = try Env()
        // 未 start：排队取消登记 JobCancelledError；随后 start 的 drain 不得用
        // 迟到的 leaseLost 覆盖等待者结果。
        let job = try env.service.create(env.makeParams(type: .duplicateScan))
        #expect(try env.service.cancel(job.id))
        env.service.start()
        defer { Task { await env.service.stop() } }
        // 取消已同步改行，单看行状态无法证明调度器已完成本轮扫描。
        await waitUntil { env.service.lock.withLock { !env.service.pumping } }
        do {
            let _: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 500)
            Issue.record("应抛 JobCancelledError")
        } catch is JobCancelledError {
            // 预期
        } catch {
            Issue.record("错误类型漂移：\(error)")
        }
    }

    @Test func cancelledRunningJobReleasesBudget() async throws {
        let env = try Env(heartbeatMs: 100, budget: 1)
        let gate = AsyncGate()
        defer { gate.release() }
        env.service.registerExecutor(type: .faceAnalyze, weight: 1) { _, context in
            await gate.wait()
            try context.throwIfCancelled()
            return nil
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        let first = try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "s1"))
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 1 })
        #expect(try env.service.cancel(first.id))
        gate.release()
        await waitUntil { (try? env.repo.get(first.id)?.status == .cancelled) ?? false }

        let second = try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "s2"))
        let _: Void? = try? await env.service.waitForResult(jobId: second.id, timeoutMs: 2_000)
        #expect(try env.repo.get(second.id)?.status == .succeeded, "取消释放预算后新任务应能运行")
        _ = second
    }

    // MARK: - 心跳

    @Test func heartbeatLeaseLossAbortsRunButKeepsRowRunning() async throws {
        let env = try Env(heartbeatMs: 50, budget: 1)
        let gate = AsyncGate()
        defer { gate.release() }
        let observedAbort = BoolBox()
        env.service.registerExecutor(type: .duplicateScan, weight: 1) { _, context in
            await gate.wait()
            // 等心跳（0 行返回）把中止信号置位：最多 2s，
            // 置位即返回；未置位则窗口结束后照旧断言 aborted == true。
            let aborted = await waitUntilCondition(timeout: 2, interval: 0.005) { context.signal.aborted }
            observedAbort.set(aborted)
            return nil
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        let job = try env.service.create(env.makeParams(type: .duplicateScan))
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 1 })
        // 跨进程租约被夺：0 行返回 = 租约丢失。
        _ = try env.connection.prepare(
            "UPDATE analysis_jobs SET lease_owner = 'thief', updated_at = ? WHERE id = ?"
        ).run([.text(Date().ISO8601Format()), .text(job.id)])

        gate.release()
        await waitUntil { observedAbort.snapshot != nil }
        let aborted = observedAbort.snapshot
        #expect(aborted == true, "心跳 0 行必须在执行器内传播中止")
        #expect(try env.repo.get(job.id)?.status == .running,
                "租约被夺时本执行器不得改写对端行状态")
    }

    @Test func heartbeatSqlErrorDoesNotAbortOrCancelJob() async throws {
        let env = try Env(heartbeatMs: 5, budget: 1)
        let gate = AsyncGate()
        env.service.registerExecutor(type: .duplicateScan, weight: 1) { _, context in
            await gate.wait()
            try context.throwIfCancelled()
            return "completed"
        }
        env.service.start()
        defer {
            gate.release()
            Task { await env.service.stop() }
        }

        let job = try env.service.create(env.makeParams(type: .duplicateScan))
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 1 })
        // RAISE(FAIL) 保留此前的插入。等到第三次失败后的下一次心跳，覆盖租约读回路径。
        try env.connection.exec("""
            CREATE TEMP TABLE attempts (n INTEGER);
            CREATE TEMP TRIGGER heartbeat_fault BEFORE UPDATE OF heartbeat_at ON analysis_jobs
            BEGIN
                INSERT INTO attempts VALUES (1);
                SELECT RAISE(FAIL, 'heartbeat fault');
            END;
            """)
        try #require(try await waitUntilCondition(interval: 0.002) {
            try rowCount(env.connection, "SELECT COUNT(*) FROM attempts") >= 4
        })
        try env.connection.exec("DROP TRIGGER heartbeat_fault")
        gate.release()
        let value: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
        #expect(value == "completed")
        #expect(try env.repo.get(job.id)?.status == .succeeded)
    }

    @Test("终态写入及重试失败时解除等待，保留真实数据库错误，不发布虚假成功帧")
    func terminalWriteFailureReachesWaiter() async throws {
        let env = try Env()
        try env.connection.exec("""
            CREATE TEMP TABLE attempts (n INTEGER);
            CREATE TEMP TRIGGER terminal_fault BEFORE UPDATE OF status ON analysis_jobs
            WHEN NEW.status = 'succeeded' BEGIN
                INSERT INTO attempts VALUES (1);
                SELECT RAISE(FAIL, 'terminal fault');
            END;
            """)
        env.service.registerExecutor(type: .outputRun) { _, _ in "exported" }
        env.service.start()
        defer { Task { await env.service.stop() } }
        let job = try env.service.create(env.makeParams(type: .outputRun))
        do {
            let _: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
            Issue.record("终态未持久化时不能返回成功")
        } catch let JobServiceError.jobFailed(id, message) {
            #expect(id == job.id)
            #expect(message.contains("terminal fault"))
        }
        #expect(try rowCount(env.connection, "SELECT COUNT(*) FROM attempts") == 2)
        #expect(try env.repo.get(job.id)?.status == .running)
        #expect(!env.box.frames.contains { $0.status.isTerminal })

        // 排除旧执行器后模拟租约过期。看门狗自动恢复同一行，新等待者不能读到上轮写库失败。
        try #require(await waitUntilCondition(interval: 0.001) {
            env.service.lock.withLock { env.service.activeRuns.isEmpty }
        })
        try env.connection.exec("""
            DROP TRIGGER terminal_fault;
            UPDATE analysis_jobs SET heartbeat_at = '2020-01-01T00:00:00.000Z';
            """)
        env.service.recoverAndResume()
        let value: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
        #expect(value == "exported")
        let recovered = try #require(try env.repo.get(job.id))
        #expect(recovered.status == .succeeded)
        #expect(recovered.attemptCount == 2)
    }

    // MARK: - 恢复

    @Test func interruptedResumableTypeAutoResumes() async throws {
        let env = try Env(heartbeatMs: 500, budget: 2)
        // 预置：running 行 + 过期心跳（模拟崩溃遗留）。
        let job = try env.service.create(env.makeParams(type: .metadataScan))
        _ = try env.repo.claim(id: job.id, leaseOwner: "dead-process")
        _ = try env.connection.prepare(
            "UPDATE analysis_jobs SET heartbeat_at = '2020-01-01T00:00:00.000Z' WHERE id = ?"
        ).run([.text(job.id)])

        env.service.registerExecutor(type: .metadataScan, weight: 1) { _, _ in "recovered" }
        env.service.start()
        defer { Task { await env.service.stop() } }

        await waitUntil { (try? env.repo.get(job.id)?.status == .succeeded) ?? false }
        let row = try env.repo.get(job.id)
        #expect(row?.status == .succeeded, "interrupted 的可恢复类型必须自动恢复")
        #expect(row?.attemptCount == 2, "自动恢复是一次新认领，attempt_count 递增")
    }

    /// 在同一次启动中加入一个还剩一次重试机会的对照任务。等它完成后检查
    /// 被排除的任务既没排队，也没被认领。若恢复流程根本没跑，对照也会失败。
    private func checkRecoveryExclusion(type: AnalysisJobType, attempts: Int) async throws {
        let env = try Env(maxAutoResume: 3)
        let order = OrderBox()
        for kind in Set([type, .metadataScan]) {
            env.service.registerExecutor(type: kind, weight: 1) { job, _ in
                order.append(job.scopeId)
                return nil
            }
        }
        let excluded = try env.service.create(env.makeParams(type: type, scopeId: "excluded"))
        let control = try env.service.create(env.makeParams(type: .metadataScan, scopeId: "control"))
        for (id, count) in [(excluded.id, attempts), (control.id, 2)] {
            _ = try env.connection.prepare(
                "UPDATE analysis_jobs SET status = 'interrupted', attempt_count = ? WHERE id = ?"
            ).run([.int(Int64(count)), .text(id)])
        }
        env.service.start()
        defer { Task { await env.service.stop() } }
        #expect(try await waitUntilCondition(interval: 0.001) {
            try env.repo.get(control.id)?.status == .succeeded
        })
        #expect(try env.repo.get(control.id)?.attemptCount == 3)
        #expect(order.value == ["control"])
        let row = try #require(try env.repo.get(excluded.id))
        #expect(row.status == .interrupted)
        #expect(row.attemptCount == attempts)
    }

    @Test func nonResumableThumbnailStaysInterrupted() async throws {
        try await checkRecoveryExclusion(type: .thumbnailBuild, attempts: 0)
    }

    @Test(arguments: [3, 5])
    func autoResumeStopsAtAttemptCap(_ attempts: Int) async throws {
        try await checkRecoveryExclusion(type: .metadataScan, attempts: attempts)
    }

    // MARK: - 停机

    @Test("停机中重启不会永久取消旧任务或中断刚领取的新任务")
    func restartsDuringStop() async throws {
        let env = try Env(budget: 1, stopMs: 100)
        let first = AsyncGate(), next = AsyncGate()
        defer {
            first.release()
            next.release()
            Task { await env.service.stop() }
        }
        env.service.registerExecutor(type: .metadataScan) { [weak service = env.service] job, context in
            if job.scopeId == "old" && job.attemptCount == 0 {
                // 精确落在 stop 已经发出中止信号、原执行器尚未退出的窗口。
                context.signal.addHandler { [weak service] in
                    service?.start()
                    first.release()
                }
                await first.wait()
            } else if job.scopeId == "new" {
                await next.wait()
            }
            return job.scopeId
        }
        env.service.start()
        let old = try env.service.create(env.makeParams(type: .metadataScan, scopeId: "old"))
        try #require(await waitUntilCondition(interval: 0.001) { first.waitingCount == 1 })
        let new = try env.service.create(env.makeParams(type: .metadataScan, scopeId: "new", priority: -1))
        await env.service.stop()
        try #require(await waitUntilCondition(interval: 0.001) { next.waitingCount == 1 })
        #expect(try env.repo.get(old.id)?.status == .queued)
        #expect(try env.repo.get(new.id)?.status == .running)
        next.release()
        for job in [new, old] {
            let value: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
            #expect(value == job.scopeId)
        }
        #expect(try env.repo.get(old.id)?.attemptCount == 2)
        #expect(try env.repo.get(new.id)?.attemptCount == 1)
    }

    @Test("同轮停机为运行中和已取消任务分别保留可恢复与不可恢复终态")
    func stoppingPreservesCancellationIntent() async throws {
        let env = try Env(budget: 2, graceMs: 20_000, stopMs: 10)
        let gate = AsyncGate()
        defer { gate.release() }
        env.service.registerExecutor(type: .similarityAnalyze, weight: 1) { _, _ in
            await gate.wait()
            return "late success"
        }
        env.service.start()
        let running = try env.service.create(env.makeParams(type: .similarityAnalyze))
        let cancelling = try env.service.create(env.makeParams(type: .similarityAnalyze, scopeId: "s2"))
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 2 })
        #expect(try env.service.cancel(cancelling.id))
        #expect(try env.repo.get(cancelling.id)?.status == .cancelling)

        // 执行器仍被 gate 挂起，取消宽限期远未到。离开活跃态只能依赖停机兜底。
        await env.service.stop()
        #expect(try env.repo.get(running.id)?.status == .interrupted)
        #expect(try env.repo.get(cancelling.id)?.status == .cancelled)
        gate.release()
        try #require(await waitUntilCondition(interval: 0.001) {
            env.service.lock.withLock { env.service.activeRuns.isEmpty }
        })
        // 迟到的执行结果不能覆盖真实终态或重复发布。
        let terminal = env.box.frames.filter { $0.status.isTerminal }
        #expect(terminal.filter { $0.jobId == running.id }.map(\.status) == [.interrupted])
        #expect(terminal.filter { $0.jobId == cancelling.id }.map(\.status) == [.cancelled])
    }

    enum Requeue: Sendable { case restart, restartAfterWriteFailure, retry, retryAndCancel, retryBeforePublication }

    @Test("同一行重新排队后，旧执行器退出不能唤醒新等待者",
          arguments: [Requeue.restart, .restartAfterWriteFailure, .retry, .retryAndCancel, .retryBeforePublication])
    func lateExitAfterRequeue(_ path: Requeue) async throws {
        let env = try Env(budget: 1, graceMs: 5, stopMs: 5)
        let gate = AsyncGate()
        env.service.registerExecutor(type: .metadataScan) { _, _ in
            await gate.wait()
            return "indexed"
        }
        env.service.start()
        defer {
            gate.release()
            Task { await env.service.stop() }
        }
        let job = try env.service.create(env.makeParams(type: .metadataScan))
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 1 })
        if path == .restartAfterWriteFailure {
            try env.connection.exec("""
                CREATE TEMP TRIGGER stop_fault BEFORE UPDATE OF status ON analysis_jobs
                WHEN NEW.status = 'interrupted' BEGIN SELECT RAISE(ABORT, 'stop fault'); END
                """)
            await env.service.stop()
            try #require(try env.repo.get(job.id)?.status == .running)
            try env.connection.exec("DROP TRIGGER stop_fault")
            env.service.start()
        } else if path == .restart {
            await env.service.stop()
            try #require(try env.repo.get(job.id)?.status == .interrupted)
            env.service.start()
        } else if path == .retryBeforePublication {
            // 模拟终态 UPDATE 已可见，执行器仍在记录日志，旧的等待者尚未收到失败。
            let oldClient = Task { () throws -> String? in
                try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
            }
            defer { oldClient.cancel() }
            try #require(await waitUntilCondition(interval: 0.001) {
                env.service.lock.withLock { env.service.resultWaiters[job.id]?.count == 1 }
            })
            try #require(try env.repo.finish(id: job.id, leaseOwner: env.service.leaseOwner,
                                             status: .failed, error: ("worker_error", "first failure")))
            try #require(try env.service.retry(job.id))
            env.service.completeResult(id: job.id, error: JobServiceError.jobFailed(job.id, "first failure"))
            do {
                _ = try await oldClient.value
                Issue.record("重试不能吞掉第一轮失败")
            } catch let JobServiceError.jobFailed(_, message) {
                #expect(message == "first failure")
            }
            try #require(env.service.lock.withLock { env.service.completedResults[job.id] == nil })
        } else {
            try #require(try env.service.cancel(job.id))
            do {
                let _: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
                Issue.record("第一轮必须被取消")
            } catch is JobCancelledError {}
            try #require(try env.service.retry(job.id))
        }
        // 旧执行器仍占用唯一槽位。先让同 ID 的第二轮登记等待，再让旧执行器退出。
        if path != .restartAfterWriteFailure {
            try #require(try env.repo.get(job.id)?.status == .queued)
        }
        let client = Task { () throws -> String? in
            try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
        }
        defer { client.cancel() }
        try #require(await waitUntilCondition(interval: 0.001) {
            env.service.lock.withLock { env.service.resultWaiters[job.id]?.count == 1 }
        })
        if path == .retryAndCancel {
            try #require(try env.service.cancel(job.id))
            do {
                _ = try await client.value
                Issue.record("排队中的第二轮必须被取消")
            } catch is JobCancelledError {}
            #expect(try env.repo.get(job.id)?.attemptCount == 1)
        } else {
            gate.release()
            #expect(try await client.value == "indexed")
            #expect(try env.repo.get(job.id)?.attemptCount == 2)
        }
    }

    // MARK: - 清理与等待

    @Test func clearCompletedOnlyRemovesSucceededByDefault() throws {
        let env = try Env()
        let scan = try env.service.create(env.makeParams(type: .metadataScan, scopeId: "scan"))
        let export = try env.service.create(env.makeParams(type: .outputRun, scopeId: "export"))
        let dup = try env.service.create(env.makeParams(type: .duplicateScan, scopeId: "dup"))
        let failed = try env.service.create(env.makeParams(type: .qualityScore, scopeId: "failed"))
        _ = try env.connection.prepare(
            "UPDATE analysis_jobs SET status = 'succeeded' WHERE scope_id IN ('scan', 'export', 'dup')"
        ).run()
        _ = try env.connection.prepare(
            "UPDATE analysis_jobs SET status = 'failed', error_message = 'keep-me' WHERE scope_id = 'failed'"
        ).run()

        let cleared = try env.service.clearCompleted()
        #expect(cleared == 1, "默认只清成功终态且保护阶段证据，实际 \(cleared)")
        #expect(try env.repo.get(scan.id) != nil)
        #expect(try env.repo.get(export.id) != nil)
        #expect(try env.repo.get(dup.id) == nil)
        #expect(try env.repo.get(failed.id)?.errorMessage == "keep-me", "失败原因不得被顺手删除")

        let clearedFailed = try env.service.clearCompleted(statuses: [.failed])
        #expect(clearedFailed == 1)
        #expect(try env.repo.get(failed.id) == nil, "显式点名失败终态才允许删除")
    }

    @Test func retryRequeuesFailedJob() async throws {
        let env = try Env()
        env.service.start()
        defer { Task { await env.service.stop() } }

        let job = try env.service.create(env.makeParams(type: .duplicateScan))
        _ = try env.repo.claim(id: job.id, leaseOwner: env.service.leaseOwner)
        _ = try env.repo.finish(id: job.id, leaseOwner: env.service.leaseOwner, status: .failed, error: ("worker_error", "boom"))
        #expect(try env.repo.get(job.id)?.status == .failed)
        #expect(try env.service.retry(job.id))
        #expect(try env.repo.get(job.id)?.status == .queued)
    }

    @Test func waitForResultHandlesPersistedTerminalStates() async throws {
        let env = try Env()
        env.service.start()
        defer { Task { await env.service.stop() } }

        let failed = try env.service.create(env.makeParams(type: .qualityScore))
        _ = try env.repo.claim(id: failed.id, leaseOwner: env.service.leaseOwner)
        _ = try env.repo.finish(
            id: failed.id, leaseOwner: env.service.leaseOwner, status: .failed,
            error: ("SCAN_READ_FAILED", "boom"))
        do {
            let _: String? = try await env.service.waitForResult(jobId: failed.id, timeoutMs: 500)
            Issue.record("失败终态应抛错")
        } catch let JobServiceError.jobFailed(id, message) {
            #expect(id == failed.id)
            #expect(message.contains("boom"))
        }

        let interrupted = try env.service.create(env.makeParams(type: .qualityScore, scopeId: "s4"))
        _ = try env.connection.prepare("UPDATE analysis_jobs SET status = 'interrupted', error_message = 'worker_lost' WHERE id = ?")
            .run([.text(interrupted.id)])
        do {
            let _: String? = try await env.service.waitForResult(jobId: interrupted.id, timeoutMs: 500)
            Issue.record("中断终态应抛错")
        } catch let JobServiceError.jobFailed(id, message) {
            #expect(id == interrupted.id)
            #expect(message == "worker_lost")
        }

        let cancelled = try env.service.create(env.makeParams(type: .qualityScore, scopeId: "s2"))
        _ = try env.repo.claim(id: cancelled.id, leaseOwner: env.service.leaseOwner)
        _ = try env.repo.finish(id: cancelled.id, leaseOwner: env.service.leaseOwner, status: .cancelled)
        do {
            let _: String? = try await env.service.waitForResult(jobId: cancelled.id, timeoutMs: 500)
            Issue.record("取消终态应抛 JobCancelledError")
        } catch is JobCancelledError {
            // 预期
        }

        let done = try env.service.create(env.makeParams(type: .qualityScore, scopeId: "s3"))
        _ = try env.repo.claim(id: done.id, leaseOwner: env.service.leaseOwner)
        _ = try env.repo.finish(id: done.id, leaseOwner: env.service.leaseOwner, status: .succeeded)
        let value: String? = try await env.service.waitForResult(jobId: done.id, timeoutMs: 500)
        #expect(value == nil)

        do {
            let _: String? = try await env.service.waitForResult(jobId: "nope", timeoutMs: 500)
            Issue.record("不存在任务应抛错")
        } catch let JobServiceError.jobNotFound(id) {
            #expect(id == "nope")
        }
    }

    @Test func waitForResultTimesOutForPendingJob() async throws {
        let env = try Env()
        env.service.start()
        defer { Task { await env.service.stop() } }

        let job = try env.service.create(env.makeParams(type: .thumbnailBuild))
        do {
            let _: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 20)
            Issue.record("应超时")
        } catch let JobServiceError.waitForResultTimeout(id) {
            #expect(id == job.id)
        }
    }

    @Test("取消单个等待端不影响其他等待端，成功或失败都回收超时任务", arguments: [true, false])
    func settlementCancelsResultTimeouts(succeeds: Bool) async throws {
        let env = try Env()
        let gate = AsyncGate()
        env.service.registerExecutor(type: .duplicateScan, weight: 1) { _, _ in
            await gate.wait()
            if !succeeds { throw DuplicateServiceError.scanBusy }
            return "done"
        }
        env.service.start()
        defer {
            gate.release()
            Task { await env.service.stop() }
        }
        let job = try env.service.create(env.makeParams(type: .duplicateScan))
        let clients = (0..<3).map { _ in
            Task { () throws -> String? in
                // 此处验证结算会取消计时器，让超时上限覆盖并行负载下的注册时间。
                try await env.service.waitForResult(jobId: job.id, timeoutMs: 10_000)
            }
        }
        let registered = await waitUntilCondition(interval: 0.002) {
            env.service.lock.withLock { env.service.resultWaiters[job.id]?.count == clients.count }
        }
        try #require(registered)
        let timers = env.service.lock.withLock {
            (env.service.resultWaiters[job.id] ?? [:]).values.map(\.timeoutTask)
        }
        #expect(timers.count == clients.count)
        // 取消一个等待端不应取消实际工作，其他等待端仍能收到原始结果。
        clients[0].cancel()
        do {
            _ = try await clients[0].value
            Issue.record("已取消的等待端不能成功")
        } catch is CancellationError {}
        #expect(env.service.lock.withLock { env.service.resultWaiters[job.id]?.count == 2 })
        gate.release()
        for client in clients.dropFirst() {
            let result = await client.result
            if succeeds {
                #expect(try result.get() == "done")
            } else if case .failure(let error) = result {
                #expect(error is DuplicateServiceError)
            } else {
                Issue.record("执行器失败必须传给等待者")
            }
        }
        let allCancelled = timers.allSatisfy { $0.isCancelled }
        #expect(allCancelled)
        #expect(env.service.lock.withLock { env.service.resultWaiters[job.id] == nil })
    }

    @Test("已经取消的等待端不应登记定时器或取消排队任务")
    func alreadyCancelledClientDoesNotJoinJob() async throws {
        let env = try Env()
        let job = try env.service.create(env.makeParams(type: .outputRun))
        let gate = AsyncGate()
        let client = Task { () throws -> String? in
            await gate.wait()
            return try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
        }
        client.cancel()
        gate.release()
        do {
            _ = try await client.value
            Issue.record("已取消等待端必须抛 CancellationError")
        } catch is CancellationError {}
        #expect(env.service.lock.withLock { env.service.resultWaiters.isEmpty })
        #expect(try env.repo.get(job.id)?.status == .queued)
    }

    @Test func waitForResultReturnsImmediatelyForCompletedButUntakenResult() async throws {
        let env = try Env()
        env.service.registerExecutor(type: .duplicateScan, weight: 1) { _, _ in "early-result" }
        env.service.start()
        defer { Task { await env.service.stop() } }
        let job = try env.service.create(env.makeParams(type: .duplicateScan))
        await waitUntil { (try? env.repo.get(job.id)?.status == .succeeded) ?? false }

        // 结果已登记但尚未被取走：必须立即返回而非等到超时。
        let value: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 500)
        #expect(value == "early-result")
    }

    @Test func throttlesProgressAndFlushesCheckpoint() async throws {
        let env = try Env()
        env.service.registerExecutor(type: .thumbnailBuild, weight: 1) { _, context in
            for i in 1...5 {
                context.updateProgress(JobProgressUpdate(current: i, total: 10))
            }
            context.updateCheckpoint(["phase": .string("t1")])
            try context.throwIfCancelled()
            return nil
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        let job = try env.service.create(env.makeParams(type: .thumbnailBuild))
        let _: Void? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)

        let persisted = try env.repo.get(job.id)
        #expect(persisted?.progressCurrent == 5)
        #expect(persisted?.checkpoint["phase"] == .string("t1"))
        let frames = env.box.frames.filter { $0.jobId == job.id }
        #expect(frames.contains { $0.update.checkpoint?["phase"] == .string("t1") })
        #expect(frames.count <= 8, "250ms 节流窗口内应合并上报，实际 \(frames.count)")
    }

    @Test("停机入队不执行，启动后索引失败可从检查点重试并更新工作区")
    func stoppedServiceDoesNotDrain() async throws {
        let env = try Env()
        let db = env.connection
        try insertSession(db, "s1")
        let workspace = WorkspaceStatusService(
            sessionRepo: SessionRepo(connection: db), photoRepo: PhotoRepo(connection: db),
            jobRepo: env.repo, deliverySummary: DeliverySummaryQuery(connection: db))
        env.service.registerExecutor(type: .metadataScan) { job, context in
            if job.checkpoint["cursor"] == nil {
                context.updateCheckpoint(["cursor": .string("resume")])
                throw JobServiceError.jobFailed(job.id, "scan failed")
            }
            return job.checkpoint["cursor"]?.stringValue
        }
        let params = env.makeParams(type: .metadataScan)
        let job = try env.service.create(params)
        #expect(try env.service.create(params).id == job.id)
        #expect(env.service.lock.withLock { !env.service.pumping && env.service.activeRuns.isEmpty })
        #expect(try env.repo.get(job.id)?.status == .queued)
        #expect(try workspace.getStatus(sessionId: "s1")?.indexing.status == .active)

        env.service.start()
        defer { Task { await env.service.stop() } }
        do {
            let _: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
            Issue.record("首次索引应失败")
        } catch let JobServiceError.jobFailed(id, _) {
            #expect(id == job.id)
        }
        let failed = try #require(try workspace.getStatus(sessionId: "s1"))
        #expect(failed.failedJobs.map(\.id) == [job.id])
        #expect(failed.indexing.status == .failed)
        try #require(try await env.service.retryAfterSettling(job.id))
        let value: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
        #expect(value == "resume")
        #expect(try env.repo.get(job.id)?.attemptCount == 2)
        #expect(try env.service.clearCompleted() == 0)
        let indexed = try #require(try workspace.getStatus(sessionId: "s1"))
        #expect(indexed.stage == .indexed)
        #expect(indexed.failedJobs.isEmpty)
    }

    // MARK: - 批量取消 / 幂等取消 / 跨进程取消 / 停机兜底

    /// cancelScope 必须同时匹配 type 与 scopeId：变异「去掉 scopeId 比较」可杀。
    @Test func cancelScopeMatchesBothTypeAndScopeId() throws {
        let env = try Env()
        // 未 start：三行都停在 queued，取消路径无需执行器参与。
        let sameTypeSameScope = try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "s1"))
        let sameTypeOtherScope = try env.service.create(env.makeParams(type: .faceAnalyze, scopeId: "s2"))
        let otherTypeSameScope = try env.service.create(env.makeParams(type: .metadataScan, scopeId: "s1"))

        let cancelled = try env.service.cancelScope(type: .faceAnalyze, scopeId: "s1")

        #expect(cancelled == 1, "只应命中同类型同 scope 的一行，实际 \(cancelled)")
        #expect(try env.repo.get(sameTypeSameScope.id)?.status == .cancelled)
        #expect(try env.repo.get(sameTypeOtherScope.id)?.status == .queued, "同类型不同 scope 不得被取消")
        #expect(try env.repo.get(otherTypeSameScope.id)?.status == .queued, "不同类型同 scope 不得被取消")
    }

    @Test("执行器返回或终态重试前的跨进程取消都必须生效", arguments: [false, true], [false, true])
    func databaseOnlyCancellationWins(duringRetry: Bool, executorFails: Bool) async throws {
        let env = try Env(heartbeatMs: 100, budget: 1)
        let gate = AsyncGate()
        defer { gate.release() }
        env.service.registerExecutor(type: .duplicateScan, weight: 1) { job, _ in
            await gate.wait()
            if executorFails { throw JobServiceError.jobFailed(job.id, "late failure") }
            return "late-ok"
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        let job = try env.service.create(env.makeParams(type: .duplicateScan))
        try #require(await waitUntilCondition(interval: 0.001) { gate.waitingCount == 1 })
        // 对端/第二实例只把行改成 cancelling，本进程的 AbortSignal 不会置位。
        if duringRetry {
            // RAISE(FAIL) 保留触发器内的更新，模拟最后一次取消检查通过后，
            // 首次终态写入失败，重试前取消请求已落盘。
            try env.connection.exec("""
                CREATE TEMP TRIGGER cancel_before_retry BEFORE UPDATE OF status ON analysis_jobs
                WHEN OLD.status = 'running' AND NEW.status IN ('succeeded', 'failed')
                BEGIN
                  UPDATE analysis_jobs SET status = 'cancelling' WHERE id = OLD.id;
                  SELECT RAISE(FAIL, 'terminal fault');
                END
                """)
        } else {
            #expect(try env.repo.requestCancel(job.id) == .cancellationRequested)
        }

        gate.release()
        do {
            let _: String? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
            Issue.record("跨进程取消应抛 JobCancelledError")
        } catch is JobCancelledError {
            // 预期
        }
        #expect(try env.repo.get(job.id)?.status == .cancelled)
    }

    /// 进度节流是合并语义，不只是「上限不为零」：一个节流窗口内的 100 次上报
    /// 必须合并成极少数帧。变异「progressWriteIntervalMs 250 → 0」可杀。
    @Test func progressFloodIsCoalescedByThrottle() async throws {
        let env = try Env()
        env.service.registerExecutor(type: .thumbnailBuild, weight: 1) { _, context in
            for i in 1...100 {
                context.updateProgress(JobProgressUpdate(current: i, total: 200))
            }
            return nil
        }
        env.service.start()
        defer { Task { await env.service.stop() } }

        let job = try env.service.create(env.makeParams(type: .thumbnailBuild))
        let _: Void? = try await env.service.waitForResult(jobId: job.id, timeoutMs: 2_000)
        // 等终态帧落盒（completeResult 先唤醒等待者，emitTerminal 紧随其后）。
        #expect(await waitUntilCondition(interval: 0.001) {
            env.box.frames.contains { $0.jobId == job.id && $0.status == .succeeded }
        })

        let frames = env.box.frames.filter { $0.jobId == job.id && $0.update.current != nil }
        #expect(frames.count <= 5, "同一节流窗口内 100 次上报必须合并成极少帧（≤5），实际 \(frames.count)")
        #expect(try env.repo.get(job.id)?.progressCurrent == 100, "合并后最新进度仍必须落库")
    }

    /// 注入的 leaseTimeoutMs 必须真的传到 recoverStale：租约 50ms 时，一个刚写过
    /// 心跳、但租约属于已死进程的 running 行，启动回收后也必须变 interrupted。
    /// 变异「recoverStale(leaseTimeoutMs:) 传常量/默认值」可杀。
    @Test func recoverStaleUsesInjectedLeaseTimeout() async throws {
        let env = try Env(leaseMs: 50)
        let job = try env.service.create(env.makeParams(type: .thumbnailBuild))
        #expect(try env.repo.claim(id: job.id, leaseOwner: "dead-process"))
        // 预置 200ms 前的心跳。默认 30s 租约仍有效，注入的 50ms 租约已过期。
        let recent = isoString(Date().addingTimeInterval(-0.2))
        _ = try env.connection.prepare("UPDATE analysis_jobs SET heartbeat_at = ? WHERE id = ?")
            .run([.text(recent), .text(job.id)])
        #expect(try env.repo.recoverStale(leaseTimeoutMs: 30_000) == 0)

        env.service.start()
        defer { Task { await env.service.stop() } }

        await waitUntil(timeoutMs: 3_000) { (try? env.repo.get(job.id)?.status == .interrupted) ?? false }
        #expect(try env.repo.get(job.id)?.status == .interrupted,
                "leaseTimeoutMs=50ms 时必须回收心跳过期的 running 行")
    }
}
