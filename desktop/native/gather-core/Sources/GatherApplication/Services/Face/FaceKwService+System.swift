import Foundation
import GatherAnalysis
import GatherPersistence
import GatherProtocol

/// The analyzer owns the embeddings and the grouping algorithm. Per-face provenance
/// preserves its opaque entity assignment for an offline recluster. The photo-level
/// analysis-state signature is independent of group membership.
struct SystemFaceProvenance: Codable {
    let systemVersion: String
    let maxDimension: Int
    var entityId: String? = nil

    static func entity(in signature: String) -> String? {
        (try? JSONValueCoding.decoder.decode(Self.self, from: Data(signature.utf8)))?.entityId
    }

    private static let signatureEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    func signature() throws -> String {
        String(decoding: try Self.signatureEncoder.encode(self), as: UTF8.self)
    }
}

struct SystemFaceExecutionError: LocalizedError, CustomStringConvertible {
    let message: String
    var errorDescription: String? { description }
    var description: String { "System face analysis failed: \(message)" }
}

extension FaceKwService {
    func faceAnalysisSnapshot(sessionId: String) throws -> (photos: [PhotoProjectionRow], indexSeq: Int) {
        try transactions.transaction {
            let photos = try photoRepo.getBySessionProjection(sessionId: sessionId)
                .filter { PhotoVisibility.isVisible(archivedAt: $0.archivedAt) }
            return (PhotoAssets.collapse(photos), try sessionRepo.getIndexSeq(id: sessionId))
        }
    }

