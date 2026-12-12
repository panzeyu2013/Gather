// desktop/native/gather-app/Sources/GatherHost/APIs/LiveSessionAPI.swift
// Cut 1 / 阶段 B1：SessionAPI 的 Live 实现（9 个方法）。
//
// 对应命令（9 条）：session.list / get / create / create_from_directory（M1 合并）/
// update / delete / delete_many（M2 合并）/ add_photos、workspace.status。
//
// 校验归属：
// - 输入类型已完成 name/sessionId/filepaths 的形状校验（D-012：显式
//   GatherError.invalidParameter，不静默）；
// - update 复用的旧 SessionUpdateParams 没有校验，本实现补 sessionId/name 非空白；
// - delete 只接收 Confirmed<SessionDeleteInput>，内部 confirmed 固定 true
//   （类型已保证，D-011；API 实现不得自行“补”确认）；
// - SessionService.createWorkspace 统一准入、登记和扫描入队，宿主只映射错误。
import Foundation
import GatherProtocol
import GatherPersistence
import GatherAnalysis
import GatherApplication

public final class LiveSessionAPI: SessionAPI, @unchecked Sendable {
    private let sessionService: SessionService
    private let workspaceStatusService: WorkspaceStatusService
    private let jobService: JobService
    /// 根修复后重建 FSEvents 监听需要；测试装配可省略（省略时只更新 DB）。
    private let settingsAPI: (any SettingsAPI)?

    /// @unchecked Sendable 依据：三个依赖都是构造后不再变更的 let；SessionService /
    /// WorkspaceStatusService / JobService 的可变状态分别由 DBConnection 的递归锁与
    /// 各服务自己的锁保护（与组合根 @unchecked Sendable 同一约定）。
    public init(
        sessionService: SessionService,
        workspaceStatusService: WorkspaceStatusService,
        jobService: JobService,
        settingsAPI: (any SettingsAPI)? = nil
    ) {
        self.sessionService = sessionService
        self.workspaceStatusService = workspaceStatusService
        self.jobService = jobService
        self.settingsAPI = settingsAPI
    }

    // MARK: - P1 / D：摄取

    /// P1-3：摄取改为 ingest.run Job。
    ///
    /// API 仍返回最终结果以兼容既有调用；Job 在控制中心可见/可取消，
    /// 执行体与 Job executor 共用 SessionIngestRunner，避免两条路径漂移。
    public func ingest(_ input: Confirmed<SessionIngestInput>) async throws -> SessionIngestResult {
        let payload = input.value
        let params = try map { try JobCreateParams.ingestRun(payload) }
        // 摄取是显式用户动作：允许在 JobService 尚未 start（测试/冷启动）时拉起调度。
        jobService.start()
        let previous: AnalysisJobData? = try map {
            guard payload.moveInsteadOfCopy else { return nil }
            return try jobService.latestJob(dedupeKey: params.dedupeKey)
        }
        let jobID: String
        if let previous, previous.status != .succeeded {
            // A matching submission is the same unfinished operation. An
            // already active row can be awaited as-is.
            if previous.status.isTerminal {
                try await mapAsync {
                    _ = try await jobService.retryAfterSettling(previous.id)
                }
            }
            jobID = previous.id
        } else {
            jobID = try map { try jobService.create(params).id }
        }
        return try await mapAsync {
            guard let result: SessionIngestResult = try await jobService.waitForResult(jobId: jobID) else {
                throw JobServiceError.jobFailed(jobID, "ingest result missing")
            }
            return result
        }
    }

    /// Wave2（task-15）：摄取预检（只读）。与 ingest 共用 SessionIngestRunner 的
    /// 校验/去重/plan 逻辑，但不建 job、不写盘——预览与真正执行不会给出两套口径。
    public func previewIngest(
        _ input: SessionIngestInput
    ) async throws -> SessionIngestPreview {
        let runner = SessionIngestRunner(sessionService: sessionService)
        return try await mapAsync { try await runner.preview(input) }
    }

