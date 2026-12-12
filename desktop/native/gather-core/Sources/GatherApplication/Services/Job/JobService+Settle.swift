// desktop/native/gather-core/Sources/GatherApplication/Services/Job/JobService+Settle.swift
// 角色：结果等待与终态收尾（settle、first-wins 结果登记、终态/进度帧）。
import Foundation
import GatherPersistence
import GatherProtocol

extension JobService {

    // MARK: - 结果等待

    /// 调用方取消只解除自身等待。取消共享的后台任务必须显式调用 cancel。
    public func waitForResult<T>(jobId: String, timeoutMs: Int64? = nil) async throws -> T? {
        try Task.checkCancellation()
        if let cached = lock.withLock({ completedResults[jobId] }) {
            return try cached.result.get().value as? T
        }
        guard let job = try repo.get(jobId, includeCheckpoint: false) else {
            throw JobServiceError.jobNotFound(jobId)
        }
        let token = UUID()
        let result: JobResultValue = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let immediate = registerWaiter(
                    job: job, token: token, continuation: continuation,
                    timeout: timeoutMs ?? Self.waitForResultTimeoutMs
                ) {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.endWait(jobId: jobId, token: token, error: CancellationError())
        }
        return result.value as? T
    }

    private func registerWaiter(
        job: AnalysisJobData, token: UUID, continuation: CheckedContinuation<JobResultValue, Error>, timeout: Int64
    ) -> Result<JobResultValue, Error>? {
        lock.lock()
        defer { lock.unlock() }
        // 取消可能早于登记。检查、读取已发布结果和登记须与 onCancel、终态发布互斥。
        if Task.isCancelled { return .failure(CancellationError()) }
        let id = job.id
        if let cached = completedResults[id] { return cached.result }
        // 本地执行器写入 SQL 终态后还要发布内存结果。在这段窗口内继续等待，
        // 避免调用方把刚成功的导出误报为结果缺失。
        let run = activeRuns[id]
        let publishing = job.leaseOwner == leaseOwner && run?.task != nil && run?.resultPublished == false
        if job.status.isTerminal && !publishing { return Self.persistedResult(job) }
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(timeout)) } catch { return }
            self?.endWait(jobId: id, token: token, error: JobServiceError.waitForResultTimeout(id))
        }
        resultWaiters[id, default: [:]][token] = Waiter(continuation: continuation, timeoutTask: timer)
        return nil
    }

    private func endWait(jobId: String, token: UUID, error: Error) {
        let waiter = lock.withLock {
            let removed = resultWaiters[jobId]?.removeValue(forKey: token)
            if resultWaiters[jobId]?.isEmpty == true { resultWaiters.removeValue(forKey: jobId) }
            return removed
        }
        waiter?.timeoutTask.cancel()
        waiter?.continuation.resume(throwing: error)
    }

    /// 终态收尾：先写库（原子条件 UPDATE），成功才登记结果并广播真实终态帧。
    ///
    /// round-4：改为 async —— 瞬时写失败的重试等待从 `Thread.sleep` 改为
    /// `Task.sleep`，不再阻塞 Swift 并发协作线程池（旧实现会卡住整个线程 200ms）。
    func settle(job: AnalysisJobData, outcome: Result<Any?, Error>, controller: JobAbortSignal) async {
        let value: Any?
        let error: Error?
        switch outcome {
        case .success(let result):
            value = result
            error = nil
        case .failure(let resultError):
            value = nil
            error = resultError
        }
        var cancelled = controller.aborted
        if let error, error is JobCancelledError { cancelled = true }
        let run = lock.withLock { activeRuns[job.id] }
        // 宽限期到点已被强制收尾的执行器只归还预算，不再写库或上报租约丢失。
        guard run?.resultPublished != true else { return }

        if let error, !cancelled {
            let message = String(describing: error)
            // 优先取类型化错误码（PersistenceError.detail 非空时 description 是 "CODE: detail"，
            // 纯字符串等值匹配会退化为 worker_error）。
            let code = (error as? CodedError)?.code.rawValue
                ?? Self.gatherErrorCode(from: message)
                ?? "worker_error"
            switch await writeTerminal({
                try repo.finish(id: job.id, leaseOwner: leaseOwner, status: .failed, error: (code, message))
            }) {
            case .written:
                // WP7b：失败终态是排障入口——warn 带 phase + 错误码/原因。
                Self.logJob(
                    job.id,
                    "event=terminal phase=terminal status=failed "
                        + "type=\(job.type.rawValue) \(runDurationField(id: job.id)) "
                        + "reason=\(code): \(message)",
                    level: .warn)
                completeResult(id: job.id, error: error)
                emitTerminal(id: job.id)
            case .missed:
                await finishAfterMiss(job)
            case .failed(let writeError):
                reportTerminalWriteFailure(jobId: job.id, error: writeError)
            }
            return
        }

        if cancelled {
            // 应用停机导致的取消不是用户取消 → interrupted，供下次启动恢复。
            if run?.stopRequested == true {
                switch await writeTerminal({ try repo.interrupt(id: job.id, leaseOwner: leaseOwner) }) {
                case .written:
                    // 超时兜底写失败时，旧执行器可能直到重启后才退出。此时按原恢复策略
                    // 重新排队，不能用上一轮的停机结果结束新一轮的等待。
                    if lock.withLock({ !stopped }) {
                        resumeInterruptedForRegisteredTypes()
                        if (try? repo.get(job.id, includeCheckpoint: false)?.status) == .queued { return }
                    }
                    Self.logJob(
                        job.id,
                        "event=terminal phase=terminal status=interrupted "
                            + "type=\(job.type.rawValue) \(runDurationField(id: job.id)) "
                            + "reason=application-stopped",
                        level: .info)
                    completeResult(id: job.id, error: JobServiceError.jobFailed(job.id, "Application stopped during execution"))
                    emitTerminal(id: job.id)
                case .missed:
                    await finishAfterMiss(job)
                case .failed(let writeError):
                    reportTerminalWriteFailure(jobId: job.id, error: writeError)
                }
                return
            }
            await finishCancellation(job)
            return
        }

        switch await writeTerminal({
            try repo.finish(id: job.id, leaseOwner: leaseOwner, status: .succeeded)
        }) {
        case .written:
            Self.logJob(
                job.id,
                "event=terminal phase=terminal status=succeeded "
                    + "type=\(job.type.rawValue) \(runDurationField(id: job.id))",
                level: .info)
            completeResult(id: job.id, value: value)
            emitTerminal(id: job.id)
        case .missed:
            await finishAfterMiss(job)
        case .failed(let writeError):
            reportTerminalWriteFailure(jobId: job.id, error: writeError)
        }
    }

    // 最后一次检查至提交（包括重试）期间，对端可能已取得取消权。
    private func finishAfterMiss(_ job: AnalysisJobData) async {
        if let current = try? repo.get(job.id, includeCheckpoint: false),
           current.leaseOwner == leaseOwner, current.status == .cancelling {
            await finishCancellation(job)
        } else {
            finishMiss(id: job.id)
        }
    }

    private func finishCancellation(_ job: AnalysisJobData) async {
        switch await writeTerminal({
            try repo.finish(id: job.id, leaseOwner: leaseOwner, status: .cancelled)
        }) {
        case .written:
            // P2：取消终态必须带 reason（与 queued-cancel/cancel-grace/
            // application-stopped 的既有口径一致）。
            Self.logJob(
                job.id,
                "event=terminal phase=terminal status=cancelled "
                    + "type=\(job.type.rawValue) \(runDurationField(id: job.id)) "
                    + "reason=cancel-grace",
                level: .info)
            completeResult(id: job.id, error: JobCancelledError())
            emitTerminal(id: job.id)
        case .missed:
            finishMiss(id: job.id)
        case .failed(let writeError):
            reportTerminalWriteFailure(jobId: job.id, error: writeError)
        }
    }

    /// 终态写结果：写成功 / 条件 UPDATE 0 行 / 数据库错误（三者语义不同）。
    private enum TerminalWriteOutcome {
        case written
        case missed
        case failed(Error)
    }

    /// 写终态：SQL 错误与 0 行必须分开（P1）。瞬时错误重试一次；仍失败返回
    /// .failed，由调用方保留真实错误并显式上报，不再伪装成 leaseLost。
    ///
    /// round-4：重试等待由阻塞式 `Thread.sleep(0.2)` 改为 `Task.sleep(for: .milliseconds(200))`。
    /// 语义（等 200ms → 原样重试一次、仍失败才返回 .failed）不变；评审 R5-04 修正：
    /// 取消时也不跳过等待（停机时 DB 写锁最紧张，保留旧实现的重试节奏）。
    private func writeTerminal(_ body: () throws -> Bool) async -> TerminalWriteOutcome {
        do {
            return try body() ? .written : .missed
        } catch {
            // 评审 R5-04：Task.sleep 在任务已取消时会立即抛出，会把旧实现的
            // 「停机路径也等满 200ms 再重试」变成「立即重试」。detached 任务不受
            // 父任务取消影响，严格保持「等 200ms → 重试一次」的旧语义而不阻塞线程池。
            await Task.detached(priority: .utility) {
                try? await Task.sleep(for: .milliseconds(200))
            }.value
            do {
                return try body() ? .written : .missed
            } catch let retryError {
                return .failed(retryError)
            }
        }
    }

    /// 终态写失败：记录 error 日志并解除等待者；不广播终态帧（库里仍是 running，
    /// 广播会让 UI 与 DB 分叉）。行由看门狗在租约超时后按既有策略处理。
    private func reportTerminalWriteFailure(jobId: String, error: Error) {
        Self.logJob(
            jobId,
            "event=terminal phase=terminal status=terminal-write-failed "
                + "\(runDurationField(id: jobId)) reason=\(error)",
            level: .error)
        completeResult(
            id: jobId,
            error: JobServiceError.jobFailed(jobId, "terminal state not persisted: \(error)"))
    }

    /// 条件 UPDATE 未命中：行已不由本租约持有（对端已迁移/删除）。
    /// 只登记等待者结果（first-wins，不覆盖已有终态），不广播终态帧。
    private func finishMiss(id: String) {
        Self.logJob(
            id,
            "event=terminal phase=terminal status=lease-lost "
                + "\(runDurationField(id: id)) reason=conditional-update-missed",
            level: .warn)
        completeResult(id: id, error: JobServiceError.leaseLost(id))
    }

    // MARK: - 结果与事件

    private static func persistedResult(_ job: AnalysisJobData) -> Result<JobResultValue, Error> {
        if job.status == .succeeded { return .success(JobResultValue(value: nil)) }
        if job.status == .cancelled { return .failure(JobCancelledError()) }
        let message = job.errorMessage.isEmpty ? "Analysis job \(job.status.rawValue)" : job.errorMessage
        return .failure(JobServiceError.jobFailed(job.id, message))
    }

    /// 同步重试可以在 SQL 终态已可见、执行器还未通知等待者时到达。
    /// 此时先按持久化的失败结束上一轮，再让 retry 清空该行的错误信息。
    func publishPendingFailureBeforeRetry(_ id: String) throws -> Bool {
        guard let run = lock.withLock({ activeRuns[id] }), !run.resultPublished else { return true }
        guard let row = try repo.get(id, includeCheckpoint: false),
              row.status.isTerminal, row.status != .succeeded else { return false }
        registerResult(id: id, result: Self.persistedResult(row), expectedController: run.controller)
        return true
    }

    func completeResult(id: String, value: Any?) {
        registerResult(id: id, result: .success(JobResultValue(value: value)))
    }

    func completeResult(id: String, error: Error) {
        registerResult(id: id, result: .failure(error))
    }

    /// 排队中的重试可单独取消，此时占用槽位的仍可能是上一轮执行器。
    func completeQueuedCancellation(id: String) {
        registerResult(id: id, result: .failure(JobCancelledError()), queued: true)
    }

    /// 同一执行槽位只允许发布一次。强制收尾可能发生在 settle 等待写入重试时，
    /// 即便原缓存已被 retry 或自动恢复清除，也不能让旧结果唤醒新一轮等待者。
    private func registerResult(
        id: String, result: Result<JobResultValue, Error>, queued: Bool = false,
        expectedController: JobAbortSignal? = nil
    ) {
        let expiry = Self.nowMs() + JobService.completedResultTtlMs
        lock.lock()
        if completedResults[id] != nil || (!queued && activeRuns[id]?.resultPublished == true)
            || (expectedController != nil && activeRuns[id]?.controller !== expectedController) {
            lock.unlock()
            return
        }
        if !queued { activeRuns[id]?.resultPublished = true }
        completedResults[id] = CompletedResult(result: result, expiresAt: expiry)
        let waiters = resultWaiters.removeValue(forKey: id)
        lock.unlock()
        waiters?.values.forEach { waiter in
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(with: result)
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(JobService.completedResultTtlMs))
            guard let self else { return }
            self.expireCompletedResultIfDue(id: id)
        }
    }

    private func expireCompletedResultIfDue(id: String) {
        lock.lock()
        defer { lock.unlock() }
        if let entry = completedResults[id], entry.expiresAt <= Self.nowMs() {
            completedResults.removeValue(forKey: id)
        }
    }

    func emitProgress(job: AnalysisJobData, update: JobProgressUpdate) {
        lock.lock()
        let sink = progressSink
        lock.unlock()
        sink?(job, update)
    }

    /// 终态帧：payload 与进度必须来自持久行的真实执行结果（不再用期望状态拼 1/1）。
    func emitTerminal(id: String) {
        guard let latest = try? repo.get(id), latest.status.isTerminal else { return }
        let message: String?
        if !latest.errorMessage.isEmpty {
            message = latest.errorMessage
        } else if !latest.progressMessage.isEmpty {
            message = latest.progressMessage
        } else {
            message = nil
        }
        emitProgress(job: latest, update: JobProgressUpdate(
            current: latest.progressCurrent,
            total: latest.progressTotal,
            phase: latest.progressMessage.isEmpty ? nil : latest.progressMessage,
            message: message,
            checkpoint: latest.checkpoint))
    }
}