    func analyzeWithSystem(
        sessionId: String,
        directory: URL,
        eps: Double,
        minPts: Int,
        signal: JobAbortSignal,
        onProgress: ProgressHandler?
    ) async throws -> FaceAnalysisResult {
        guard try sessionRepo.get(id: sessionId) != nil else { throw FaceKwServiceError.sessionNotFound }
        let snapshot = try faceAnalysisSnapshot(sessionId: sessionId)
        guard !snapshot.photos.isEmpty else { throw FaceKwServiceError.noPhotos }
        if signal.aborted { throw JobCancelledError() }
        onProgress?(0, 0, "face.init")

        let runId = try startAnalysisRun(
            sessionId: sessionId, kind: "face", photoCount: snapshot.photos.count,
            indexSeq: snapshot.indexSeq,
            params: FaceRunParams(detectorPath: "", encoderPath: "", eps: eps, minPts: minPts, backend: .macOS))
        var runStatus = "failed"
        defer {
            do {
                try finalizeAnalysisRun(runId: runId, status: runStatus)
            } catch {
                GatherLogger.log("Failed to finish system face analysis run: \(error)", level: .warn)
            }
        }
        let complete = FaceAnalysisResult(status: "done", detectionFailures: 0, encodingFailures: 0)

        let maxDimension = min(8192, max(640, settings.int(.facePreviewMaxDimension)))
        let provenance = SystemFaceProvenance(
            systemVersion: SystemFaceAnalyzer.engineVersion, maxDimension: maxDimension)
        let signature = try provenance.signature()
        let clusterSignature = Self.systemClusterSignature(minPts: minPts)
        let states = try faceRepo.getAnalysisStates(sessionId)
        let stats = await Self.statPhotos(snapshot.photos)
        var assets: [SystemFaceAsset] = []
        var missingPhotoIds = Set<String>()
        var missingWithoutState: [String] = []
        for photo in snapshot.photos {
            switch stats[photo.id] {
            case let .ok(size, modifiedAt):
                assets.append(SystemFaceAsset(photoId: photo.id, path: photo.filepath, size: size, modifiedAt: modifiedAt))
            case .missing:
                if states[photo.id] != nil {
                    missingPhotoIds.insert(photo.id)
                } else {
                    missingWithoutState.append(photo.id)
                }
            default:
                if signal.aborted || Task.isCancelled { throw JobCancelledError() }
                throw SystemFaceExecutionError(message: "Could not read a source photo.")
            }
        }
        if signal.aborted || Task.isCancelled { throw JobCancelledError() }

        func cacheMatches(_ asset: SystemFaceAsset) -> Bool {
            Self.isCacheValid(
                states[asset.photoId], sourceSize: asset.size, sourceMtimeMs: asset.modifiedAt,
                analysisSignature: signature)
        }

        let allAssetsMatch = assets.allSatisfy(cacheMatches)
        let needsDetection = !allAssetsMatch || !missingPhotoIds.isEmpty
        let needsPrevious = !missingWithoutState.isEmpty || (needsDetection && assets.contains(where: cacheMatches))
        let previous = needsPrevious
            ? Dictionary(grouping: try faceRepo.getObservations(sessionId), by: \.photoId)
            : [:]
        for photoId in missingWithoutState where previous[photoId] != nil {
            missingPhotoIds.insert(photoId)
        }
        let cacheIsCurrent = missingPhotoIds.isEmpty && allAssetsMatch
        if cacheIsCurrent, try faceRepo.getClusterSignature(sessionId) == clusterSignature {
            onProgress?(snapshot.photos.count, snapshot.photos.count, "face.cached-clusters")
            runStatus = "ok"
            return complete
        }

        let faces = if cacheIsCurrent {
            // A grouping-policy change can use the already persisted boxes and entity IDs.
            [String: [SystemFace]]()
        } else {
            try await readSystemDetections(
                sessionId: sessionId, assets: assets, directory: directory, maxDimension: maxDimension,
                mode: .grouping, signal: signal, onProgress: onProgress)
        }

        var prepared: [String: PreparedObservations] = [:]
        for asset in assets where !cacheIsCurrent {
            if signal.aborted || Task.isCancelled { throw JobCancelledError() }
            guard case let .ok(size, modifiedAt) = Self.sourceStat(asset.path),
                  size == asset.size, modifiedAt == asset.modifiedAt else {
                throw DBError.message("分析期间原始照片已变化，请重新运行人脸分析")
            }
            let detected = faces[asset.photoId, default: []]
            if cacheMatches(asset) {
                let oldFaces = (previous[asset.photoId] ?? []).map { observation in
                    SystemFace(bounds: [observation.bboxX, observation.bboxY, observation.bboxW, observation.bboxH],
                               entityId: SystemFaceProvenance.entity(in: observation.analysisSignature))
                }
                if detected == oldFaces { continue }
            }

            let observations = try detected.map { face in
                guard face.bounds.count == 4, face.bounds.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }),
                      face.bounds[2] > 0, face.bounds[3] > 0 else {
                    throw SystemFaceExecutionError(message: SystemFaceAnalysisError.incompleteResult.localizedDescription)
                }
                var observationProvenance = provenance
                observationProvenance.entityId = face.entityId
                return try FaceObservationInput(
                    photoId: asset.photoId, bboxX: face.bounds[0], bboxY: face.bounds[1],
                    bboxW: face.bounds[2], bboxH: face.bounds[3], embedding: [], confidence: 0,
                    analysisSignature: observationProvenance.signature(),
                    modelId: SystemFaceAnalyzer.modelId, modelVersion: provenance.systemVersion)
            }
            prepared[asset.photoId] = PreparedObservations(
                observations: observations, sourceFileSize: asset.size, sourceFileMtimeMs: asset.modifiedAt,
                analysisSignature: signature, complete: true)
        }

        try captureManualIdentityFeedback(sessionId: sessionId)
        try clusterStoredObservations(
            sessionId: sessionId, photos: snapshot.photos, indexSeq: snapshot.indexSeq,
            eps: eps, minPts: minPts, options: Self.clusterOptions(from: settings),
            signature: clusterSignature, signal: signal, clearOnEmpty: true, prepared: prepared,
            removedPhotoIds: missingPhotoIds, systemBackend: true,
            onProgress: { current, total in onProgress?(current, total, "face.cluster") })
        runStatus = "ok"
        onProgress?(0, 0, "face.done")
        return complete
    }

    static func systemClusterSignature(minPts: Int) -> String {
        "macos-face-v2:min\(minPts)"
    }

    func readSystemDetections(
        sessionId: String, assets: [SystemFaceAsset], directory: URL, maxDimension: Int,
        mode: SystemFaceAnalysisMode, requestedPhotoIds: Set<String>? = nil,
        signal: JobAbortSignal, onProgress: ProgressHandler?
    ) async throws -> [String: [SystemFace]] {
        do {
            let faces = try await systemAnalyzer(
                assets, SystemFaceAnalyzer.workingDirectory(for: sessionId, under: directory),
                maxDimension, mode, requestedPhotoIds, { signal.aborted },
                { current, total in onProgress?(current, total, "face.system-detect") },
                { onProgress?(0, 0, "face.cluster") })
            let assetIds = Set(assets.map(\.photoId))
            let expected = requestedPhotoIds.map { $0.intersection(assetIds) } ?? assetIds
            let returned = Set(faces.keys)
            guard mode == .grouping ? returned == expected : returned.isSubset(of: expected) else {
                throw SystemFaceAnalysisError.incompleteResult
            }
            return faces
        } catch {
            if signal.aborted || Task.isCancelled || error is CancellationError || error is JobCancelledError {
                throw JobCancelledError()
            }
            throw SystemFaceExecutionError(message: error.localizedDescription)
        }
    }
}
