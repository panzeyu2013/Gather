// WP5b：FaceKwService 拆分（纯移动，行为不变）——Analyze。
// 源：HEAD 95f0075 的 Services/FaceKwService.swift；仅调整跨文件访问级。
// P0-1（计划 01-perf-kernels.md §2.1）：analyze 的照片解码改为有界并发（默认
// min(6, activeProcessorCount - 2)），照片级落库从
// 每张一事务改为每批一事务。
// P1（rev-swift 并发复审）：①批事务失败降级为逐张重试（只计真正失败的照片）；
// ②解码并发不再借用 face_inference_parallel_workers；③取消即抛，不冲刷待提交批
// （默认 provider 在 abort 后每图先抛 → 冲刷是 no-op；注入 provider 会落库，违背取消语义）。

import Foundation
import Synchronization
import GatherAnalysis
import GatherPersistence
import GatherDelivery
import GatherProtocol

extension FaceKwService {
    // ─────────────────────────── analyze ───────────────────────────

    /// TS: analyze（fkw.analyze executor 主体）。detectorPath/encoderPath 为
    /// 模型路径；eps/minPts 缺省走设置（default_eps / default_min_samples）。
    public func analyze(
        sessionId: String,
        detectorPath: String,
        encoderPath: String,
        eps: Double? = nil,
        minPts: Double? = nil,
        onProgress: ProgressHandler? = nil
    ) async throws -> FaceAnalysisResult {
        let epsValue = eps ?? settings.double(.defaultEps)
        let minPtsValue = minPts ?? Self.configuredMinimumSamples(from: settings)
        try validateFaceClusteringParameters(eps: epsValue, minPts: minPtsValue)
        let signal = JobAbortSignal()
        try claimController(signal, for: sessionId)
        defer { removeControllerIfCurrent(signal, for: sessionId) }

        let preference = selectedAnalysisBackend
        let backend = resolveAnalysisBackend(preference)
        do {
            if backend == .macOS {
                guard let systemFaceDirectory else { throw SystemFaceAnalysisError.unavailable }
                return try await analyzeWithSystem(
                    sessionId: sessionId, directory: systemFaceDirectory,
                    eps: epsValue, minPts: Int(minPtsValue), signal: signal, onProgress: onProgress)
            }
            if backend == .fused && systemFaceDirectory == nil { throw SystemFaceAnalysisError.unavailable }
            return try await analyzeWithVision(
                sessionId: sessionId, detectorPath: detectorPath, encoderPath: encoderPath,
                eps: epsValue, minPts: minPtsValue, backend: backend, useSystemIdentityHints: preference == .fused,
                signal: signal, onProgress: onProgress)
        } catch is CancellationError {
            return FaceAnalysisResult(status: "cancelled", detectionFailures: 0, encodingFailures: 0)
        } catch is JobCancelledError {
            return FaceAnalysisResult(status: "cancelled", detectionFailures: 0, encodingFailures: 0)
        } catch let error as SystemFaceExecutionError where preference == .automatic {
            GatherLogger.log("System face detection failed; retrying with Vision and Core ML: \(error)", level: .warn)
            onProgress?(0, 0, "face.vision-fallback")
            return try await analyzeWithVision(
                sessionId: sessionId, detectorPath: detectorPath, encoderPath: encoderPath,
                eps: epsValue, minPts: minPtsValue, backend: .visionCoreML,
                useCachedFusion: true, signal: signal, onProgress: onProgress)
        }
    }

