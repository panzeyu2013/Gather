// desktop/native/gather-core/Sources/GatherApplication/Services/Workflows/WorkflowRegistry.swift
// Cut 1 / B8.3a / #3：JobService 的 8 个 workflow 注册表（从 GatherHost 回迁）。
//
// 本文件从旧路由的 registerExecutors（原 423-698 行，已删除）逐字搬出
// 以下 8 个执行器，闭包体/注释/checkpoint 语义保持不变：
//   similarity.analyze / duplicate.scan / face.analyze / quality.score /
//   metadata.scan / checksum.backfill / thumbnail.build / output.run
//
// 依赖全部经 Dependencies 显式传入（禁止引用命令路由类型）；路由宿主
// 在 B8.3b 之前只做委托，避免出现两份实现。executor 的注册顺序、weight 与
// autoResume 均沿用 JobService.registerExecutor 的默认值，与搬移前一致。
import Foundation
import GatherProtocol
import GatherPersistence
import GatherAnalysis

/// 8 个 executor 的依赖集合（组合根在 B8.3b 由 AppComposition 提供）。
///
/// 说明：`metadata.scan` 的恢复语义会用 jobService 再入队 checksum.backfill，
/// 但 jobService 已作为 register(jobService:deps:) 的显式参数传入，故不在本
/// struct 中重复持有。
public struct WorkflowDependencies {
    public let similarityService: SimilarityService
    public let duplicateService: DuplicateService
    public let faceKwService: FaceKwService
    public let qualityService: QualityService
    public let modelReviewService: ModelReviewService
    /// triage_model_review 设置（false 时 quality job 只跑技术质量）。
    public let modelReviewEnabled: @Sendable () -> Bool
    /// triage_auto_generate：导入完成后自动接 metadata.scan → quality.score。
    public let triageAutoGenerateEnabled: @Sendable () -> Bool
    public let indexerService: IndexerService
    public let metadataService: MetadataService
    public let photoRepo: any PhotoRepository
    public let assetRepo: any AssetRepository
    public let imagePreloadService: ImagePreloadService
    public let exportService: ExportService
    public let outputService: OutputService
    /// P1-3：ingest.run 执行器需要会话/登记服务。
    public let sessionService: SessionService
    let ingestCatalogPath: String?
    public init(
        similarityService: SimilarityService,
        duplicateService: DuplicateService,
        faceKwService: FaceKwService,
        qualityService: QualityService,
        modelReviewService: ModelReviewService,
        modelReviewEnabled: @escaping @Sendable () -> Bool,
        triageAutoGenerateEnabled: @escaping @Sendable () -> Bool,
        indexerService: IndexerService,
        metadataService: MetadataService,
        photoRepo: any PhotoRepository,
        assetRepo: any AssetRepository,
        imagePreloadService: ImagePreloadService,
        exportService: ExportService,
        outputService: OutputService,
        sessionService: SessionService,
        ingestCatalogPath: String? = nil
    ) {
        self.similarityService = similarityService
        self.duplicateService = duplicateService
        self.faceKwService = faceKwService
        self.qualityService = qualityService
        self.modelReviewService = modelReviewService
        self.modelReviewEnabled = modelReviewEnabled
        self.triageAutoGenerateEnabled = triageAutoGenerateEnabled
        self.indexerService = indexerService
        self.metadataService = metadataService
        self.photoRepo = photoRepo
        self.assetRepo = assetRepo
        self.imagePreloadService = imagePreloadService
        self.exportService = exportService
        self.outputService = outputService
        self.sessionService = sessionService
        self.ingestCatalogPath = ingestCatalogPath
    }
}

/// JobService 执行器注册表：装配期一次性注册 8 个 type。
///
/// 无状态命名空间：注册只发生在组合根/测试装配阶段，注册后 JobService 持有
/// 不可变 Registration；本类型不保存任何服务实例，避免第二份缓存/状态。
public enum WorkflowRegistry {
    public typealias Dependencies = WorkflowDependencies

