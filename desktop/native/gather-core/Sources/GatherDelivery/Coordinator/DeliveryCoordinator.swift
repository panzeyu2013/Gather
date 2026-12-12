// 交付编排。状态写入与门禁合用数据库事务，文件阶段留在事务外。
import Foundation
import GatherPersistence
import GatherProtocol

/// WP7b：交付侧的关联标识（只在日志里使用，不参与任何业务判定）。
///
/// 约定：`delivery:<id>/rev:<revision>/<phase>`。
/// - id / revision 来自交付行（cleanup/finalize）或 intent payload 的 prepare 快照（replay）；
/// - phase ∈ confirm / file / db / intent / backup / lease / summary；
/// - summary 是 cleanup/finalize/replay 的批次汇总（只带计数与整体 duration_ms）；
/// - confirm 是 (session, module) 级事务、没有单条交付 id：id 段用
///   `session:<sessionId>`、revision 固定 0；replay 批次同理用 `replay`。
/// GatherLogger.log 不抛错（内部只做等级过滤 + sink 回调），因此日志不会改变
/// 返回值、错误或业务时序；sink 自身抛错也不是本类型能观察到的语义。
enum DeliveryTrace {
    static func text(id: String, revision: Int64, phase: String) -> String {
        "delivery:\(id)/rev:\(revision)/\(phase)"
    }

    static func text(deliveryId: Int64, revision: Int64, phase: String) -> String {
        text(id: String(deliveryId), revision: revision, phase: phase)
    }

    /// P2-8：info/warn trace 只记录 basename + 短哈希，不输出用户主目录绝对路径。
    ///
    /// 相关性仍成立：同一归一化路径得到同一 token；不同目录的同名文件有不同后缀。
    /// 完整路径只留在调用方返回的 errors/summary（错误仍可定位），不进日志。
    static func pathToken(_ path: String) -> String {
        let normalized = TSPath.normalize(path)
        let basename = (normalized as NSString).lastPathComponent
        let name = basename.isEmpty ? "xmp" : basename
        return "\(name)#\(shortHash(normalized))"
    }

    /// confirm 的 trace 需要 session 关联，但不能输出完整 sessionId。
    static func sessionToken(_ sessionId: String) -> String {
        "session:\(shortHash(sessionId))"
    }

