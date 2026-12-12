// desktop/native/gather-core/Sources/GatherApplication/Services/Job/JobService+Claim.swift
// 角色：准入与领取（pump 循环、weight 预算、claim、执行任务启动、心跳循环）。
import Foundation
import GatherPersistence
import GatherProtocol

extension JobService {

    // MARK: - 调度（唯一准入控制）

    func pump() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        pumpRequested = true
        if pumping {
            lock.unlock()
            return
        }
        pumping = true
        lock.unlock()
        Task { [weak self] in self?.pumpLoop() }
    }

    private func pumpLoop() {
        // 每次扫描前消费请求。扫描中的新增请求合并为下一轮，不丢唤醒。
        while lock.withLock({
            guard !stopped, pumpRequested, availableWeight > 0 else {
                pumping = false
                pumpRequested = false
                return false
            }
            pumpRequested = false
            return true
        }) {
            startEligibleJobs()
        }
    }

    /// 仅在 lock 内读取。用满预算时，执行器退出会再次触发 pump。
    private var availableWeight: Int {
        weightBudget - activeRuns.values.reduce(0) { $0 + $1.weight }
    }

    /// 每次只读取预算内的队首。跨进程竞争、暂时写失败和上一轮尚未退出的任务
    /// 只在本次扫描跳过，下次唤醒从队首重选，保证新到的高优先级任务能及时进入。
    private func startEligibleJobs() {
        var skipped = Set<String>()
        while true {
            let types: [AnalysisJobType] = lock.withLock {
                let remaining = availableWeight
                guard !stopped, remaining > 0 else { return [] }
                return executors.compactMap { $0.value.weight <= remaining ? $0.key : nil }
            }
            guard let job = try? repo.nextQueuedJob(types: types, excluding: skipped) else { return }

            let id = job.id
            guard !skipped.contains(id) else { return } // 端口若重复返回已跳过的任务，结束本轮，避免空转。
            lock.lock()
            guard !stopped else {
                lock.unlock()
                return
            }
            guard job.status == .queued, let registration = executors[job.type],
                  activeRuns[id] == nil, registration.weight <= availableWeight else {
                lock.unlock()
                skipped.insert(id)
                continue
            }
            let controller = JobAbortSignal()
            let previous = completedResults[id]
            // 分配预算与登记取消信号一次完成。claim 返回后其他线程已经可以取消该任务。
            activeRuns[id] = ActiveRun(controller: controller, weight: registration.weight)
            lock.unlock()

            guard (try? repo.claim(id: id, leaseOwner: leaseOwner)) == true else {
                removeActiveRun(id: id)
                skipped.insert(id)
                continue
            }

            // WP7b：claim 成功 = 本次执行真正开始；trace 可在执行器/心跳/终态间关联。
            // duration_ms 以此刻为基准：start 记 0，终态日志记实际耗时。
            beginRun(id: job.id)
            Self.logJob(
                job.id,
                "event=start phase=start type=\(job.type.rawValue) "
                    + "scope=\(job.scopeType):\(job.scopeId) "
                    + "weight=\(registration.weight) lease=\(leaseOwner) duration_ms=0",
                level: .info)

            // 与释放槽位互斥，避免短任务先完成，旧句柄随后覆盖同 ID 的重试。
            lock.lock()
            // claim 可能与自动恢复并行，且重试仍沿用同一 ID。不能清掉刚发布的取消结果。
            if let previous, previous === completedResults[id] { completedResults.removeValue(forKey: id) }
            activeRuns[job.id]?.task = Task { [weak self] in
                guard let self else { return }
                await self.runClaimedJob(job: job, registration: registration, controller: controller)
            }
            lock.unlock()
        }
    }

    private func removeActiveRun(id: String) {
        lock.lock()
        activeRuns.removeValue(forKey: id)
        let grace = cancelGraceTasks.removeValue(forKey: id)
        // run 已结束：清掉起点，避免同 id retry 时复用旧 duration。
        runStartedAtMs.removeValue(forKey: id)
        lock.unlock()
        grace?.cancel()
    }

    // MARK: - 执行

    private func runClaimedJob(job: AnalysisJobData, registration: Registration, controller: JobAbortSignal) async {
        let context = JobRunContext(
            signal: controller,
            repo: repo,
            jobId: job.id,
            leaseOwner: leaseOwner,
            updateProgress: { [weak self] id, owner, update in
                guard let self else { return false }
                return try self.repo.updateProgress(id: id, leaseOwner: owner, update: update)
            },
            progressSink: { [weak self] job, update in
                self?.emitProgress(job: job, update: update)
            })

        let heartbeat = Task { [weak self] in
            await self?.heartbeatLoop(job: job, controller: controller, context: context)
        }

        var outcome: Result<Any?, Error>
        do {
            guard !controller.aborted else { throw JobCancelledError() }
            let value = try await registration.executor(job, context)
            context.flushProgress()
            // 成功路径也要尊重取消：用户已取消时按 cancelled 收尾，不写 succeeded。
            do {
                try context.throwIfCancelled(forceDbCheck: true)
                outcome = .success(value)
            } catch {
                outcome = .failure(error)
            }
        } catch {
            context.flushProgress()
            outcome = .failure(error)
        }
        heartbeat.cancel()
        // 只等在途的进度落库。尚在休眠的心跳会在同一把锁下看到取消信号。
        if lock.withLock({ activeRuns[job.id]?.heartbeatInFlight == true }) {
            await heartbeat.value
        }
        await settle(job: job, outcome: outcome, controller: controller)
        removeActiveRun(id: job.id)
        pump()
    }

    /// 心跳循环：0 行 = 租约丢失（中止）；SQL 抛错 = 重试并保持 running。
    private func heartbeatLoop(job: AnalysisJobData, controller: JobAbortSignal, context: JobRunContext) async {
        var consecutiveErrors = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(heartbeatIntervalMs))
            guard !controller.aborted, lock.withLock({
                guard !Task.isCancelled else { return false }
                activeRuns[job.id]?.heartbeatInFlight = true
                return true
            }) else { return }
            defer { lock.withLock { activeRuns[job.id]?.heartbeatInFlight = false } }
            context.flushProgress()
            do {
                let ok = try repo.heartbeat(id: job.id, leaseOwner: leaseOwner)
                consecutiveErrors = 0
                if !ok {
                    // 0 行：行已被对端迁移（回收/取消/删除）或租约被夺；
                    // 本执行器放弃，不再改写对端状态。
                    controller.abort()
                    return
                }
            } catch {
                consecutiveErrors += 1
                guard consecutiveErrors >= 3 else { continue }
                if let row = try? repo.get(job.id, includeCheckpoint: false),
                   row.leaseOwner == leaseOwner,
                   activeAnalysisJobStatuses.contains(row.status) {
                    // 读回确认租约仍属本进程：瞬时 DB 错误，继续 running。
                    consecutiveErrors = 0
                }
                // 读回也失败：不 abort（SQL 错误 ≠ 用户取消），继续重试心跳。
            }
        }
    }
}
