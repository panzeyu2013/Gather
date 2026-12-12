// desktop/native/gather-app/Sources/GatherUI/Dashboard/DashboardViewModel+Load.swift

import Foundation
import GatherProtocol

extension DashboardViewModel {
    // MARK: 加载

    func loadAll() async {
        phase = .loading
        await refreshAll()
    }

    /// 隐藏期的侧栏变更只更新列表，切回工作台时再补一次详情和任务。
    func refreshForDisplay() async {
        if phase == .loading || fullRefreshDue { await refreshAll() }
    }

    func refreshSidebarSessions() async {
        await refreshSessions(includeStatuses: false)
    }

    func refreshSessions(includeStatuses: Bool = true) async {
        guard !Task.isCancelled else { return }
        sessionRead &+= 1
        let request = sessionRead
        if includeStatuses {
            lastSessionsRefreshAt = Date()
        } else {
            lastFullRefreshAt = .distantPast
        }
        do {
            let sessions = try await listSessions()
            guard request == sessionRead, !Task.isCancelled else { return }
            guard includeStatuses else {
                self.sessions = sessions
                let ids = Set(sessions.map(\.id))
                if !self.statuses.keys.allSatisfy(ids.contains) {
                    self.statuses = self.statuses.filter { ids.contains($0.key) }
                }
                return
            }
            // 首载还没有历史画面，提前填充侧栏，避免切走取消详情时列表留空。
            let initialList = phase == .loading && self.sessions.isEmpty
            if initialList { self.sessions = sessions }
            // workspace.status：单 session 失败跳过，不影响整体刷新。
            var statuses: [String: WorkspaceStatus] = [:]
            for session in sessions {
                let status = await workspaceStatus(sessionId: session.id)
                guard request == sessionRead, !Task.isCancelled else { return }
                statuses[session.id] = status
            }
            // 等同一轮的详情就绪再发布列表，避免中途取消时显示新列表和旧统计。
            if !initialList { self.sessions = sessions }
            self.statuses = statuses
            settlePhase()
        } catch {
            // 侧栏失败保留旧列表，不改变工作台的错误态。
            guard includeStatuses, request == sessionRead, !Task.isCancelled else { return }
            if sessions.isEmpty {
                // 4a-3b-2a：首屏失败只存错误载体，文案在渲染期解析。
                phase = .failed(CommandError(error))
            } else {
                actionError = CommandError(error)
            }
        }
    }

    /// 一次列表查询挂起期间，同一行只保留最后一帧。新查询自动取代旧查询。
    final class JobRead {
        var updates: [String: AnalysisJobData] = [:]
    }

    static func acceptsJobUpdate(_ update: AnalysisJobData, over current: AnalysisJobData) -> Bool {
        if update.attemptCount != current.attemptCount { return update.attemptCount > current.attemptCount }
        if update.updatedAt != current.updatedAt { return update.updatedAt > current.updatedAt }
        // 进度与收尾可能在同一毫秒写入，晚到的进度不能复活已结束的任务。
        return update.status.isTerminal || !current.status.isTerminal
    }

    func refreshJobs() async {
        guard !Task.isCancelled else { return }
        let request = JobRead()
        jobRead = request
        defer { if jobRead === request { jobRead = nil } }
        do {
            // 2s 轮询只用状态/进度（B-4/D-1）。
            var jobs = try await listJobs(includeCheckpoint: false)
            guard request === jobRead, !Task.isCancelled else { return }
            // 行的增删以查询为准，避免另一任务的终态帧抵消清理结果。
            if !request.updates.isEmpty {
                for index in jobs.indices {
                    if let update = request.updates[jobs[index].id], Self.acceptsJobUpdate(update, over: jobs[index]) {
                        jobs[index] = update
                    }
                }
            }
            self.jobs = jobs
            self.scanJobs = Self.seedScanJobs(from: jobs)
            self.jobsError = nil
            settlePhase()
        } catch {
            guard request === jobRead, !Task.isCancelled else { return }
            if sessions.isEmpty {
                phase = .failed(CommandError(error))
            } else {
                jobsError = CommandError(error)
            }
        }
    }

    /// 刷新成功只提升 loading → loaded；已失败（首屏错误）不被后续刷新覆盖。
    private func settlePhase() {
        if phase == .loading { phase = .loaded }
    }

    /// 同一会话可以排队多个扫描。对齐 latestScanJob，先显示正在执行的扫描，再看队列和历史。
    static func seedScanJobs(from jobs: [AnalysisJobData]) -> [String: DashboardScanJob] {
        var latest: [String: (snapshot: DashboardScanJob, order: (Int, String))] = [:]
        for job in jobs where job.type == .metadataScan {
            let rank = job.status.isTerminal ? 0 : job.status == .queued ? 1 : 2
            let order = (rank, job.updatedAt)
            if let previous = latest[job.scopeId], order <= previous.order { continue }
            let snapshot = DashboardScanJob(
                status: job.status.rawValue,
                current: job.progressCurrent,
                total: job.progressTotal
            )
            latest[job.scopeId] = (snapshot, order)
        }
        return latest.mapValues { $0.snapshot }
    }
}