    /// 稳定短哈希（FNV-1a 32-bit）：跨进程/跨启动一致，不依赖 Hasher 的随机种子。
    static func shortHash(_ value: String) -> String {
        var hash: UInt32 = 2_166_136_261
        for byte in value.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: max(0, 8 - hex.count)) + hex
    }

    // MARK: - 阶段耗时（只用于 trace）

    /// 日志耗时的起点（epoch ms）。只用于 duration_ms，不参与业务判定。
    static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    /// 距 startMs 的毫秒数；墙钟回拨时钳到 0，避免 duration_ms 出现负数。
    static func elapsedMs(since startMs: Int64) -> Int64 {
        max(0, nowMs() - startMs)
    }

    // MARK: - 错误 reason 脱敏（P2）

    /// 错误 → trace 可用的 reason：保留错误码/消息供排查，去掉绝对路径与会话原始标识。
    ///
    /// 已知 Delivery 错误在这里做**结构化**映射（错误码 + pathToken/sessionToken），
    /// 其余错误走通用绝对路径扫描（见 sanitize）。任何情况下都不把
    /// `xmpPath/backupPath/photoPath/sessionId` 原样写进 trace。
    static func reason(_ error: Error, paths: [String] = []) -> String {
        if let coordinator = error as? DeliveryCoordinatorError {
            switch coordinator {
            case .reloadNotAcknowledged(let sessionId):
                return "\(coordinator.code) session=\(sessionToken(sessionId))"
            case .backupMissing(let xmpPath):
                return "\(coordinator.code) xmp=\(pathToken(xmpPath))"
            case .filePhaseInvalidated(let xmpPath, let reason):
                return "\(coordinator.code) xmp=\(pathToken(xmpPath)) reason="
                    + sanitize(reason, paths: [xmpPath] + paths)
            case .confirmIncomplete(let blockers):
                return "\(coordinator.code) " + sanitize(blockers.joined(separator: ","), paths: paths)
            case .invalidPayload(let intentId, let reason):
                return "\(coordinator.code) #\(intentId) " + sanitize(reason, paths: paths)
            case .invalidArgument(let message):
                return "\(coordinator.code) " + sanitize(message, paths: paths)
            }
        }
        if let repoError = error as? DeliveryRepoError {
            return repoReason(repoError, paths: paths)
        }
        return sanitize(String(describing: error), paths: paths)
    }

    /// String reason（文件阶段的 `String(describing: error)`）同样可能带路径。
    static func reason(_ text: String, paths: [String] = []) -> String {
        sanitize(text, paths: paths)
    }

    /// DeliveryRepoError 的关联路径改写为 pathToken；其余诊断字段（owner/status/from/to）保留。
    private static func repoReason(_ error: DeliveryRepoError, paths: [String]) -> String {
        switch error {
        case .illegalTransition(let xmpPath, let from, let to):
            return "\(error.code) xmp=\(pathToken(xmpPath)) \(from)->\(to)"
        case .rowNotFound(let xmpPath):
            return "\(error.code) xmp=\(pathToken(xmpPath))"
        case .missingColumn(let name):
            return "\(error.code) \(name)"
        case .writeNotPersisted(let key):
            return "\(error.code) \(sanitize(key, paths: paths))"
        case .invalidArgument(let message):
            return "\(error.code) \(sanitize(message, paths: paths))"
        case .leaseHeld(let xmpPath, let leaseOwner, let heartbeatAt):
            return "\(error.code) xmp=\(pathToken(xmpPath)) owner=\(leaseOwner) heartbeat=\(heartbeatAt)"
        case .leaseLost(let xmpPath, let leaseOwner, let currentOwner, let status):
            return "\(error.code) xmp=\(pathToken(xmpPath)) owner=\(leaseOwner) "
                + "current=\(currentOwner) status=\(status)"
        }
    }

    /// trace 字段的最后一道脱敏：已知上下文路径精确替换，再扫描任何绝对路径。
    static func sanitize(_ text: String, paths: [String] = []) -> String {
        guard !text.isEmpty else { return text }
        var output = text
        // 长路径优先：避免短路径是长路径前缀时留下残余。
        for path in Set(paths).filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count })
        where output.contains(path) {
            output = output.replacingOccurrences(of: path, with: pathToken(path))
        }
        // 用户主目录：即使调用点没给上下文也必须消失（用户名本身也不进日志）。
        let home = NSHomeDirectory()
        if !home.isEmpty, output.contains(home) {
            output = output.replacingOccurrences(of: home, with: pathToken(home + "/home"))
        }
        return redactAbsolutePaths(in: output)
    }

    /// 扫描 `/...` 绝对路径片段并替换为 pathToken。
    ///
    /// 路径带空格是合法且常见的（`~/Pictures/My Photos`），因此扫描**不**在空格处
    /// 截断；遇到引号/括号/逗号/分号/等号/尖括号/换行才结束（错误描述的常见边界）。
    /// 宁可多删一段诊断尾巴，也不让主目录/文件名泄露。
    private static func redactAbsolutePaths(in text: String) -> String {
        guard text.contains("/") else { return text }
        let characters = Array(text)
        var output = ""
        var index = 0
        while index < characters.count {
            let character = characters[index]
            guard character == "/", isAbsolutePathStart(characters, at: index) else {
                output.append(character)
                index += 1
                continue
            }
            var end = index + 1
            while end < characters.count, !isPathTerminator(characters[end]) {
                end += 1
            }
            let candidate = String(characters[index..<end])
            if candidate.count > 1 {
                output += pathToken(candidate)
            } else {
                output += candidate
            }
            index = end
        }
        return output
    }

    /// 只有位于空白/引号/括号/等号/冒号/逗号之后（或行首）的 `/` 才视为路径起点，
    /// 避免把 `1/2`、URL scheme 之后的片段误判成路径。
    private static func isAbsolutePathStart(_ characters: [Character], at index: Int) -> Bool {
        guard index > 0 else { return true }
        let previous = characters[index - 1]
        return previous == " " || previous == "\t" || previous == "\n" || previous == "\r"
            || previous == "\"" || previous == "'" || previous == "`"
            || previous == "(" || previous == "=" || previous == ":" || previous == ","
    }

    private static func isPathTerminator(_ character: Character) -> Bool {
        character == "\"" || character == "'" || character == "`" || character == "\n"
            || character == "\r" || character == ")" || character == "]" || character == "}"
            || character == ";" || character == "," || character == "="
            || character == ">" || character == "<"
    }

    /// 统一字段序：trace → event → op → phase → 具体键值（供 grep / 测试断言）。
    ///
    /// P2：fields 在进 sink 前统一过一遍绝对路径脱敏，防止新增日志点漏调 reason()。
    static func log(_ trace: String, _ fields: String, level: LogLevel) {
        GatherLogger.log("trace=\(trace) \(redactAbsolutePaths(in: fields))", level: level)
    }
}