    /// 注册全部 8 个 executor，返回实际注册的 type（顺序与注册顺序一致）。
    ///
    /// 返回值只用于装配期自检与测试断言，生产调用方可忽略；注册失败不会发生
    /// （JobService.registerExecutor 无失败路径，同 type 重复注册为覆盖）。
    @discardableResult
    public static func register(jobService: JobService, deps: Dependencies) -> [AnalysisJobType] {
        let registrations = makeExecutors(jobService: jobService, deps: deps)
        for (type, executor) in registrations {
            jobService.registerExecutor(type: type, executor: executor)
        }
        return registrations.map { $0.0 }
    }

    /// Journal names are derived from the catalog and the original job ID.
    /// Retry and lease recovery retain that ID, including across launches.
    private static func moveJournalURL(catalogPath: String?, jobID: String) throws -> URL {
        guard let catalogPath, let uuid = UUID(uuidString: jobID) else {
            throw GatherError.invalidParameter(field: "journal", reason: "move requires a persistent catalog")
        }
        let catalog = URL(fileURLWithPath: catalogPath).resolvingSymlinksInPath()
        return catalog.deletingLastPathComponent()
            .appendingPathComponent(catalog.lastPathComponent + ".move-journals", isDirectory: true)
            .appendingPathComponent(uuid.uuidString.lowercased() + ".json")
    }

