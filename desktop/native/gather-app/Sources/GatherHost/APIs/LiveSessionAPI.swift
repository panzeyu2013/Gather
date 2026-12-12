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
// - 目录准入复用 SessionService.createFromDirectory（真实目录 + 禁根 +
//   主目录祖先），文件导入复用 sanitizeSessionSourcePath（≥2 张照片的公共父目录），
//   两者都不在本文件重复实现路径规则；
// - 错误映射：SessionServiceError -> 已有域错误码；其余错误原样抛出（GatherError
//   目前没有 unspecified 码，B0/D-010 后续补）。
//
// WP4b：同步核心（listSync/createSync/…）已删除；协议方法直接实现同一套
// 服务调用，同步端口/SyncAPIPortBridge 不再存在。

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

    /// M1：目录 / filepaths / 空会话三路统一返回 SessionCreateResult。
    ///
    /// 目录分支建会话 + metadata.scan（目录全树作用域，checkpoint 不带
    /// requestedPaths，与旧 create_from_directory 及 Dashboard 目录导入一致）；
    /// filepaths 分支建会话 + addPhotos + metadata.scan（显式文件集合作用域）。
    /// 两路都在 job 创建失败时回滚会话行（旧 create_from_directory 的补偿语义）；
    /// 空会话分支只建会话，不入队索引。
    public func create(_ input: SessionCreateInput) async throws -> SessionCreateResult {
        if !input.filepaths.isEmpty {
            return try createWithFilepaths(input)
        }
        if let sourcePath = input.sourcePath,
           !sourcePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let session = try map {
                try sessionService.createFromDirectory(
                    name: input.name,
                    sourcePath: sourcePath,
                    source: input.source,
                    truncatedImport: input.truncatedImport
                )
            }
            // 与 filepaths 分支同一副作用契约：任何调用方（Dashboard/菜单/CLI）
            // 建出的目录会话都必须被索引。requestedPaths 缺省 = 目录全树作用域。
            do {
                // R1 P1-3：index.scan 的 dedupeKey/checkpoint 规则只在协议层
                // 工厂定义，API 不再复刻字面量（行为：目录全树作用域）。
                _ = try jobService.create(
                    JobCreateParams.metadataScan(sessionId: session.id, requestedPaths: nil))
            } catch {
                // 索引 job 入队失败不得留下“永远不会被扫描”的半成品工作区。
                // 补偿删除是刚创建的空会话，非用户确认路径，显式 confirmed。
                try? sessionService.deleteSession(session.id, confirmed: true)
                throw error
            }
            return SessionCreateResult(session: session)
        }
        let session = try map {
            try sessionService.createSession(
                name: input.name,
                source: input.source,
                sourcePath: "",
                truncatedImport: input.truncatedImport
            )
        }
        return SessionCreateResult(session: session)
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

    private func createWithFilepaths(_ input: SessionCreateInput) throws -> SessionCreateResult {
        // 文件导入**不**把公共父目录落成工作区根：那是历史 P0（选 3 张照片 =
        // 递归扫描整个父目录，可能上溯到 home）。根只能来自调用方显式传入
        // （单目录导入）或用户在控制中心显式「设置根目录…」（session.setSourceRoot）；
        // 本次扫描范围由 job checkpoint 的 requestedPaths 承担。
        let normalizedFilepaths = normalizeImportFilepaths(input.filepaths)
        let sourcePath = sanitizeSessionSourcePath(
            sourcePath: input.sourcePath ?? "",
            filepaths: normalizedFilepaths
        )
        let session = try map {
            try sessionService.createSession(
                name: input.name,
                source: input.source,
                sourcePath: sourcePath,
                truncatedImport: input.truncatedImport
            )
        }
        // 与旧 UI 导入路径同一口径：job checkpoint 里的 requestedPaths 必须是
        // normalizeImportFilepaths 之后的路径（trim/去重/ScanPath.canonical），
        // 否则索引器按原始字符串匹配不到刚入库的 photos.filepath。
        let added = try map {
            try sessionService.addPhotos(
                sessionId: session.id,
                filepaths: normalizedFilepaths,
                source: input.source
            )
        }
        do {
            // R1 P1-3：建任务规则（含 requestedPaths checkpoint）由协议层工厂单源。
            _ = try jobService.create(
                JobCreateParams.metadataScan(
                    sessionId: session.id, requestedPaths: normalizedFilepaths))
        } catch {
            // 对齐旧 session.create_from_directory：索引 job 入队失败不得留下
            // “照片永远不会被扫描”的半成品工作区。补偿删除是刚创建的空会话，
            // 非用户确认路径，显式以 automation 来源构造 Confirmed。
            try? sessionService.deleteSession(session.id, confirmed: true)
            throw error
        }
        let refreshed = try map { try sessionService.getSession(session.id) } ?? session
        return SessionCreateResult(
            session: refreshed,
            added: added.added,
            skipped: added.skipped,
            failedFiles: added.failedFiles
        )
    }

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