public struct DeliveryCoordinator: Sendable {
    private let connection: DBConnection
    private let deliveryRepo: DeliveryRepo
    private let intentStore: DeliveryIntentStore
    private let stateWriter: DeliveryStateWriter
    private let summaryQuery: DeliverySummaryQuery
    private let files: any DeliveryFilePort
    /// 与 WritebackService 共享的按 xmpPath 文件锁（P0-1 收口）。
    /// cleanup/finalize/replay 的 verify → 文件阶段 → 事后再 verify 整体在锁内，
    /// 消除“旧备份覆盖新写入”的 TOCTOU 窗口；同一实例必须由组合根注入。
    /// internal（非 private）：组合根契约测试要断言三处拿到同一实例。
    let fileLock: XMPFileLock
    private let fingerprint: DeliveryFingerprintProvider
    private let resolvePhotoPath: DeliveryPhotoPathResolver
    /// reload_acked_at 门禁（§5.4-2）的静态开关。默认开启；测试/嵌入场景可显式关闭。
    private let requireReloadAckEnabled: Bool
    /// 门禁的 C1 侧条件（P1 下一波 §3.1.2）：C1 在本机**实际在用**时才为 true。
    ///
    /// 为什么需要第二个条件：requirement 的真实语义是"Capture One 还显示旧值，
    /// 必须等它 reload 之后再确认/收尾"。未装 C1 的用户永远不会写 reload_acked_at，
    /// 只按 requireReloadAck 判定会把他们永久挡在 XMP_CONFIRM_REQUIRES_SYNC 后面
    /// （连 confirm 都过不去，metadata 的自动确认与 GC 全部不可达）。
    /// 判定必须是**廉价的同步读**（confirm/finalize 在同步路径上过门禁）：
    /// 组合根传入"设置 + 最近一次 preflight 结果"的缓存闭包，nil = 不做额外收窄
    /// （保持旧语义；测试与嵌入不必接线）。
    private let c1Required: (@Sendable () -> Bool)?
    /// 交付状态变化后的会话级通知（宿主刷新 C1 同步徽标）。
    ///
    /// S5c-2b-3b-2b-2：旧 MetadataSyncCoordinator 删除后，confirm/cleanup/finalize/
    /// 镜像这些会推进交付状态的动作必须仍能驱动 UI 刷新（SimilarityView /
    /// C1StatusCapsule 监听 c1-sync-status）。闭包只拿到 sessionId，不暴露内部行。
    private let eventSink: (@Sendable (String) -> Void)?
    /// 跨 replay 调用保持抢占状态；每次 makeReplayFlow 新建 claim 会让并发回放失效。
    private let replayClaims = DeliveryReplayClaims()