    /// P1-3：设置/修复工作区根目录；服务端校验目录存在、非 forbidden、
    /// 且包含工作区全部可见照片。
    public func setSourceRoot(
        _ input: Confirmed<SessionSetSourceRootInput>
    ) async throws -> SessionData {
        let updated = try map {
            try sessionService.setSourceRoot(
                sessionId: input.value.sessionId,
                sourceRoot: input.value.sourceRoot
            )
        }
        // 根修复是唯一写路径：控制中心/摄取面板都经过这里，必须重建监听。
        // 旧 watcher 可能仍守旧根；先 stop 再按新根 start。
        if let settingsAPI {
            await SessionDirectoryMonitor.shared.stop(sessionId: updated.id)
            await SessionDirectoryMonitor.shared.start(
                sessionId: updated.id,
                root: updated.sourcePath,
                jobs: LiveJobAPI(jobService: jobService),
                settings: settingsAPI)
        }
        return updated
    }

    // MARK: - SessionAPI

    public func list() async throws -> [SessionData] {
        try map { try sessionService.listSessions() }
    }

    public func get(_ sessionId: String) async throws -> SessionData {
        let id = try requireNonBlank(sessionId, field: "sessionId", maxLength: 128)
        guard let session = try map({ try sessionService.getSession(id) }) else {
            throw GatherError(code: .SESSION_NOT_FOUND)
        }
        return session
    }

    public func create(_ input: SessionCreateInput) async throws -> SessionCreateResult {
        try map { try sessionService.createWorkspace(input, scheduler: jobService) }
    }

    public func update(_ input: SessionUpdateParams) async throws -> SessionData {
        let id = try requireNonBlank(input.sessionId, field: "sessionId", maxLength: 128)
        // 旧命令面 的 session.update 对 name 只做 requiredString（无长度上限）；
        // 这里保留“非空白”语义，不额外改长度上限，避免 UI 行为变化。
        let name = try requireNonBlank(input.name, field: "name")
        return try map { try sessionService.updateSession(sessionId: id, name: name) }
    }

    public func delete(_ input: Confirmed<SessionDeleteInput>) async throws {
        let ids = input.value.sessionIds
        try map {
            if ids.count == 1 {
                // 保留旧 session.delete 的 SESSION_NOT_FOUND 语义；单条删除是
                // M2 的语法糖，缺失 id 与批量删除的历史行为不同。
                try sessionService.deleteSession(ids[0], confirmed: true)
            } else {
                _ = try sessionService.deleteSessions(ids, confirmed: true)
            }
        }
    }

    public func addPhotos(_ input: SessionAddPhotosInput) async throws -> AddPhotoResult {
        let result = try map {
            try sessionService.addPhotos(
                sessionId: input.sessionId,
                filepaths: input.filepaths,
                source: input.source
            )
        }
        return AddPhotoResult(
            added: result.added,
            skipped: result.skipped,
            total: result.total,
            failedFiles: result.failedFiles
        )
    }

    public func status(_ sessionId: String) async throws -> WorkspaceStatus {
        let id = try requireNonBlank(sessionId, field: "sessionId", maxLength: 128)
        guard let status = try map({ try workspaceStatusService.getStatus(sessionId: id) }) else {
            throw GatherError(code: .SESSION_NOT_FOUND)
        }
        return status
    }

    // MARK: - 内部

    private func requireNonBlank(
        _ value: String,
        field: String,
        maxLength: Int = 4096
    ) throws -> String {
        guard value.count <= maxLength else {
            throw GatherError.invalidParameter(
                field: field,
                reason: "length must be at most \(maxLength)"
            )
        }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GatherError.invalidParameter(field: field, reason: "must not be blank")
        }
        return value
    }

    private func map<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as GatherError {
            throw error
        } catch let error as SessionServiceError {
            throw GatherError(code: error.gatherCode)
        }
    }

    private func mapAsync<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as GatherError {
            throw error
        } catch let error as SessionServiceError {
            throw GatherError(code: error.gatherCode)
        }
    }
}