    /// 8 个 executor 的唯一构造点（register 与测试共用，防止两份清单漂移）。
    ///
    /// 每个闭包的执行体与原注册方法完全一致；
    /// 唯一的机械改动是 output.run 里的 `self.decodeJSON` 改为本类型私有
    /// 静态函数（路由实例方法不能跨类型引用）。
    public static func makeExecutors(
        jobService: JobService,
        deps: Dependencies
    ) -> [(AnalysisJobType, JobService.JobExecutor)] {
        let similarityService = deps.similarityService
        let duplicateService = deps.duplicateService
        let faceKwService = deps.faceKwService
        let qualityService = deps.qualityService
        let modelReviewService = deps.modelReviewService
        let modelReviewEnabled = deps.modelReviewEnabled
        let triageAutoGenerateEnabled = deps.triageAutoGenerateEnabled
        let indexerService = deps.indexerService
        let metadataService = deps.metadataService
        let photoRepo = deps.photoRepo
        let assetRepo = deps.assetRepo
        let imagePreloadService = deps.imagePreloadService
        let exportService = deps.exportService
        let outputService = deps.outputService
        let sessionService = deps.sessionService
        let ingestCatalogPath = deps.ingestCatalogPath

        return [
            (.similarityAnalyze, { job, context in
                // TS similarity.ipc.ts:100-121：abort 时同步取消相似度占用。
                // 状态不再由 cancel 顺手写会话列（analysis_status 已改由 job 表派生，
                // 见 SimilarityService.cancel / §4.2 方案 A）。
                if context.signal.aborted {
                    try? similarityService.cancel(sessionId: job.scopeId)
                }
                let checkpoint = job.checkpoint
                let onProgress: SimilarityService.ProgressHandler = { current, total, phase in
                    context.updateProgress(JobProgressUpdate(
                        current: current, total: total, phase: phase, checkpoint: checkpoint))
                }
                // sim.recluster 与 sim.analyze 共用 .similarityAnalyze executor，由
                // checkpoint.operation 分派；两者的会话占用槽互斥由服务侧保证。
                // 阈值/组大小在命令层已解析为具体数值，executor 不再依赖设置服务。
                if checkpoint["operation"]?.stringValue == "recluster" {
                    _ = try await similarityService.recluster(
                        sessionId: job.scopeId,
                        threshold: checkpoint["threshold"]?.numberValue ?? 10,
                        minGroupSize: checkpoint["minGroupSize"]?.numberValue ?? 2,
                        groupingMode: checkpoint["groupingMode"]?.stringValue == "sequential" ? .sequential : .global,
                        signal: context.signal,
                        onProgress: onProgress
                    )
                    return true
                }
                try await similarityService.analyze(
                    sessionId: job.scopeId,
                    threshold: checkpoint["threshold"]?.numberValue,
                    minGroupSize: checkpoint["minGroupSize"]?.numberValue,
                    groupingMode: checkpoint["groupingMode"]?.stringValue == "sequential" ? .sequential : .global,
                    signal: context.signal,
                    onProgress: onProgress
                )
                return true
            }),

            (.duplicateScan, { job, context in
                // TS duplicate.ipc.ts:11-20：checkpoint.visualThreshold 为 number
                // 时透传，否则 undefined。
                let result = try await duplicateService.scanDuplicates(
                    sessionId: job.scopeId,
                    visualThreshold: job.checkpoint["visualThreshold"]?.numberValue,
                    signal: context.signal,
                    onProgress: { current, total, phase in
                        context.updateProgress(JobProgressUpdate(
                            current: current, total: total, phase: phase, checkpoint: job.checkpoint))
                    }
                )
                return result
            }),

            // TS 源: face-kw.ipc.ts:24-40 —— face.analyze executor。job abort 经
            // signal handler 传播给 FaceKwService 的自持 controller（TS
            // addEventListener('abort') 语义；JobAbortSignal.addHandler 即等价物）。
            (.faceAnalyze, { job, context in
                context.signal.addHandler {
                    faceKwService.cancel(sessionId: job.scopeId)
                }
                let checkpoint = job.checkpoint
                let result = try await faceKwService.analyze(
                    sessionId: job.scopeId,
                    detectorPath: checkpoint["detectorPath"]?.stringValue ?? "models/face_detector.onnx",
                    encoderPath: checkpoint["encoderPath"]?.stringValue ?? "models/face_encoder.onnx",
                    eps: checkpoint["eps"]?.numberValue,
                    minPts: checkpoint["minSamples"]?.numberValue,
                    onProgress: { current, total, phase in
                        context.updateProgress(JobProgressUpdate(
                            current: current, total: total, phase: phase, checkpoint: checkpoint))
                    }
                )
                return result
            }),

            // TS 源: quality.ipc.ts:7-12 —— quality.score executor（photoIds 从
            // checkpoint 还原，TS 非数组过滤语义）。
            // quality.score = 技术质量 + 模型信号两段。第二段失败不改变第一段已提交的
            // 结果：模型失败只记 failed 行，job 仍成功（技术质量是主产物）。
            (.qualityScore, { job, context in
                let photoIds = job.checkpoint["photoIds"]?.arrayElements?.compactMap(\.stringValue)
                let expectedIndex = job.checkpoint["expectedQualityIndex"]?.numberValue.flatMap { Int(exactly: $0) }
                func requireCurrentIndex() throws {
                    if let expectedIndex, try sessionService.indexSequence(sessionId: job.scopeId) != expectedIndex {
                        throw DBError.message("工作区内容已变化，请重新运行质量分析")
                    }
                }
                try requireCurrentIndex()
                let results = try await qualityService.analyze(
                    sessionId: job.scopeId,
                    photoIds: photoIds,
                    context: context,
                    expectedIndexSequence: expectedIndex
                )
                try context.throwIfCancelled()
                // 只有设置开关决定是否跑模型段：checkpoint["modelReview"] 从来没有生产者，
                // 之前那条 `?? true` 只是死代码（读的人会以为存在按任务关闭的入口）。
                let runModel = modelReviewEnabled()
                if runModel {
                    do {
                        _ = try await modelReviewService.analyze(
                            sessionId: job.scopeId,
                            photoIds: photoIds,
                            isCancelled: { context.signal.aborted },
                            onProgress: { current, total in
                                context.updateProgress(JobProgressUpdate(
                                    current: current, total: total, phase: "model.review"))
                            })
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // 模型段失败不拖垮技术质量：结果行已按 failed 落库，job 继续。
                        GatherLogger.log("model.review stage failed: \(error)", level: .warn)
                    }
                }
                try requireCurrentIndex()
                return results
            }),

            // TS 源: indexer.ipc.ts:26-67 —— metadata.scan executor：扫描 →
            // 元数据提取 → 资产链接对账 → checkpoint 落结果（恢复语义），
            // 剩余待回填 checksum 时入队 checksum.backfill。
            (.metadataScan, { [indexerService, metadataService, photoRepo, assetRepo, jobService] job, context in
                let scope = try MetadataScanScope(checkpoint: job.checkpoint)
                let (result, coverage) = try await indexerService.scanSession(
                    sessionId: job.scopeId,
                    scope: scope,
                    context: context
                )
                try context.throwIfCancelled()
                let photoIds: [String]
                if coverage?.paths.isEmpty == true {
                    photoIds = []
                } else {
                    photoIds = try photoRepo.getBySessionLookup(sessionId: job.scopeId).compactMap { photo in
                        guard photo.status != "missing" else { return nil }
                        if let coverage {
                            // Reuse the normalized path only while its stored spelling is unchanged.
                            let path = coverage.knownPaths[photo.filepath] ?? ScanPath.canonical(photo.filepath)
                            guard coverage.paths.contains(path) else { return nil }
                        }
                        return photo.id
                    }
                }
                context.updateProgress(JobProgressUpdate(
                    current: 0, total: photoIds.count, phase: "index.metadata-read"
                ))
                _ = try await metadataService.getMetadata(photoIds: photoIds)
                _ = try assetRepo.reconcileRawJpegLinks(job.scopeId)
                // P1：导入触发的扫描把新照片接给 quality.score（技术质量 + 模型信号）。
                if job.checkpoint["autoQuality"]?.boolValue == true, !photoIds.isEmpty {
                    do {
                        let indexSequence = try sessionService.indexSequence(sessionId: job.scopeId)
                        _ = try jobService.create(AITriageAutoPipeline.qualityJobParams(
                            sessionId: job.scopeId, indexSequence: indexSequence))
                    } catch {
                        GatherLogger.log(
                            "auto-triage quality enqueue failed: \(error)", level: .warn)
                    }
                }
                // 保留原扫描请求，显式重试同一任务时可以重新读取范围。
                var checkpoint = job.checkpoint
                checkpoint["result"] = try Self.encodeJSONValue(result)
                context.updateCheckpoint(checkpoint)
                context.updateProgress(JobProgressUpdate(
                    current: photoIds.count, total: photoIds.count, phase: "index.metadata-done"
                ))
                if (try indexerService.pendingChecksums(sessionId: job.scopeId)) > 0 {
                    _ = try jobService.create(JobCreateParams(
                        type: .checksumBackfill,
                        scopeType: "session",
                        scopeId: job.scopeId,
                        dedupeKey: "checksum.backfill:\(job.scopeId)"
                    ))
                }
                return result
            }),

            // TS 源: indexer.ipc.ts:26-32 —— checksum.backfill executor（后台回填
            // 懒索引留下的空 checksum）。
            (.checksumBackfill, { job, context in
                // P1-3：ingest.run 复用 checksum.backfill 载体（schema CHECK 不允许新 type），
                // 由 checkpoint.operation 分派；请求完整编码在 checkpoint。
                if job.checkpoint["operation"]?.stringValue == "ingest" {
                    let payload = try SessionIngestRunner.decode(job.checkpoint)
                    let runner = SessionIngestRunner(sessionService: sessionService)
                    let journalURL = payload.moveInsteadOfCopy
                        ? try moveJournalURL(catalogPath: ingestCatalogPath, jobID: job.id)
                        : nil
                    let result = try await runner.run(payload, context: context, moveJournalURL: journalURL)
                    // P1：导入收尾后自动初审（默认关；用户开 triage_auto_generate）。
                    // 取消/全部跳过不触发；扫描只针对本会话，quality 只跑新登记的照片。
                    if !context.signal.aborted,
                       triageAutoGenerateEnabled(),
                       result.registered > 0 {
                        do {
                            _ = try jobService.create(.metadataScan(
                                sessionId: job.scopeId, scope: .workspace,
                                autoQuality: true, generation: job.id))
                        } catch {
                            GatherLogger.log(
                                "auto-triage scan enqueue failed: \(error)", level: .warn)
                        }
                    }
                    return result
                }
                let result = try await indexerService.backfillChecksums(
                    sessionId: job.scopeId,
                    context: context
                )
                return result
            }),

            // TS image.ipc.ts：缩略图预加载是低优先级可恢复任务；ImageIO
            // 解码失败按单张跳过，JobService 仍负责取消/心跳/终态。
            (.thumbnailBuild, { job, context in
                let paths = job.checkpoint["paths"]?.arrayElements?.compactMap(\.stringValue) ?? []
                let size = Int(job.checkpoint["size"]?.numberValue ?? 1024)
                return try imagePreloadService.buildThumbnails(
                    paths: paths,
                    size: size,
                    signal: context.signal,
                    onProgress: { current, total in
                        context.updateProgress(JobProgressUpdate(
                            current: current, total: total, phase: "thumbnail.building",
                            checkpoint: [
                                "paths": .array(paths.map(JSONValue.string)),
                                "size": .number(Double(size)),
                                "nextPathIndex": .number(Double(current)),
                            ]
                        ))
                    }
                )
            }),

            // TS export.ipc.ts：断点状态以 checkpoint 为唯一持久化来源，
            // 避免导出中途退出后重新生成同名文件。
            (.outputRun, { job, context in
                // 整套交付：checkpoint 带 outputRun=true + input（配方/根目录/联系表）。
                if job.checkpoint["outputRun"]?.boolValue == true {
                    let input: OutputRunInput = try decodeJSON(
                        OutputRunInput.self, from: job.checkpoint["input"] ?? .object([:]))
                    // 取消：把 job 的取消信号同时接到「当前配方导出」与编排层，
                    // 否则 UI 显示已取消、磁盘还在写剩余配方/画廊/联系表。
                    context.signal.addHandler { exportService.cancel(runId: job.id) }
                    var storedResume: [String: OutputRecipeResume] = [:]
                    var latestCheckpoint = job.checkpoint
                    if let resumeValue = job.checkpoint["resume"] {
                        do {
                            storedResume = try decodeJSON(
                                [String: OutputRecipeResume].self, from: resumeValue)
                        } catch {
                            storedResume = [:]
                        }
                    }
                    let summary = try outputService.run(
                        input: input,
                        runId: job.id,
                        isCancelled: { context.signal.aborted },
                        resume: storedResume,
                        persistRecipeResume: { recipeId, state in
                            storedResume[recipeId] = state
                            var merged = latestCheckpoint
                            merged["resume"] = try Self.encodeJSONValue(storedResume)
                            try context.persistCheckpoint(merged)
                            latestCheckpoint = merged
                        }
                    ) { progress in
                        context.updateProgress(JobProgressUpdate(
                            current: progress.current, total: max(1, progress.total),
                            message: "output.\(progress.recipeIndex + 1)/\(progress.recipeCount)"))
                    }
                    // 与单导出同一约定：checkpoint 是工作区「已导出/已交付」判定的
                    // 唯一来源；0 成功 + 有失败必须抛错，不能落 succeeded。
                    let totalExported = summary.recipes.reduce(0) { $0 + $1.exported }
                    let totalFailed = summary.recipes.reduce(0) { $0 + $1.failed }
                    let totalFiles = summary.recipes.reduce(0) { $0 + $1.exported + $1.failed + $1.skipped }
                    let errors = summary.recipes.flatMap(\.errors)
                    // 合并而不是整块替换：retry 复用同一行 checkpoint，
                    // 抹掉 outputRun/input 会让重试落到单导出分支并解码失败。
                    // 必须基于运行中最新的 checkpoint（含 onRecipeResume 写入的 resume），
                    // 否则成功收尾会丢掉续跑状态，下一次运行会整目录重导成 _2。
                    var finalCheckpoint = latestCheckpoint
                    finalCheckpoint["exported"] = .number(Double(totalExported))
                    finalCheckpoint["failed"] = .number(Double(totalFailed))
                    finalCheckpoint["skipped"] = .number(Double(summary.recipes.reduce(0) { $0 + $1.skipped }))
                    finalCheckpoint["totalFiles"] = .number(Double(totalFiles))
                    finalCheckpoint["errors"] = .array(errors.prefix(10).map(JSONValue.string))
                    finalCheckpoint["manifestPath"] = .string(summary.manifestPath)
                    finalCheckpoint["outputRun"] = .bool(true)
                    context.updateCheckpoint(finalCheckpoint)
                    if totalExported == 0, totalFailed > 0 {
                        throw ExportServiceError.allFilesFailed(totalFailed)
                    }
                    return summary
                }
                let options: ExportOptions = try decodeJSON(
                    ExportOptions.self,
                    from: job.checkpoint["options"] ?? .object([:])
                )
                let deliveryFingerprint = job.checkpoint["deliveryFingerprint"]?.stringValue
                let resumeFingerprint = try exportService.deliveryFingerprint(
                    sessionId: job.scopeId, options: options, namingDate: Date(timeIntervalSince1970: 0))
                if let previous = job.checkpoint["resumeFingerprint"]?.stringValue, previous != resumeFingerprint {
                    throw ExportServiceError.sourceChanged
                }
                let reuseCheckpoint = deliveryFingerprint != nil
                var destinations = reuseCheckpoint
                    ? job.checkpoint["destinations"]?.objectValue?.compactMapValues(\.stringValue) ?? [:] : [:]
                var completedIds = Set(reuseCheckpoint
                    ? job.checkpoint["completedPhotoIds"]?.arrayElements?.compactMap(\.stringValue) ?? [] : [])
                var versions = reuseCheckpoint
                    ? job.checkpoint["sidecarVersions"]?.objectValue?.compactMapValues(\.stringValue) ?? [:] : [:]
                var digests = reuseCheckpoint
                    ? job.checkpoint["fileDigests"]?.objectValue?.compactMapValues(\.stringValue) ?? [:] : [:]
                let publicationID = job.checkpoint["publicationID"]?.stringValue ?? job.id
                var latestCheckpoint = job.checkpoint
                latestCheckpoint["publicationID"] = .string(publicationID)
                latestCheckpoint["resumeFingerprint"] = .string(resumeFingerprint)
                if deliveryFingerprint == nil {
                    latestCheckpoint["deliveryFingerprint"] = .string(resumeFingerprint)
                }

                // Progress contains counts only. The two checkpoint barriers
                // write the frozen plan and the verified completion map.
                let result = try exportService.execute(
                    sessionId: job.scopeId, options: options, runId: job.id,
                    onProgress: { progress in
                        context.updateProgress(JobProgressUpdate(
                            current: progress.current, total: progress.total,
                            message: progress.status == "error" ? (progress.errorMessage ?? "export.error") : "export.processing"))
                    },
                    resume: NativeExportResumeState(
                        destinations: destinations,
                        completedPhotoIds: completedIds,
                        sidecarVersions: versions,
                        fileDigests: digests,
                        publicationID: publicationID,
                        onPlanned: { photoId, name in destinations[photoId] = name },
                        onFileVerified: { photoId, digest in digests[photoId] = digest },
                        onCompleted: { photoId, version in
                            versions[photoId] = version
                            completedIds.insert(photoId)
                        },
                        persistCheckpoint: {
                            latestCheckpoint["destinations"] = .object(destinations.mapValues(JSONValue.string))
                            latestCheckpoint["completedPhotoIds"] = .array(completedIds.sorted().map(JSONValue.string))
                            latestCheckpoint["sidecarVersions"] = .object(versions.mapValues(JSONValue.string))
                            latestCheckpoint["fileDigests"] = .object(digests.mapValues(JSONValue.string))
                            try context.persistCheckpoint(latestCheckpoint)
                        }),
                    shouldCancel: { context.signal.aborted })
                latestCheckpoint["exported"] = .number(Double(result.exported))
                latestCheckpoint["failed"] = .number(Double(result.failed))
                latestCheckpoint["skipped"] = .number(Double(result.skipped))
                latestCheckpoint["totalFiles"] = .number(Double(result.totalFiles))
                latestCheckpoint["errors"] = .array(result.errors.prefix(10).map(JSONValue.string))
                context.updateCheckpoint(latestCheckpoint)
                // D02：零成功 + 有失败 = 本次交付没有产出任何文件。执行器原先正常返回，
                // JobService 因此写 'succeeded'、WorkspaceStatusService 推导出「已导出」，
                // 任务中心也把它当成功任务——全失败被当成交付完成。与写回同一约定：
                // 仍有未处理的失败就必须抛错误码，不得谎报成功。
                if result.exported == 0, result.failed > 0 {
                    throw ExportServiceError.allFilesFailed(result.failed)
                }
                return result
            }),
        ]
    }

    /// JSONValue → Codable（JSONDecoder 往返；解码失败为契约漂移，抛原始错误）。
    private static func decodeJSON<T: Decodable>(_ type: T.Type, from value: JSONValue) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(value))
    }

    /// Encodable → JSONValue（checkpoint 的通用编码入口）。
    ///
    /// 为什么不复用 GatherUI 的同名便利初始化（Support/JSONValueDecoding.swift）：
    /// #3 把 workflow 搬进 core 后那条初始化在 UI target 里，core 不能依赖 UI。
    /// 这里留一份 3 行本地实现，比把 UI 扩展上移到 GatherProtocol（涨公开面）更小。
    private static func encodeJSONValue<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }
}