    public init(
        connection: DBConnection,
        deliveryRepo: DeliveryRepo,
        intentRepo: DeliveryIntentRepo,
        files: any DeliveryFilePort,
        fileLock: XMPFileLock,
        fingerprint: @escaping DeliveryFingerprintProvider = {
            try await MetadataFingerprint.contentFingerprint($0)
        },
        resolvePhotoPath: @escaping DeliveryPhotoPathResolver = { _, delivery in
            delivery.photoPath
        },
        requireReloadAck: Bool = true,
        c1Required: (@Sendable () -> Bool)? = nil,
        eventSink: (@Sendable (String) -> Void)? = nil
    ) {
        self.connection = connection
        self.deliveryRepo = deliveryRepo
        self.intentStore = DeliveryIntentStore(repo: intentRepo)
        self.stateWriter = DeliveryStateWriter(repo: deliveryRepo)
        self.summaryQuery = DeliverySummaryQuery(connection: connection)
        self.files = files
        self.fileLock = fileLock
        self.fingerprint = fingerprint
        self.resolvePhotoPath = resolvePhotoPath
        self.requireReloadAckEnabled = requireReloadAck
        self.c1Required = c1Required
        self.eventSink = eventSink
    }

    /// 便捷构造：repo 由同一 connection 派生。
    public init(
        connection: DBConnection,
        files: any DeliveryFilePort,
        fileLock: XMPFileLock,
        fingerprint: @escaping DeliveryFingerprintProvider = {
            try await MetadataFingerprint.contentFingerprint($0)
        },
        resolvePhotoPath: @escaping DeliveryPhotoPathResolver = { _, delivery in
            delivery.photoPath
        },
        requireReloadAck: Bool = true,
        c1Required: (@Sendable () -> Bool)? = nil,
        eventSink: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(
            connection: connection,
            deliveryRepo: DeliveryRepo(connection: connection),
            intentRepo: DeliveryIntentRepo(connection: connection),
            files: files,
            fileLock: fileLock,
            fingerprint: fingerprint,
            resolvePhotoPath: resolvePhotoPath,
            requireReloadAck: requireReloadAck,
            c1Required: c1Required,
            eventSink: eventSink
        )
    }

    /// 便捷构造：宿主已有 XMPProvider 时直接适配。
    public init(
        connection: DBConnection,
        xmp: any XMPProvider,
        fileLock: XMPFileLock,
        target: MetadataTargetResolver = .sidecar,
        fingerprint: @escaping DeliveryFingerprintProvider = {
            try await MetadataFingerprint.contentFingerprint($0)
        },
        resolvePhotoPath: @escaping DeliveryPhotoPathResolver = { _, delivery in
            delivery.photoPath
        },
        requireReloadAck: Bool = true,
        c1Required: (@Sendable () -> Bool)? = nil,
        eventSink: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(
            connection: connection,
            files: XMPDeliveryFilePort(xmp, target: target),
            fileLock: fileLock,
            fingerprint: fingerprint,
            resolvePhotoPath: resolvePhotoPath,
            requireReloadAck: requireReloadAck,
            c1Required: c1Required,
            eventSink: eventSink
        )
    }

    /// 交付状态已变化：通知宿主（sessionId 为空不通知）。
    private func emitStateChanged(_ sessionId: String) {
        guard !sessionId.isEmpty, let eventSink else { return }
        eventSink(sessionId)
    }

    // MARK: - 组件装配

    private func makeFilePhase() -> DeliveryFilePhase {
        DeliveryFilePhase(
            deliveryRepo: deliveryRepo,
            files: files,
            fileLock: fileLock,
            fingerprint: fingerprint
        )
    }

    private func makeDBPhase() -> DeliveryDBPhase {
        DeliveryDBPhase(
            connection: connection,
            deliveryRepo: deliveryRepo,
            writer: stateWriter,
            intents: intentStore
        )
    }

    private func makeCleanupFlow() -> DeliveryCleanupFlow {
        DeliveryCleanupFlow(
            deliveryRepo: deliveryRepo,
            writer: stateWriter,
            intents: intentStore,
            filePhase: makeFilePhase(),
            dbPhase: makeDBPhase(),
            resolvePhotoPath: resolvePhotoPath,
            emitStateChanged: { [eventSink] sessionId in
                guard !sessionId.isEmpty, let eventSink else { return }
                eventSink(sessionId)
            }
        )
    }

