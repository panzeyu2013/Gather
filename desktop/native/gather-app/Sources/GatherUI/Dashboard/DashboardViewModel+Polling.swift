// desktop/native/gather-app/Sources/GatherUI/Dashboard/DashboardViewModel+Polling.swift

import Foundation
import GatherProtocol

extension DashboardViewModel {
    // MARK: 轮询（TS: Jobs 页 2s 活跃轮询 + useWorkspaceStatus 30s 兜底）

    package func startAutoRefresh() {
        guard autoRefreshTask == nil else { return }
        guard isVisible else { return }
        autoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                await self.autoRefreshTick()
            }
        }
    }

    package func stopAutoRefresh() {
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
        if let terminalRefreshTask {
            terminalRefreshTask.cancel()
            self.terminalRefreshTask = nil
            lastFullRefreshAt = .distantPast
        }
    }

    var fullRefreshDue: Bool { Date().timeIntervalSince(lastFullRefreshAt) >= 30 }

    private func autoRefreshTick() async {
        // 任务尚未终止时增量刷新：jobs 每 2s 单查询（进度跟手），
        // sessions + N×workspace.status 降到 15s 档；无活跃任务 30s 全量兜底。
        let active = jobs.contains { !$0.status.isTerminal }
        if active {
            await refreshJobs()
            let due = Date().timeIntervalSince(lastSessionsRefreshAt) >= 15
            if due {
                await refreshSessions()
            }
            return
        }
        if fullRefreshDue { await refreshAll() }
    }

    /// TS jobs:progress 事件订阅（Dashboard/index.tsx useEvent('jobs:progress')）：
    /// 逐帧更新任务中心行（jobs 快照）与 metadata.scan 卡片快照（「正在索引
    /// N…」毫秒级实时，替代仅 jobTerminal 的滞后刷新）；终态帧再整页刷新，
    /// 让索引写回的权威计数立即落定（对齐 TS 终态 invalidate sessions）。
    func applyJobEvent(_ event: GatherJobEvent) {
        var job = event.job
        job.checkpoint = [:] // 对齐 listJobs(includeCheckpoint: false)，避免行和待合并帧长驻导入路径。
        let index = jobs.firstIndex { $0.id == job.id }
        // 新任务可能尚未出现在当前列表。在途查询暂存的帧也要参与轮次和时序比较。
        if let previous = jobRead?.updates[job.id] ?? index.map({ jobs[$0] }),
           !Self.acceptsJobUpdate(job, over: previous) { return }
        // 只有索引终态会整页补查。其它帧随正在进行的查询按行合并。
        if event.isTerminal, job.type == .metadataScan {
            jobRead = nil
        } else {
            jobRead?.updates[job.id] = job
        }
        if let index { jobs[index] = job }
        guard job.type == .metadataScan else { return }
        let snapshot = DashboardScanJob(
            status: job.status.rawValue,
            current: job.progressCurrent,
            total: job.progressTotal
        )
        if event.isTerminal {
            switch job.status {
            case .failed, .succeeded:
                // 保留终态快照：failed → 卡片「索引失败 + 重试」；succeeded →
                // 截断导入的 ≥ 前缀去除（TS jobs:progress 终态分支）。
                scanJobs[job.scopeId] = snapshot
            case .queued, .running, .cancelling, .cancelled, .interrupted:
                scanJobs[job.scopeId] = nil
            }
            // 保留每帧的同步状态，只让最后一次终态刷新继续查询整个工作台。
            terminalRefreshTask?.cancel()
            terminalRefreshTask = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.refreshAll()
                if !Task.isCancelled { self.terminalRefreshTask = nil }
            }
        } else {
            scanJobs[job.scopeId] = snapshot
        }
    }

    func refreshAll() async {
        guard !Task.isCancelled else { return }
        fullRead &+= 1
        let request = fullRead
        lastFullRefreshAt = Date()
        await refreshSessions()
        if request == fullRead, !Task.isCancelled { await refreshJobs() }
        if request == fullRead, Task.isCancelled { lastFullRefreshAt = .distantPast }
    }
}