    private func analyzeWithVision(
        sessionId: String,
        detectorPath: String,
        encoderPath: String,
        eps epsValue: Double,
        minPts minPtsValue: Double,
        backend: FaceAnalysisBackend,
        useSystemIdentityHints: Bool = false,
        useCachedFusion: Bool = false,
        signal: JobAbortSignal,
        onProgress: ProgressHandler?
    ) async throws -> FaceAnalysisResult {
        let clusterOptions = Self.clusterOptions(from: settings)

        var detectionFailures = 0
        var encodingFailures = 0
        /// 检测到脸但一张都没编码成功的照片数（保留旧观测/旧状态，见写入分支）。
        var encodingFailedPhotos = 0
        var totalFaces = 0
        /// A 阶段是否已提交过任何观测/状态变更。用于失败/取消时
        /// 判断是否必须清 cluster_signature（A 与 C 之间的"观测新、簇旧"窗口）。
        var observationsChanged = false
        var runId: Int64 = 0
        var runStatus = "failed"

        defer {
            if runId != 0 {
                try? finalizeAnalysisRun(runId: runId, status: runStatus)
            }
        }

        do {
            guard try sessionRepo.get(id: sessionId) != nil else {
                throw FaceKwServiceError.sessionNotFound
            }
            // sessions.analysis_status 不再由本服务写入：分析状态真相源是
            // analysis_jobs（派生读），run 终态在 analysis_runs。
            onProgress?(0, 0, "face.init")

            // TS 的 onnx_threads 用于 worker 线程预算分摊；Vision 无 ONNX
            // 线程池，该设置在此保留读取语义（见 FaceKwService.swift 文件头差异说明）但不消费。
            let encoderInputSize = settings.int(.encoderInputSize)
            let embeddingDim = settings.int(.embeddingDim)
            // 照片与 index_seq 快照共享一个读事务（design §8）。
            let snapshot = try faceAnalysisSnapshot(sessionId: sessionId)
            if snapshot.photos.isEmpty { throw FaceKwServiceError.noPhotos }
            if signal.aborted { throw JobCancelledError() }
            runId = try startAnalysisRun(
                sessionId: sessionId,
                kind: "face",
                photoCount: snapshot.photos.count,
                indexSeq: snapshot.indexSeq,
                params: FaceRunParams(
                    detectorPath: detectorPath,
                    encoderPath: encoderPath,
                    eps: epsValue,
                    minPts: Int(minPtsValue),
                    backend: backend
                )
            )

            let primaryDetectionSize = settings.int(.detectInputSize)
            let secondaryDetectionSize = settings.int(.detectSecondaryInputSize)
            let confidenceThreshold = settings.double(.detectConfidence)
            let previewMaxDimension = min(8192, max(640, settings.int(.facePreviewMaxDimension)))
            let nmsThreshold = settings.double(.nmsThreshold)
            let maxDetections = settings.int(.maxDetections)
            let usesDirectPixels = Self.visionAvailable && inferenceProvider == nil && decodeProvider == nil
            // 嵌入模型规格：空路径 = 随应用分发的 SFace；自定义模型必须可加载——
            // 配置错误在这里就失败，而不是把两种向量空间混进同一列（见 EmbeddingModel）。
            // 一次运行只创建**一个**嵌入实例，签名与推理共用（见 FaceInferenceEngine.init）：
            // 否则"签名算完后模型文件被替换"会让本次运行用 A 的签名标注 B 的向量。
            let embeddingModelPath = settings.string(.faceEmbeddingModelPath)
            let modelVersion = settings.string(.faceEmbeddingModelVersion)
            let computeUnits = settings.string(.faceComputeUnits)
            let embedder = try FaceEmbeddingModelFactory.make(
                modelPath: embeddingModelPath, modelVersion: modelVersion, computeUnits: computeUnits)
            let embeddingSpace = Self.faceEmbeddingSpace(embedder.spec.signature, directPixels: usesDirectPixels)
            let visionSignature = Self.makeAnalysisSignature(
                detectorPath: detectorPath,
                encoderPath: encoderPath,
                primaryDetectionSize: primaryDetectionSize,
                secondaryDetectionSize: secondaryDetectionSize,
                confidenceThreshold: confidenceThreshold,
                encoderInputSize: encoderInputSize,
                embeddingDim: embeddingDim,
                previewMaxDimension: previewMaxDimension,
                embeddingSpec: embeddingSpace, nmsThreshold: nmsThreshold, maxDetections: maxDetections
            )
            let fusedSignature = Self.addSignatureField(
                visionSignature, key: "systemDetection",
                value: "v1-\(SystemFaceAnalyzer.engineVersion)")
            let analysisSignature = backend == .fused ? fusedSignature : visionSignature
            let weakSignature = Self.addSignatureField(
                analysisSignature, key: "detectionSource", value: FaceDetectionSource.systemOnly.rawValue)
            let weakFallbackSignature = backend == .fused
                ? Self.addSignatureField(visionSignature, key: "detectionSource", value: FaceDetectionSource.systemOnly.rawValue)
                : weakSignature

            var analysisStates = try faceRepo.getAnalysisStates(sessionId)
            func isCached(_ photoId: String, size: Int64, mtimeMs: Double) -> Bool {
                let state = analysisStates[photoId]
                let expected = useCachedFusion && state?.analysisSignature == fusedSignature
                    ? fusedSignature : analysisSignature
                return Self.isCacheValid(
                    state, sourceSize: size, sourceMtimeMs: mtimeMs, analysisSignature: expected)
            }
            let totalPhotos = snapshot.photos.count
            // 文件 stat：ENOENT 视为缺失（清观察，防陈旧聚类）；其他失败
            // 留给主循环计检测失败（TS 语义，见 face-kw.service.ts:169-197）。
            let sourceStats = await Self.statPhotos(snapshot.photos)

            let clusterSignature = Self.clusterSignature(
                eps: epsValue, minPts: Int(minPtsValue), options: clusterOptions)
            if signal.aborted || Task.isCancelled { throw JobCancelledError() }
            let publishedSignature = try? faceRepo.getClusterSignature(sessionId)
            if publishedSignature == clusterSignature, sourceStats.count == totalPhotos,
               sourceStats.allSatisfy({ photoId, stat in
                   guard case let .ok(size, mtimeMs) = stat else { return false }
                   return isCached(photoId, size: size, mtimeMs: mtimeMs)
               }) {
                // A completed grouping with zero clusters is also reusable. Skip
                // loading face vectors and cluster rows for a fully cached run.
                onProgress?(totalPhotos, totalPhotos, "face.cached-clusters")
                runStatus = "ok"
                return FaceAnalysisResult(status: "done", detectionFailures: detectionFailures, encodingFailures: encodingFailures)
            }

            var missingPhotoIds = Set<String>()
            for (photoId, stat) in sourceStats {
                if case .missing = stat { missingPhotoIds.insert(photoId) }
            }
            let visibleIds = Set(snapshot.photos.map(\.id)).subtracting(missingPhotoIds)
            var cachedCounts: [String: Int] = [:]
            var previousSignatures = Set<String>()
            for row in try faceRepo.observationCountsBySignature(sessionId) where visibleIds.contains(row.photoId) {
                cachedCounts[row.photoId, default: 0] += row.count
                previousSignatures.insert(row.analysisSignature)
            }
            let migratingModel = previousSignatures.contains {
                FaceIdentityPolicy.modelSpace(analysisSignature: $0) != embeddingSpace
            }
            // B consumes model migrations and reused observations as an overlay.
            // C publishes them atomically with the derived cluster links.
            var prepared: [String: PreparedObservations] = [:]

            // Read reusable rows as an overlay. Replacing them here would detach
            // published cluster members before clustering or cancellation completes.
            var reuseTargets: [FaceReuseTarget] = []
            for photo in snapshot.photos {
                guard let assetFileId = photo.assetFileId,
                      case .ok(let size, let mtimeMs)? = sourceStats[photo.id] else { continue }
                if isCached(photo.id, size: size, mtimeMs: mtimeMs) { continue }
                reuseTargets.append(FaceReuseTarget(
                    photoId: photo.id,
                    assetFileId: assetFileId,
                    sourceFileSize: size,
                    sourceFileMtimeMs: mtimeMs
                ))
            }
            if !migratingModel && !reuseTargets.isEmpty {
                let reused = try transactions.transaction {
                    try faceRepo.reusableObservationsForAssetFile(
                        targets: reuseTargets, analysisSignature: analysisSignature)
                }
                for target in reuseTargets {
                    guard let observations = reused[target.photoId] else { continue }
                    prepared[target.photoId] = PreparedObservations(
                        observations: observations, sourceFileSize: target.sourceFileSize,
                        sourceFileMtimeMs: target.sourceFileMtimeMs,
                        analysisSignature: analysisSignature, complete: true)
                    analysisStates[target.photoId] = FaceAnalysisState(
                        sourceFileSize: target.sourceFileSize, sourceFileMtimeMs: target.sourceFileMtimeMs,
                        analysisSignature: analysisSignature)
                }
            }

            let photosNeedingAnalysis = snapshot.photos.filter { photo in
                guard case .ok(let size, let mtimeMs)? = sourceStats[photo.id] else { return false }
                return !isCached(photo.id, size: size, mtimeMs: mtimeMs)
            }
            let signatureMatches = prepared.isEmpty && publishedSignature == clusterSignature
            let hasClusters = signatureMatches ? try faceRepo.hasClusters(sessionId) : false

            var systemFaces: [String: [SystemFace]] = [:]
            var nativeAssets: [SystemFaceAsset] = []
            if backend == .fused, let systemFaceDirectory, !photosNeedingAnalysis.isEmpty {
                nativeAssets = snapshot.photos.compactMap { photo -> SystemFaceAsset? in
                    guard case let .ok(size, mtimeMs)? = sourceStats[photo.id] else { return nil }
                    return SystemFaceAsset(photoId: photo.id, path: photo.filepath, size: size, modifiedAt: mtimeMs)
                }
                let requested = Set(photosNeedingAnalysis.map(\.id))
                systemFaces = try await readSystemDetections(
                    sessionId: sessionId, assets: nativeAssets, directory: systemFaceDirectory,
                    maxDimension: previewMaxDimension, mode: .detection, requestedPhotoIds: requested,
                    signal: signal, onProgress: onProgress)
                let missed = requested.count - systemFaces.count
                if missed > 0 {
                    GatherLogger.log("System detector could not prepare \(missed) photo(s); using Vision for those photos.", level: .warn)
                }
            }

            // Keep a single stream of ordered writes for the pixel path.
            let requestedWorkers = usesDirectPixels ? 1 : max(1, min(2, settings.int(.faceInferenceParallelWorkers)))
            let inferenceConfig = FaceInferenceConfig(
                confidenceThreshold: confidenceThreshold,
                nmsThreshold: nmsThreshold,
                maxDetections: maxDetections,
                embeddingDim: embeddingDim,
                primaryInputSize: primaryDetectionSize,
                secondaryInputSize: secondaryDetectionSize,
                encodeInputSize: encoderInputSize,
                fallbackToOnnxEnabled: false,
                faceEmbeddingModelPath: embeddingModelPath,
                faceEmbeddingModelVersion: modelVersion
            )
            // 旧集群与角色绑定刻意保留到新结果就绪（TS 注释 270-272）：失败
            // 的推理不得摧毁用户已绑定的集群与角色名。
            if !photosNeedingAnalysis.isEmpty && inferenceProvider == nil && !Self.visionAvailable {
                throw FaceKwServiceError.workersInitFailed
            }
            let provider: LocalFaceInferenceProvider
            if let inferenceProvider {
                provider = { images, config, signal, _ in
                    let bytes = images.compactMap(\.encodedData)
                    guard bytes.count == images.count else { throw FaceKwServiceError.workersInitFailed }
                    return try await inferenceProvider(bytes, config, signal)
                }
            } else {
                guard Self.visionAvailable else { throw FaceKwServiceError.workersInitFailed }
                provider = Self.makeDefaultProvider(config: inferenceConfig, embedder: embedder)
            }
            let decode = decodeProvider

            onProgress?(0, totalPhotos, "face.detect")

            // 保留字节注入路径的批组成。直通像素路径按未经压缩的帧估算上限。
            let configuredBatchWindow = max(1, min(8, settings.int(.faceDecodeConcurrency)))
            // 解码并发度见 resolveDecodeConcurrency（纯性能旋钮，自动值按机器推导，
            // 不另建设置键以免动 SettingsKey/preferenceKeys/oracle 三处）。
            // 注入 decodeProvider 时只能串行解码：DecodeProvider 是普通（非 @Sendable）
            // 闭包，Swift 6 下把它跨隔离域传进子任务是硬错误；默认 ImageIO 路径走
            // 静态方法、子任务只捕获 Sendable 值，因此可以安全并发。
            let parallelWorkers = settings.int(.faceInferenceParallelWorkers)
            let configuredDecodeConcurrency = Self.resolveDecodeConcurrency(
                parallelWorkers: parallelWorkers,
                processorCount: ProcessInfo.processInfo.activeProcessorCount)
            let (batchWindow, decodeConcurrency) = usesDirectPixels
                ? Self.directPixelWindows(maxDimension: previewMaxDimension,
                                          batchWindow: configuredBatchWindow,
                                          decodeConcurrency: configuredDecodeConcurrency)
                : (configuredBatchWindow, configuredDecodeConcurrency)
            let photoPaths = snapshot.photos.map(\.filepath)

            // TS: applyInferenceResult（替换旧观察只在推理成功之后；失败批次
            // 不得摧毁该照片先前有效的检测）。P0-1：逐张调用点不再落库——照片级写入
            // 先攒进 `writes`，由 flushBatch 在**一个**批事务里按索引序提交（旧实现
            // 每张照片一次 transactions.transaction，1 万张 = 1 万次提交）。
            func applyInferenceResult(
                index: Int,
                item: FaceInferenceItem,
                writes: inout [FaceObservationWrite]
            ) {
                let photo = snapshot.photos[index]
                guard case .ok(let size, let mtimeMs)? = sourceStats[photo.id] else { return }
                if backend == .fused {
                    guard case let .ok(currentSize, currentMtime) = Self.sourceStat(photo.filepath),
                          currentSize == size, currentMtime == mtimeMs else {
                        detectionFailures += 1
                        return
                    }
                }
                if let error = item.error {
                    detectionFailures += 1
                    GatherLogger.log("Face detection failed for \(photo.filepath) \(error)", level: .warn)
                    return
                }
                // A missing native result is different from a successful detection
                // with no faces. The former remains eligible for fusion on retry.
                let fallingBack = backend == .fused && systemFaces[photo.id] == nil
                let photoSignature = fallingBack ? visionSignature : analysisSignature
                let tentativeSignature = fallingBack ? weakFallbackSignature : weakSignature
                let observations = item.observations.map { face in
                    FaceObservationInput(
                        photoId: photo.id,
                        bboxX: face.bbox.count > 0 ? face.bbox[0] : 0,
                        bboxY: face.bbox.count > 1 ? face.bbox[1] : 0,
                        bboxW: face.bbox.count > 2 ? face.bbox[2] : 0,
                        bboxH: face.bbox.count > 3 ? face.bbox[3] : 0,
                        embedding: face.embedding.map { Float($0) },
                        confidence: face.confidence,
                        sourceFileSize: size,
                        sourceFileMtimeMs: mtimeMs,
                        analysisSignature: face.detectionSource == .systemOnly ? tentativeSignature : photoSignature,
                        quality: face.quality,
                        faceSizePx: face.faceSizePx,
                        rollDegrees: face.rollDegrees,
                        modelId: face.modelId,
                        modelVersion: face.modelVersion,
                        embeddingDim: face.embedding.count
                    )
                }
                // "检测到脸但一张都没编码成功"的照片：**保留**旧观测与旧分析状态，
                // 既不 replaceObservationsByPhoto 也不 upsertAnalysisState。
                // 为什么：把这种情况当成"这张照片没有脸"会删掉旧观测、写下 analysis_state
                // 使其永不再重试，随后重聚类还会连带清掉旧簇与人工绑定——即"模型配错一次
                // 就静默摧毁用户工作"（对抗审查阻断项 2）。保留旧状态后，下次运行仍会
                // 重试这张照片，而本次 run 会带上 encodingFailures 让失败可见。
                let detectedFaces = item.observations.count + item.encodingFailures
                let photoEncodingsAllFailed = item.observations.isEmpty && item.encodingFailures > 0
                encodingFailures += item.encodingFailures
                if detectedFaces > 0 {
                    totalFaces += detectedFaces
                }
                // 只要有**任何**脸编码失败：这张照片就不算"分析完"，不写 analysis_state
                // （下次运行重试）。部分失败时仍然落库成功的脸（部分结果可见），全失败时
                // 连观测都不替换（保留旧数据）。
                // 反面教材（对抗验证 V1 实测）：1 成功 + 1 失败也写 state、且失败的脸被静默
                // 丢弃，第二次运行直接跳过这张照片 ⇒ 那些脸永不重试。
                let hasEncodingFailures = item.encodingFailures > 0
                if !photoEncodingsAllFailed {
                    if migratingModel {
                        // 模型迁移：旧观测必须保留到全部照片成功之后（见 C 阶段），
                        // A 只把结果放入内存覆盖层。
                        prepared[photo.id] = PreparedObservations(
                            observations: observations,
                            sourceFileSize: size,
                            sourceFileMtimeMs: mtimeMs,
                            analysisSignature: photoSignature,
                            complete: !hasEncodingFailures)
                    } else {
                        // A 的照片级写入意图：观测替换 + 分析状态同一批提交
                        // （checkpoint = face_analysis_state；取消/崩溃后由 isCacheValid 跳过）。
                        writes.append(FaceObservationWrite(
                            photoId: photo.id,
                            sourceFileSize: size,
                            sourceFileMtimeMs: mtimeMs,
                            observations: observations,
                            analysisSignature: photoSignature,
                            writesAnalysisState: !hasEncodingFailures))
                    }
                }
                if hasEncodingFailures {
                    encodingFailedPhotos += 1
                    GatherLogger.log(
                        "Face encoding failed for \(item.encodingFailures)/\(detectedFaces) face(s) in "
                            + "\(photo.filepath); keeping previous analysis state so it is retried "
                            + "(observations replaced: \(!photoEncodingsAllFailed))",
                        level: .warn
                    )
                }
            }

            // 字节注入仍按 worker 攒图批。默认像素在逐图推理后只攒轻量结果，
            // 写入批大小仍由 batchWindow 控制。
            var batchImages: [[FaceInferenceInput]] = Array(repeating: [], count: requestedWorkers)
            var batchIndices: [[Int]] = Array(repeating: [], count: requestedWorkers)
            var pixelResults: [FaceInferenceItem] = []

            // P0-1：一批一个事务，照片级语句按索引序串行执行（单写者不变）。
            // P1：批事务失败**不再整批连坐**。旧实现 catch 里
            // `detectionFailures += writes.count` 后整批回滚：一批里 1 张写失败会让
            // ≤batchWindow-1 张好照片一起不落库（也不写 analysis_state）→ 每轮重解码
            // 重推理、永不收敛，且 allDetectionsFailed 被这批虚增的失败污染成"整轮失败"。
            // 现在批失败只降级为逐张重试（见下），只把真正失败的那几张计入。
            func commitObservations(_ writes: [FaceObservationWrite]) throws {
                try transactions.transaction {
                    // On interruption, cached observations may be ahead of
                    // published clusters. Invalidate the old signature in the
                    // same transaction as the first checkpoint.
                    if !observationsChanged { try faceRepo.clearClusterSignature(sessionId: sessionId) }
                    for write in writes {
                        _ = try faceRepo.replaceObservationsByPhoto(
                            sessionId: sessionId, photoId: write.photoId,
                            observations: write.observations)
                        if write.writesAnalysisState {
                            try faceRepo.upsertAnalysisState(
                                sessionId: sessionId,
                                photoId: write.photoId,
                                sourceFileSize: write.sourceFileSize,
                                sourceFileMtimeMs: write.sourceFileMtimeMs,
                                analysisSignature: write.analysisSignature)
                        }
                    }
                }
            }

            /// 批事务失败后的降级路径：逐张单独事务重试，返回仍未写入成功的张数。
            /// 为什么逐张：一张写失败只应影响那张照片（旧观测/旧 analysis_state 原样
            /// 保留，下次运行由 isCacheValid 判否后重试），其余照片必须照常落库。
            func commitObservationsAfterBatchFailure(_ writes: [FaceObservationWrite]) -> Int {
                var failed = 0
                for write in writes {
                    do {
                        try commitObservations([write])
                        observationsChanged = true
                    } catch {
                        failed += 1
                        GatherLogger.log(
                            "Face observation write failed for photo \(write.photoId) "
                                + "in degraded per-photo retry: \(error)",
                            level: .warn)
                    }
                }
                return failed
            }

            func flushBatch(_ w: Int) async throws {
                guard !batchIndices[w].isEmpty else { return }
                if signal.aborted || Task.isCancelled { throw JobCancelledError() }
                let indices = batchIndices[w]
                batchIndices[w] = []
                let results: [FaceInferenceItem]
                if usesDirectPixels {
                    results = pixelResults
                    pixelResults = []
                } else {
                    let images = batchImages[w]
                    batchImages[w] = []
                    let hints = indices.map { systemFaces[snapshot.photos[$0].id] ?? [] }
                    results = try await provider(images, inferenceConfig, signal, hints)
                }
                if signal.aborted || Task.isCancelled { throw JobCancelledError() }
                guard results.count == indices.count else {
                    throw FaceKwServiceError.workersInitFailed
                }
                var writes: [FaceObservationWrite] = []
                writes.reserveCapacity(indices.count)
                for b in 0..<indices.count {
                    applyInferenceResult(index: indices[b], item: results[b], writes: &writes)
                }
                guard !writes.isEmpty else { return }
                do {
                    try commitObservations(writes)
                    observationsChanged = true
                } catch {
                    // 两条日志刻意分开：「批失败」是事务级事件，「单张失败」是降级路径里的
                    // 逐照片事件；运维据此区分"这一批回滚了"与"这张照片写不进去"。
                    let failed = commitObservationsAfterBatchFailure(writes)
                    detectionFailures += failed
                    GatherLogger.log(
                        "Face observation batch write failed for \(writes.count) photo(s) "
                            + "(worker \(w)): \(error); degraded to per-photo retry: "
                            + "\(writes.count - failed) committed, \(failed) failed",
                        level: .warn)
                }
            }

            // 先按快照规划需要解码的照片，进度、失败计数和落库仍按索引顺序执行。
            var plan: [FacePlannedStep] = []
            plan.reserveCapacity(totalPhotos)
            for index in 0..<totalPhotos {
                let photo = snapshot.photos[index]
                guard case .ok(let size, let mtimeMs)? = sourceStats[photo.id] else {
                    plan.append(missingPhotoIds.contains(photo.id) ? .missing(index) : .unreadable(index))
                    continue
                }
                if isCached(photo.id, size: size, mtimeMs: mtimeMs) {
                    plan.append(.cached(index))
                } else {
                    plan.append(.analyze(index))
                }
            }

            func consume(_ step: FacePlannedStep, _ input: FacePreparedPhoto?) async throws {
                if signal.aborted || Task.isCancelled { throw JobCancelledError() }
                switch step {
                case .missing(let index):
                    // ENOENT 照片在 C 阶段清理；不计算为检测失败。
                    onProgress?(index + 1, totalPhotos, "face.detect")
                case .unreadable(let index):
                    detectionFailures += 1
                    GatherLogger.log(
                        "Face detection failed for \(snapshot.photos[index].filepath) photo is not readable",
                        level: .warn)
                    onProgress?(index + 1, totalPhotos, "face.detect")
                case .cached(let index):
                    let photoId = snapshot.photos[index].id
                    totalFaces += prepared[photoId]?.observations.count ?? cachedCounts[photoId] ?? 0
                    onProgress?(index + 1, totalPhotos, "face.cached-faces")
                case .analyze(let index):
                    let photo = snapshot.photos[index]
                    let preparedPhoto: FacePreparedPhoto?
                    if let decode {
                        preparedPhoto = await decode(photo.filepath, previewMaxDimension).map { .preview(.encoded($0)) }
                    } else {
                        preparedPhoto = input
                    }
                    guard let preparedPhoto else {
                        detectionFailures += 1
                        GatherLogger.log("Face detection failed for \(photo.filepath)", level: .warn)
                        onProgress?(index + 1, totalPhotos, "face.detect")
                        return
                    }
                    let w = index % requestedWorkers
                    onProgress?(index + 1, totalPhotos, "face.detect")
                    switch preparedPhoto {
                    case .inferred(let result):
                        pixelResults.append(result)
                    case .preview(let preview):
                        if usesDirectPixels {
                            if signal.aborted || Task.isCancelled { throw JobCancelledError() }
                            let results = try await provider(
                                [preview], inferenceConfig, signal, [systemFaces[photo.id] ?? []])
                            guard let result = results.first, results.count == 1 else {
                                throw FaceKwServiceError.workersInitFailed
                            }
                            pixelResults.append(result)
                        } else {
                            batchImages[w].append(preview)
                        }
                    }
                    batchIndices[w].append(index)
                    if batchIndices[w].count >= batchWindow {
                        try await flushBatch(w)
                    }
                }
            }

            if usesDirectPixels {
                let frameLimit = batchWindow + decodeConcurrency - 1
                let capacity = backend == .visionCoreML
                    ? Self.directPixelPrefetchCapacity(
                        maxDimension: previewMaxDimension,
                        decodeConcurrency: decodeConcurrency,
                        frameLimit: frameLimit,
                        configuredBatchWindow: configuredBatchWindow,
                        configuredDecodeConcurrency: configuredDecodeConcurrency,
                        physicalMemory: ProcessInfo.processInfo.physicalMemory,
                        pendingPaths: plan.lazy.compactMap(\.decodeIndex).map { photoPaths[$0] })
                    : (decodeConcurrency: decodeConcurrency, frameLimit: frameLimit)
                var workLimit = capacity
                var prepare: @Sendable (Int) async throws -> FacePreparedPhoto? = { index in
                    Self.defaultDecode(path: photoPaths[index], maxDimension: previewMaxDimension, directPixels: true)
                        .map(FacePreparedPhoto.preview)
                }
                #if canImport(Vision)
                if backend == .visionCoreML, previewMaxDimension == 2048, capacity == (3, 4),
                   photosNeedingAnalysis.count >= 128, computeUnits == "auto",
                   embeddingModelPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Measure on long NEF batches. Each engine owns its Vision
                    // buffers and shares the serialized SFace model. Six slots
                    // keep decode work available while two images are in Vision.
                    let engines = [FaceInferenceEngine(config: inferenceConfig, embedder: embedder),
                                   FaceInferenceEngine(config: inferenceConfig, embedder: embedder)]
                    let nextLane = Mutex(0)
                    let isAborted: @Sendable () -> Bool = { signal.aborted }
                    workLimit = (6, 6)
                    prepare = { index in
                        guard let input = Self.defaultDecode(
                            path: photoPaths[index], maxDimension: previewMaxDimension, directPixels: true
                        ) else { return nil }
                        if signal.aborted || Task.isCancelled { throw JobCancelledError() }
                        let lane = nextLane.withLock { next in
                            let lane = next
                            next = 1 - lane
                            return lane
                        }
                        let items = try await engines[lane].analyzeBatch(inputs: [input], isAborted: isAborted)
                        return .inferred(Self.convert(items[0]))
                    }
                }
                #endif
                try await Self.forEachPrefetchedFaceStep(
                    plan, decodeConcurrency: workLimit.decodeConcurrency,
                    frameLimit: workLimit.frameLimit, signal: signal, decode: prepare, consume: consume)
            } else {
                // 字节路径沿用原有解码切片和批组成，注入解码仍在调用任务上执行。
                for start in stride(from: 0, to: plan.count, by: decodeConcurrency) {
                    if signal.aborted || Task.isCancelled { throw JobCancelledError() }
                    let slice = plan[start..<min(start + decodeConcurrency, plan.count)]
                    let indices = slice.compactMap(\.decodeIndex)
                    var decoded: [Int: FaceInferenceInput] = [:]
                    if decode == nil, !indices.isEmpty {
                        decoded = await Self.decodeConcurrently(
                            indices: indices, paths: photoPaths, maxDimension: previewMaxDimension,
                            concurrency: decodeConcurrency, signal: signal, using: { path, maxDimension in
                                Self.defaultDecode(path: path, maxDimension: maxDimension, directPixels: false)
                            })
                    }
                    for step in slice {
                        let input = step.decodeIndex.flatMap { decoded.removeValue(forKey: $0) }
                        try await consume(step, input.map(FacePreparedPhoto.preview))
                    }
                }
            }
            for w in 0..<requestedWorkers {
                try await flushBatch(w)
            }
            if signal.aborted { throw JobCancelledError() }
            if encodingFailedPhotos > 0 {
                GatherLogger.log(
                    "Face analysis kept previous observations/state for \(encodingFailedPhotos) "
                        + "photo(s) whose faces all failed to encode (will retry next run)",
                    level: .warn
                )
            }

            // 重聚类前先判定失败：全失败 run 不得清掉先前绑定的集群与角色名。
            let attemptedPhotos = totalPhotos - missingPhotoIds.count
            let allDetectionsFailed = detectionFailures == attemptedPhotos && attemptedPhotos > 0
            let allEncodingsFailed = encodingFailures == totalFaces && totalFaces > 0
            let analysisFailed = allDetectionsFailed || allEncodingsFailed

            onProgress?(0, 0, "face.cluster")
            // 增量资格在 run 开始时的状态上判定（signatureMatches / hasClusters 取
            // 分析前的快照）：设置开启（face_incremental_clustering，默认 "1"）+ 聚类
            // 签名未变 + 库里已有簇 + 本次分析没有整体失败。recluster 命令恒走全量。
            let incrementalEligible = Self.incrementalClusteringEnabled(settings)
                && signatureMatches && hasClusters && !analysisFailed
            if migratingModel && (detectionFailures > 0 || encodingFailures > 0) {
                return FaceAnalysisResult(status: "failed", detectionFailures: detectionFailures, encodingFailures: encodingFailures)
            }
            var systemIdentityFaces: [String: [SystemFace]] = [:]
            if useSystemIdentityHints, let systemFaceDirectory, nativeAssets.count >= 4,
               !systemFaces.isEmpty, !analysisFailed {
                do {
                    systemIdentityFaces = try await readSystemDetections(
                        sessionId: sessionId, assets: nativeAssets, directory: systemFaceDirectory,
                        maxDimension: previewMaxDimension, mode: .cachedGroupingHints,
                        signal: signal, onProgress: nil)
                } catch is JobCancelledError {
                    throw JobCancelledError()
                } catch {
                    GatherLogger.log("System identity hints unavailable: \(error); continuing with local embeddings.",
                                     level: .warn)
                }
            }
            if signal.aborted { throw JobCancelledError() }
            // C 之前只采集一次人工反馈（B 的 feedback 快照因此包含刚采集的确认记录；
            // C 内不再重读/重写 feedback——审计 §4.4）。
            try captureManualIdentityFeedback(sessionId: sessionId)
            try clusterStoredObservations(
                sessionId: sessionId, photos: snapshot.photos,
                indexSeq: snapshot.indexSeq, eps: epsValue,
                minPts: Int(minPtsValue), options: clusterOptions,
                signature: clusterSignature, signal: signal,
                clearOnEmpty: !analysisFailed,
                incremental: incrementalEligible && !migratingModel,
                prepared: prepared,
                removedPhotoIds: missingPhotoIds,
                systemIdentityFaces: systemIdentityFaces,
                onProgress: { current, total in onProgress?(current, total, "face.cluster") })

            if analysisFailed {
                return FaceAnalysisResult(status: "failed", detectionFailures: detectionFailures, encodingFailures: encodingFailures)
            }
            onProgress?(0, 0, "face.done")
            runStatus = "ok"
            return FaceAnalysisResult(status: "done", detectionFailures: detectionFailures, encodingFailures: encodingFailures)
        } catch {
            // A 已提交观测（或本 run 被取消）而 C 未完成：签名必须失效，否则下一次
            // analyze 的快路径会拿旧簇当"最新结果"永远跳过重聚类。
            if observationsChanged || error is JobCancelledError || error is CancellationError {
                try? faceRepo.clearClusterSignature(sessionId: sessionId)
            }
            if error is JobCancelledError || error is CancellationError {
                return FaceAnalysisResult(status: "cancelled", detectionFailures: detectionFailures, encodingFailures: encodingFailures)
            }
            throw error
        }
    }

    /// TS: recluster（fkw.recluster；仅重聚类，不重推理）。
    public func recluster(sessionId: String, eps: Double, minPts: Double) async throws {
        try validateFaceClusteringParameters(eps: eps, minPts: minPts)
        guard try sessionRepo.get(id: sessionId) != nil else {
            throw FaceKwServiceError.sessionNotFound
        }
        if try !faceRepo.hasObservations(sessionId) {
            throw FaceKwServiceError.noObservations
        }
        let signal = JobAbortSignal()
        try claimController(signal, for: sessionId)
        defer { removeControllerIfCurrent(signal, for: sessionId) }
        // 照片 + index_seq 一个读事务（旧实现只读照片；C 的守卫需要 run 起点的序号）。
        let snapshot = try faceAnalysisSnapshot(sessionId: sessionId)
        let clusterOptions = Self.clusterOptions(from: settings)
        if signal.aborted { throw JobCancelledError() }
        // C 之前只采集一次人工反馈（同 analyze）。
        try captureManualIdentityFeedback(sessionId: sessionId)
        try clusterStoredObservations(
            sessionId: sessionId, photos: snapshot.photos, indexSeq: snapshot.indexSeq,
            eps: eps, minPts: Int(minPts), options: clusterOptions,
            signature: nil,
            signal: signal, clearOnEmpty: true, onProgress: nil)
    }

    /// TS: cancel（fkw.cancel_analysis 的服务层步骤）。
    public func cancel(sessionId: String) {
        controller(for: sessionId)?.abort()
    }

    /// TS: startAnalysisRun。
    func startAnalysisRun(
        sessionId: String,
        kind: String,
        photoCount: Int,
        indexSeq: Int,
        params: FaceRunParams
    ) throws -> Int64 {
        let data = try JSONEncoder().encode(params)
        // 载荷编码留在应用层（params_json 键序是契约）；落库交 AnalysisRunRepo。
        return try analysisRuns.start(
            sessionId: sessionId,
            kind: kind,
            photoCount: photoCount,
            indexSeq: indexSeq,
            paramsJson: String(data: data, encoding: .utf8) ?? "{}"
        )
    }

    // 取消的 run 在此以 'failed' 终态：run 记录按设计只区分 ok/failed，取消态由
    // analysis_jobs（JobService 的 status 机）表达（TS 注释 603-606；过期检测
    // 1.4.2 一律忽略非 ok run；sessions.analysis_status 已不再写入）。
    func finalizeAnalysisRun(runId: Int64, status: String) throws {
        try analysisRuns.finish(runId: runId, status: status)
    }

    /// Input pixels affect detections, aligned crops, and embeddings. Keeping
    /// provenance in the embedding space also protects the person index and
    /// routes mixed caches through the atomic model migration path.
    static func faceEmbeddingSpace(_ modelSignature: String, directPixels: Bool) -> String {
        directPixels ? "\(modelSignature)|source-pixels-v2" : modelSignature
    }

    /// TS: analysisSignature 构造（face-kw.service.ts:139-158）。键序与 TS
    /// 包含实际检测参数，升级预处理时旧观测按照片失效。

    static func makeAnalysisSignature(
        detectorPath: String,
        encoderPath: String,
        primaryDetectionSize: Int,
        secondaryDetectionSize: Int,
        confidenceThreshold: Double,
        encoderInputSize: Int,
        embeddingDim: Int,
        previewMaxDimension: Int,
        embeddingSpec: String,
        nmsThreshold: Double = 0.4,
        maxDetections: Int = 100
    ) -> String {
        let fields = [
            jsonField("detector", Self.modelFingerprint(detectorPath)),
            jsonField("encoder", Self.modelFingerprint(encoderPath)),
            // 对齐方式/特征模型的指纹：换 embedding 规格必须让旧 observation 过期
            //（否则 768 维旧向量会与新对齐向量混在同一簇里）。
            jsonField("embeddingSpec", embeddingSpec),
            "\(jsonKey("primaryDetectionSize")):\(primaryDetectionSize)",
            "\(jsonKey("secondaryDetectionSize")):\(secondaryDetectionSize)",
            "\(jsonKey("confidenceThreshold")):\(confidenceThreshold)",
            "\(jsonKey("nmsThreshold")):\(nmsThreshold)",
            "\(jsonKey("maxDetections")):\(maxDetections)",
            "\(jsonKey("encoderInputSize")):\(encoderInputSize)",
            "\(jsonKey("embeddingDim")):\(embeddingDim)",
            "\(jsonKey("previewMaxDimension")):\(previewMaxDimension)",
            "\(jsonKey("preprocessingVersion")):3",
        ]
        return "{\(fields.joined(separator: ","))}"
    }

    /// TS: modelFingerprint —— resolveModelPath 后 stat；失败回落为路径本身。
    static func modelFingerprint(_ modelPath: String) -> String {
        guard let stat = tsStat(modelPath) else { return modelPath }
        return "\(modelPath):\(stat.size):\(Int64(stat.mtimeMs.rounded()))"
    }

    private static func jsonKey(_ key: String) -> String { "\"\(key)\"" }

    private static func jsonField(_ key: String, _ value: String) -> String {
        "\"\(key)\":\"\(jsonEscape(value))\""
    }

    /// Extends the well-formed JSON generated by makeAnalysisSignature.
    private static func addSignatureField(_ signature: String, key: String, value: String) -> String {
        "\(signature.dropLast()),\(jsonField(key, value))}"
    }

    /// TS: JSON.stringify 的最小等价转义（签名只含路径/整数，控制字符按
    /// \uXXXX 转义；JSON.parse 侧无感知差异）。
    private static func jsonEscape(_ value: String) -> String {
        var out = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{8}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    /// TS: isCacheValid（观察/状态与文件状态、签名一致）。
    static func isCacheValid(
        _ state: FaceAnalysisState?,
        sourceSize: Int64,
        sourceMtimeMs: Double,
        analysisSignature: String
    ) -> Bool {
        guard let state else { return false }
        return state.sourceFileSize == sourceSize &&
            abs(state.sourceFileMtimeMs - sourceMtimeMs) < 1 &&
            state.analysisSignature == analysisSignature
    }

    /// 文件 stat 三态：ok / missing（ENOENT）/ failed（其他错误，算检测失败）。
    enum SourceStat {
        case ok(size: Int64, mtimeMs: Double)
        case missing
        case failed
    }

    /// Keep the 32-way I/O ceiling while avoiding one child task per path.
    static func statPhotos(_ photos: [PhotoProjectionRow]) async -> [String: SourceStat] {
        guard !photos.isEmpty else { return [:] }
        let workerCount = min(32, photos.count)
        let sliceSize = (photos.count + workerCount - 1) / workerCount
        return await withTaskGroup(of: [(String, SourceStat)].self) { group in
            for start in stride(from: 0, to: photos.count, by: sliceSize) {
                let end = min(start + sliceSize, photos.count)
                group.addTask {
                    photos[start..<end].map { ($0.id, sourceStat($0.filepath)) }
                }
            }
            var result: [String: SourceStat] = [:]
            result.reserveCapacity(photos.count)
            for await slice in group {
                for (photoId, stat) in slice { result[photoId] = stat }
            }
            return result
        }
    }

    static func sourceStat(_ path: String) -> SourceStat {
        var s = stat()
        guard stat(path, &s) == 0 else {
            return errno == ENOENT ? .missing : .failed
        }
        #if canImport(Glibc)
        let mtimeMs = Double(s.st_mtim.tv_sec) * 1000 + Double(s.st_mtim.tv_nsec) / 1_000_000
        #else
        let mtimeMs = Double(s.st_mtimespec.tv_sec) * 1000 + Double(s.st_mtimespec.tv_nsec) / 1_000_000
        #endif
        return .ok(size: Int64(s.st_size), mtimeMs: mtimeMs)
    }

    /// 解码并发度（计划 01 §2.1）：自动值 max(1, min(6, 核数 - 2)) 保底，只有**显式更大**
    /// 的 face_inference_parallel_workers 才覆盖（钳 1…16）；0 / 负数与"自动"同义。该键
    /// 本是推理 worker 预算，旧实现当解码并发后"设 2"反而从自动 6 降到 2——拆纯函数钉方向。
    static func resolveDecodeConcurrency(parallelWorkers: Int, processorCount: Int) -> Int {
        let auto = max(1, min(6, processorCount - 2))
        return max(auto, min(16, parallelWorkers))
    }

    /// Estimate retained source pixels at up to 8 bytes per pixel. The decoded
    /// slice can coexist with batchWindow - 1 buffered frames. Leave headroom
    /// for Vision's reusable surfaces while allowing one large frame at a time.
    static func directPixelWindows(
        maxDimension: Int, batchWindow: Int, decodeConcurrency: Int
    ) -> (batchWindow: Int, decodeConcurrency: Int) {
        let pixelBudget = 96 * 1024 * 1024
        let frameBytes = maxDimension * maxDimension * 8
        let frames = max(1, pixelBudget / frameBytes)
        let batch = min(batchWindow, (frames + 1) / 2)
        return (batch, min(decodeConcurrency, frames - batch + 1))
    }

    /// 有界并发解码一批照片索引。注入的非 `@Sendable` 解码器留在主任务串行，默认路径
    /// 在子任务中调用静态解码方法，仅捕获 Sendable 值。返回结果按索引保存，缺键表示解码失败。
    static func decodeConcurrently<Buffer: Sendable>(
        indices: [Int],
        paths: [String],
        maxDimension: Int,
        concurrency: Int,
        signal: JobAbortSignal,
        using decode: @escaping @Sendable (String, Int) async -> Buffer?
    ) async -> [Int: Buffer] {
        let cap = max(1, concurrency)
        return await withTaskGroup(of: (Int, Buffer?).self, returning: [Int: Buffer].self) { group in
            var pending = indices.makeIterator()
            var decoded: [Int: Buffer] = [:]
            var inFlight = 0
            while true {
                while inFlight < cap, let index = pending.next() {
                    group.addTask {
                        // 取消点与串行版同粒度：每张图解码前查一次 abort。
                        guard !signal.aborted else { return (index, nil) }
                        return (index, await decode(paths[index], maxDimension))
                    }
                    inFlight += 1
                }
                guard inFlight > 0, let (index, buffer) = await group.next() else { break }
                inFlight -= 1
                if let buffer { decoded[index] = buffer }
            }
            return decoded
        }
    }

    #if canImport(Vision)
    /// 默认推理 provider：单引擎逐图处理，单图失败不拖垮整批；取消点在图边界。
    private static func makeDefaultProvider(
        config: FaceInferenceConfig,
        embedder: FaceEmbeddingProvider
    ) -> LocalFaceInferenceProvider {
        let engine = FaceInferenceEngine(config: config, embedder: embedder)
        return { images, _, signal, systemFaces in
            var results: [FaceInferenceItem] = []
            results.reserveCapacity(images.count)
            for (index, image) in images.enumerated() {
                if signal?.aborted ?? false { throw JobCancelledError() }
                let items = try await engine.analyzeBatch(inputs: [image], systemFaces: [systemFaces[index]])
                results.append(Self.convert(items[0]))
            }
            return results
        }
    }

    private static func convert(_ item: FaceInferenceBatchItem) -> FaceInferenceItem {
        FaceInferenceItem(
            error: item.error,
            observations: item.observations.map {
                FaceInferenceObservation(
                    bbox: $0.bbox,
                    confidence: $0.confidence,
                    embedding: $0.embedding,
                    quality: $0.quality,
                    faceSizePx: $0.faceSizePx,
                    rollDegrees: $0.rollDegrees,
                    modelId: $0.modelId,
                    modelVersion: $0.modelVersion,
                    detectionSource: $0.detectionSource
                )
            },
            encodingFailures: item.encodingFailures
        )
    }
    #endif

    static var visionAvailable: Bool {
        #if canImport(Vision)
        true
        #else
        false
        #endif
    }

    private static func defaultDecode(path: String, maxDimension: Int, directPixels: Bool) -> FaceInferenceInput? {
        #if canImport(ImageIO)
        autoreleasepool {
            #if canImport(Vision)
            if directPixels {
                return try? FaceInferenceInput.decodeOrientedPixels(path: path, maxDimension: maxDimension)
            }
            #endif
            return (try? RAWDecoder.getPreview(path: path, maxDimension: maxDimension).buffer)
                .map(FaceInferenceInput.encoded)
        }
        #else
        nil
        #endif
    }
}

// MARK: - 私有载荷类型

private enum FacePreparedPhoto: Sendable {
    case preview(FaceInferenceInput)
    case inferred(FaceInferenceItem)
}

private typealias LocalFaceInferenceProvider = (
    [FaceInferenceInput], FaceInferenceConfig, JobAbortSignal?, [[SystemFace]]
) async throws -> [FaceInferenceItem]

/// TS: analysis_runs.params（face run）。
struct FaceRunParams: Codable {
    let detectorPath: String
    let encoderPath: String
    let eps: Double
    let minPts: Int
    let backend: FaceAnalysisBackend
}

/// P0-1：一条照片级人脸观察写入（批内按索引序提交，一批一事务）。
private struct FaceObservationWrite {
    let photoId: String
    let sourceFileSize: Int64
    let sourceFileMtimeMs: Double
    let observations: [FaceObservationInput]
    let analysisSignature: String
    /// false = 该照片有脸编码失败：不写 analysis_state（下次运行重试）。
    let writesAnalysisState: Bool
}