    private func makeReplayFlow() -> DeliveryReplayFlow {
        let claimScope = connection.storagePath
            ?? "mem:\(String(describing: ObjectIdentifier(connection)))"
        return DeliveryReplayFlow(
            intents: intentStore,
            writer: stateWriter,
            filePhase: makeFilePhase(),
            dbPhase: makeDBPhase(),
            claims: replayClaims,
            claimScope: claimScope
        )
    }

    private func makeMirrorWriter() -> DeliveryMirrorWriter {
        // 镜像的租约 owner 按调用生成：镜像是一次同步短序列，不跨调用复用身份。
        DeliveryMirrorWriter(
            repo: deliveryRepo,
            writer: stateWriter,
            leaseOwner: "mirror-" + UUID().uuidString)
    }

    // MARK: - 派生状态

    /// 会话级派生状态（只读；不写 sessions 列，D-021）。
    public func sessionSummary(
        sessionId: String,
        module: DeliveryModule? = nil
    ) throws -> DeliverySessionSummary {
        guard !sessionId.isEmpty else {
            throw DeliveryCoordinatorError.invalidArgument("sessionId 不能为空")
        }
        return try summaryQuery.summary(sessionId: sessionId, module: module)
    }

    /// 旧 MetadataSyncSummary 投影（syncStatus/flush/retry/finalize 的统一返回）。
    /// 只读聚合，不写 sessions.writeback_status（D-021）。
    public func metadataSummary(
        sessionId: String,
        module: DeliveryModule? = nil
    ) throws -> MetadataSyncSummary {
        guard !sessionId.isEmpty else {
            throw DeliveryCoordinatorError.invalidArgument("sessionId 不能为空")
        }
        return try summaryQuery.metadataSummary(sessionId: sessionId, module: module)
    }

    /// 自动模式才按主机是否安装 Capture One 决定。
    public var reloadAckGateEnabled: Bool { requireReloadAckEnabled && (c1Required?() ?? true) }

    package var reloads: SessionReloadAckRepo { SessionReloadAckRepo(connection: connection) }

    public func isAwaitingReloadAck(sessionId: String) throws -> Bool {
        try connection.transaction {
            let gate = try reloads.target(sessionId: sessionId).requiresReload(reloadAckGateEnabled)
            guard gate else { return false }
            return try reloads.reloadAck(sessionId: sessionId)?.isEmpty ?? true
        }
    }

    /// 必须在查询候选或写入确认的同一个数据库事务内调用。
    @discardableResult
    package func checkBatch(sessionId: String, expected: DeliveryBatch?) throws -> Bool {
        let automatic = reloadAckGateEnabled
        guard let expected else {
            return try reloads.target(sessionId: sessionId).requiresReload(automatic)
        }
        let current = try reloads.batch(sessionId: sessionId, automatic: automatic)
        guard current.sessionId == expected.sessionId, current.target == expected.target,
              current.requiresReload == expected.requiresReload, current.revisions == expected.revisions else {
            throw GatherError.invalidParameter(field: "batch", reason: "交付批次或目标已变化，请刷新后重试")
        }
        return current.requiresReload
    }

    public func confirm(
        sessionId: String, module: DeliveryModule, batch: DeliveryBatch? = nil
    ) throws -> DeliveryConfirmSummary {
        try confirm(sessionId: sessionId, modules: [module], batch: batch)
    }

