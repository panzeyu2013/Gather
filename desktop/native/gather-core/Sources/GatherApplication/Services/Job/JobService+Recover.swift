// desktop/native/gather-core/Sources/GatherApplication/Services/Job/JobService+Recover.swift
// 角色：恢复与兜底（watchdog 回收 stale/自动恢复、取消宽限、停机强制迁移、宽限任务登记）。
import Foundation
import GatherPersistence
import GatherProtocol

extension JobService {

    // MARK: - 恢复

    /// 看门狗：回收 stale 租约 → 按类型策略自动恢复 interrupted → 驱动队列。
    func recoverAndResume() {
        // P1（复审）：看门狗不得回收**本进程仍在执行**的 job。长事务饿死心跳 >leaseTimeout
        // 时，旧实现会把自己判成 worker_lost → abort → 重跑；这里用内存中的 activeRuns
        // 排除（崩溃重启后 activeRuns 为空，跨进程恢复不受影响）。
        lock.lock()
        let activeIds = Array(activeRuns.keys)
        lock.unlock()
        _ = try? repo.recoverStale(leaseTimeoutMs: Int(leaseTimeoutMs), excludingJobIds: activeIds)
        resumeInterruptedForRegisteredTypes()
        pump()
    }

    func resumeInterruptedForRegisteredTypes() {
        lock.lock()
        let running = !stopped
        let types = executors
            .filter { $0.value.autoResume && !JobService.nonAutoResumableTypes.contains($0.key) }
            .map(\.key)
            .sorted { $0.rawValue < $1.rawValue }
        lock.unlock()
        guard running, !types.isEmpty,
              let resumed = try? repo.resumeInterrupted(types: types, maxAttempts: maxAutoResumeAttempts),
              resumed > 0 else { return }

        // 自动恢复保留同一行 ID。等待者可能在任务重新获准执行前到达。
        // 只清理查询队列前就存在的结果，不能误删并发发布的新结果。
        let previous = lock.withLock { completedResults }
        guard !previous.isEmpty, let queued = try? repo.list(status: .queued, includeCheckpoint: false) else { return }
        lock.withLock {
            for job in queued {
                guard let stale = previous[job.id], stale === completedResults[job.id] else { continue }
                completedResults.removeValue(forKey: job.id)
            }
        }
    }

    func clearGraceTask(id: String) {
        lock.lock()
        let task = cancelGraceTasks.removeValue(forKey: id)
        lock.unlock()
        task?.cancel()
    }

    // MARK: - 取消宽限

    /// 挂取消宽限定时器：到时仍为 cancelling（本租约）则强制收尾为 cancelled，
    /// 保证 cancelling 永远能离开；执行器稍后自然退出时结果 first-wins 不覆盖。
    func scheduleCancelGrace(id: String) {
        lock.lock()
        defer { lock.unlock() }
        // 重复取消不得延后原有截止时间。
        guard !stopped, activeRuns[id] != nil, cancelGraceTasks[id] == nil else { return }
        cancelGraceTasks[id] = Task { [weak self, cancelGraceMs] in
            try? await Task.sleep(for: .milliseconds(cancelGraceMs))
            if Task.isCancelled { return }
            self?.forceCancel(id: id)
        }
    }

    private func forceCancel(id: String) {
        defer { clearGraceTask(id: id) }
        guard let row = try? repo.get(id),
              row.status == .cancelling,
              row.leaseOwner == leaseOwner else { return }
        if (try? repo.finish(id: id, leaseOwner: leaseOwner, status: .cancelled)) == true {
            Self.logJob(
                id,
                "event=terminal phase=terminal status=cancelled "
                    + "\(runDurationField(id: id)) reason=cancel-grace",
                level: .info)
            completeResult(id: id, error: JobCancelledError())
            emitTerminal(id: id)
        }
    }

    /// 停机超时兜底：按行真实状态迁移（cancelling→cancelled，running→interrupted）。
    func forceFinalizeAbandoned() {
        lock.lock()
        let ids = Array(activeRuns.keys)
        lock.unlock()
        for id in ids {
            guard let row = try? repo.get(id),
                  row.leaseOwner == leaseOwner,
                  activeAnalysisJobStatuses.contains(row.status) else { continue }
            if row.status == .cancelling {
                if (try? repo.finish(id: id, leaseOwner: leaseOwner, status: .cancelled)) == true {
                    Self.logJob(
                        id,
                        "event=terminal phase=terminal status=cancelled "
                            + "\(runDurationField(id: id)) reason=stop-timeout",
                        level: .info)
                    completeResult(id: id, error: JobCancelledError())
                    emitTerminal(id: id)
                }
            } else if row.status == .running {
                if (try? repo.interrupt(id: id, leaseOwner: leaseOwner)) == true {
                    Self.logJob(
                        id,
                        "event=terminal phase=terminal status=interrupted "
                            + "\(runDurationField(id: id)) reason=stop-timeout",
                        level: .info)
                    completeResult(id: id, error: JobServiceError.jobFailed(id, "Application stopped during execution"))
                    emitTerminal(id: id)
                }
            }
        }
    }
}