    /// 同一授权涵盖多个模块时，只读一次批次。任何一个模块被阻断，整个确认回滚。
    package func confirm(
        sessionId: String, modules: [DeliveryModule], batch: DeliveryBatch?
    ) throws -> DeliveryConfirmSummary {
        guard !sessionId.isEmpty else {
            throw DeliveryCoordinatorError.invalidArgument("sessionId 不能为空")
        }
        let names = modules.map(\.rawValue).joined(separator: ",")
        // P2-8：session 只进短哈希，日志里不出现完整 sessionId。
        let trace = DeliveryTrace.text(
            id: DeliveryTrace.sessionToken(sessionId), revision: 0, phase: "confirm")
        do {
            // DB 阶段边界：完整性 / reload-ack 门禁与 confirm 的单事务合一。
            DeliveryTrace.log(
                trace,
                "event=start op=confirm phase=confirm module=\(names)",
                level: .info)
            let confirmed = try connection.transaction(.immediate) {
                let gate = try checkBatch(sessionId: sessionId, expected: batch)
                let results = try modules.map { module in
                    try stateWriter.confirm(
                        scope: .module, sessionId: sessionId, module: module, requireReloadAck: gate)
                }
                if results.count == 1 { return results[0] }
                return DeliveryConfirmSummary(
                    scope: .module,
                    confirmedLinks: results.reduce(0) { $0 + $1.confirmedLinks },
                    deliveriesSynced: results.reduce(0) { $0 + $1.deliveriesSynced },
                    itemsSynced: results.reduce(0) { $0 + $1.itemsSynced },
                    unconfirmedSessionIds: Set(results.flatMap(\.unconfirmedSessionIds)).sorted())
            }
            DeliveryTrace.log(
                trace,
                "event=done op=confirm phase=confirm module=\(names) "
                    + "links=\(confirmed.confirmedLinks) deliveries=\(confirmed.deliveriesSynced) "
                    + "items=\(confirmed.itemsSynced) "
                    + "unconfirmed=\(confirmed.unconfirmedSessionIds.count)",
                level: .info)
            emitStateChanged(sessionId)
            return confirmed
        } catch let gate as DeliveryConfirmGateError {
            // Repo 的事务内门禁 → 旧 Coordinator 错误码（调用方/UI 的契约不变）。
            let mapped: DeliveryCoordinatorError
            switch gate {
            case .incomplete(let blockers):
                mapped = .confirmIncomplete(blockers: blockers)
            case .reloadNotAcknowledged:
                mapped = .reloadNotAcknowledged(sessionId: sessionId)
            }
            DeliveryTrace.log(
                trace,
                "event=failed op=confirm phase=confirm module=\(names) "
                    + "reason=\(DeliveryTrace.reason(mapped))",
                level: .warn)
            throw mapped
        } catch {
            // 事务失败（SQL/约束）带 phase + reason；路径/会话在这里脱敏（P2）。
            DeliveryTrace.log(
                trace,
                "event=failed op=confirm phase=confirm module=\(names) "
                    + "reason=\(DeliveryTrace.reason(error))",
                level: .warn)
            throw error
        }
    }

    // MARK: - cleanup / finalize

    /// 候选读取与快照校验在同一事务，随后仅处理这些交付；每次文件操作仍需复核修订。
    private func withCleanupCandidates<T>(
        _ id: String, batch: DeliveryBatch?, requireAck: Bool, _ read: (DeliverySummaryQuery) throws -> T
    ) throws -> T {
        try connection.transaction(.deferred) {
            let gate = try checkBatch(sessionId: id, expected: batch)
            if requireAck && gate, try reloads.reloadAck(sessionId: id)?.isEmpty != false {
                throw DeliveryCoordinatorError.reloadNotAcknowledged(sessionId: id)
            }
            return try read(summaryQuery)
        }
    }

    public func cleanup(
        sessionId: String, module: DeliveryModule, batch: DeliveryBatch? = nil
    ) async throws -> DeliveryCleanupSummary {
        let candidates = try withCleanupCandidates(sessionId, batch: batch, requireAck: false) {
            try $0.syncedCandidates(sessionId: sessionId, module: module)
        }
        if module.replaysBeforeCleanup {
            // 先校验用户授权，再重试持久化 intent。剩余 intent 由 cleanup 跳过并报告。
            do {
                for error in try await replay().errors {
                    GatherLogger.log(DeliveryTrace.reason(error), level: .warn)
                }
            } catch {
                GatherLogger.log(DeliveryTrace.reason(error), level: .warn)
            }
        }
        return try await makeCleanupFlow().cleanup(sessionId: sessionId, module: module, candidates: candidates)
    }

    public func finalize(
        sessionId: String, module: DeliveryModule, batch: DeliveryBatch? = nil
    ) async throws -> DeliveryFinalizeSummary {
        let candidates = try withCleanupCandidates(sessionId, batch: batch, requireAck: true) {
            try $0.syncedCandidates(sessionId: sessionId, module: module)
        }
        return try await makeCleanupFlow().finalize(sessionId: sessionId, module: module, candidates: candidates)
    }

    /// 两模块必须共用同一批候选，首个模块清理掉的行不应导致下一模块的校验失败。
    package func finalizeMetadata(
        sessionId: String, modules: [DeliveryModule], batch: DeliveryBatch?
    ) async throws -> [DeliveryFinalizeSummary] {
        let groups = try withCleanupCandidates(sessionId, batch: batch, requireAck: true) { query in
            try modules.map { try query.syncedCandidates(sessionId: sessionId, module: $0) }
        }
        var summaries: [DeliveryFinalizeSummary] = []
        for (module, candidates) in zip(modules, groups) {
            summaries.append(try await makeCleanupFlow().finalize(
                sessionId: sessionId, module: module, candidates: candidates))
        }
        return summaries
    }

    /// 保留期回收只接受候选查询返回的快照。
    package func finalizeForRetention(
        _ candidate: MetadataLifecycleRow,
        sessionId: String = ""
    ) async -> DeliveryFinalizeSummary {
        // 传递筛选时的原始快照。若同一路径被重写或重新建单，finalizeStep 会跳过。
        let summary = await makeCleanupFlow().finalizeDeliveryRow(candidate, sessionId: sessionId)
        if summary.deletedCount > 0 {
            emitStateChanged(sessionId)
        }
        return summary
    }

    /// 改名会保留备份的 mtime。扫描时看似过期的孤儿，等目标锁交接后可能已被
    /// 迁入的交付认领。锁内按唯一目标键复核，当前有交付时保守保留该目标的备份。
    package func withUnclaimedBackupTarget<Value: Sendable>(
        _ target: String, _ operation: @Sendable (_ storagePath: String?) throws -> Value?
    ) async throws -> Value? {
        try await fileLock.run(path: target) {
            guard try deliveryRepo.get(target) == nil else { return nil }
            return try operation(connection.storagePath)
        }
    }

    // MARK: - 写回镜像

    /// 把旧 WritebackService 的结果镜像进 deliveries / delivery_items / delivery_sessions。
    /// 失败不抛出（XMP 已落盘）：逐条进 errors，由调用方并入 WritebackResult.errors。
    public func mirrorWriteback(
        sessionId: String,
        module: DeliveryModule,
        items: [DeliveryWritebackMirrorItem]
    ) throws -> DeliveryMirrorSummary {
        guard !sessionId.isEmpty else {
            throw DeliveryCoordinatorError.invalidArgument("sessionId 不能为空")
        }
        let summary = try makeMirrorWriter().mirrorWriteback(
            sessionId: sessionId, module: module, items: items)
        emitStateChanged(sessionId)
        return summary
    }

    // MARK: - replay

    /// 启动回放（幂等）：先删除 applied 终态，再按相位处理 prepared/fileDone。
    ///
    /// - prepared：重做文件 + 重做 DB（restore 是覆盖写，幂等）；
    /// - fileDone：只补 DB，绝不重放文件；
    /// - applied ：已由 replayAll() 删除。
    ///
    /// 单条失败不抛出：保留 intent（prepared/fileDone）等待下次重试，错误进 summary。
    public func replay() async throws -> DeliveryReplaySummary {
        try await makeReplayFlow().replay()
    }

    /// 旧调用点兼容（Host/AppRuntime 的启动回放）：含义与 replay() 完全相同。
    /// 这不是模块方法；WP2c 接线可把它并入 replay() 并删掉。
    public func replayPendingDeliveries() async throws -> DeliveryReplaySummary {
        try await replay()
    }
}
