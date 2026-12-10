import Foundation
import GatherProtocol
import CryptoKit

#if canImport(MediaIntelligence) && canImport(ImageIO)
import MediaIntelligence
#endif

public struct SystemFaceAsset: Sendable {
    public let photoId: String
    public let path: String
    public let size: Int64
    public let modifiedAt: Double

    public init(photoId: String, path: String, size: Int64, modifiedAt: Double) {
        self.photoId = photoId
        self.path = path
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

public struct SystemFace: Equatable, Sendable {
    /// Normalized top-left coordinates, matching Gather's previews and feedback.
    public let bounds: [Double]
    public let entityId: String?

    public init(bounds: [Double], entityId: String?) {
        self.bounds = bounds
        self.entityId = entityId
    }
}

public enum SystemFaceAnalysisError: Error, LocalizedError, Sendable {
    case unavailable
    case incompleteResult

    public var errorDescription: String? {
        switch self {
        case .unavailable: "System face analysis requires macOS 27 or later."
        case .incompleteResult: "The system face analyzer returned incomplete or invalid results."
        }
    }
}

public enum SystemFaceAnalysisMode: Equatable, Sendable {
    case detection
    case grouping
    /// Query only exact revisions with extracted faces already in Apple's index.
    case cachedGroupingHints
}

public enum SystemFaceAnalyzer {
    public static let modelId = "apple-media-intelligence"
    public static let inputVersion = 2

    public static var isAvailable: Bool {
        #if canImport(MediaIntelligence) && canImport(ImageIO)
        if #available(macOS 27.0, *) { return true }
        #endif
        return false
    }

    public static var engineVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)-\(inputVersion)"
    }

    public static func workingDirectory(for sessionId: String, under root: URL) -> URL {
        let key = hex(SHA256.hash(data: Data(sessionId.utf8)))
        return root.appendingPathComponent(key, isDirectory: true)
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    private static func hex(_ digest: SHA256Digest) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(SHA256Digest.byteCount * 2)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func analyze(
        assets: [SystemFaceAsset],
        workingDirectory: URL,
        maxDimension: Int,
        mode: SystemFaceAnalysisMode = .grouping,
        requestedPhotoIds: Set<String>? = nil,
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: ((Int, Int) -> Void)? = nil,
        onGrouping: (() -> Void)? = nil
    ) async throws -> [String: [SystemFace]] {
        #if canImport(MediaIntelligence) && canImport(ImageIO)
        if #available(macOS 27.0, *) {
            return try await analyzeOnDevice(
                assets: assets, workingDirectory: workingDirectory, maxDimension: maxDimension,
                mode: mode, requestedPhotoIds: requestedPhotoIds,
                isCancelled: isCancelled, onProgress: onProgress, onGrouping: onGrouping)
        }
        #endif
        throw SystemFaceAnalysisError.unavailable
    }
}

#if canImport(MediaIntelligence) && canImport(ImageIO)
@available(macOS 27.0, *)
extension SystemFaceAnalyzer {
    private typealias AssetID = MediaIntelligenceImageAsset.ID

    private static func analyzeOnDevice(
        assets: [SystemFaceAsset],
        workingDirectory: URL,
        maxDimension: Int,
        mode: SystemFaceAnalysisMode,
        requestedPhotoIds: Set<String>?,
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: ((Int, Int) -> Void)?,
        onGrouping: (() -> Void)?
    ) async throws -> [String: [SystemFace]] {
        try checkCancellation(isCancelled)
        guard !assets.isEmpty else { return [:] }
        let fileManager = FileManager.default
        if mode == .cachedGroupingHints {
            guard fileManager.fileExists(atPath: workingDirectory.path) else { return [:] }
        } else {
            try fileManager.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        }
        let analyzer = try FaceGroupAnalyzer(workingDirectory: workingDirectory)

        // Asset IDs identify a specific revision. An interrupted write is reusable on
        // the next run only if Apple's index actually contains that exact revision.
        let dimension = String(maxDimension)
        let version = engineVersion
        let revisions = assets.map {
            (assetID(for: $0, dimension: dimension, version: version), $0)
        }
        let assetByID = Dictionary(uniqueKeysWithValues: revisions)
        var indexed = Set<AssetID>()
        for try await id in analyzer.allAssetIDs {
            try checkCancellation(isCancelled)
            indexed.insert(id)
        }
        let obsolete = indexed.subtracting(assetByID.keys)
        if !obsolete.isEmpty {
            if mode == .cachedGroupingHints { return [:] }
            try await analyzer.deleteAssets(Array(obsolete))
        }

        // Detection-only callers need boxes for the photos they are actually
        // analyzing. Keep other cached assets around for future native grouping.
        let requested = revisions.filter { _, asset in
            mode == .grouping || requestedPhotoIds?.contains(asset.photoId) != false
        }
        var ready = Set(requested.lazy.map(\.0).filter { indexed.contains($0) })
        if mode == .cachedGroupingHints && ready.count < 4 { return [:] }
        let pending = mode == .cachedGroupingHints ? [] : requested.filter { !ready.contains($0.0) }
        var processed = ready.count
        onProgress?(processed, requested.count)
        if !pending.isEmpty {
            let previews = fileManager.temporaryDirectory
                .appendingPathComponent("GatherFacePreviews-\(UUID().uuidString)", isDirectory: true)
            try fileManager.createDirectory(at: previews, withIntermediateDirectories: false)
            defer {
                do {
                    try fileManager.removeItem(at: previews)
                } catch {
                    GatherLogger.log("Failed to clean up system face previews: \(error)", level: .warn)
                }
            }

            let batchSize = 8
            for offset in stride(from: 0, to: pending.count, by: batchSize) {
                let batch = pending[offset..<min(offset + batchSize, pending.count)]
                let previewsByID = try await withThrowingTaskGroup(
                    of: (AssetID, URL?).self, returning: [(AssetID, URL)].self
                ) { group in
                    for (id, asset) in batch {
                        group.addTask {
                            try checkCancellation(isCancelled)
                            let preview: Data
                            do {
                                preview = try RAWDecoder.getPreview(path: asset.path, maxDimension: maxDimension).buffer
                            } catch {
                                if mode == .grouping { throw error }
                                return (id, nil)
                            }
                            let url = previews.appendingPathComponent(id.rawValue).appendingPathExtension("jpg")
                            try preview.write(to: url)
                            return (id, url)
                        }
                    }
                    var urls: [(AssetID, URL)] = []
                    for try await (id, url) in group {
                        if let url { urls.append((id, url)) }
                    }
                    return urls
                }
                let inputs = previewsByID.map { MediaIntelligenceImageAsset(id: $0.0, kind: .url($0.1)) }
                var completed = Set<AssetID>()
                if !inputs.isEmpty {
                    let updates = try await analyzer.insertOrUpdateAssets(inputs)
                    for try await result in updates {
                        try checkCancellation(isCancelled)
                        completed.insert(result.assetID)
                        onProgress?(processed + completed.count, requested.count)
                    }
                }
                guard completed == Set(previewsByID.map(\.0)) else { throw SystemFaceAnalysisError.incompleteResult }
                ready.formUnion(completed)
                // At this point the analyzer has persisted the extracted face data.
                for (_, url) in previewsByID { try fileManager.removeItem(at: url) }
                processed += batch.count
                onProgress?(processed, requested.count)
            }
        }

        try checkCancellation(isCancelled)
        if mode != .detection {
            onGrouping?()
            if await analyzer.state != .ready {
                try await analyzer.update()
            }
        }
        try checkCancellation(isCancelled)

        // A missing key means the asset could not be prepared. An empty array is a
        // successful detection run with no faces.
        var result = Dictionary(uniqueKeysWithValues: requested.compactMap { id, asset in
            ready.contains(id) ? (asset.photoId, [SystemFace]()) : nil
        })
        func append(_ face: FaceGroupAnalyzer.Face) throws {
            try checkCancellation(isCancelled)
            guard let asset = assetByID[face.assetID], ready.contains(face.assetID) else {
                throw SystemFaceAnalysisError.incompleteResult
            }
            let box = face.bounds.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !box.isEmpty, !box.isNull else { throw SystemFaceAnalysisError.incompleteResult }
            // Verified on macOS 27.2.1 against known portrait positions and Vision:
            // FaceGroupAnalyzer emits a lower-left y coordinate on upright JPEGs.
            result[asset.photoId, default: []].append(SystemFace(
                bounds: [box.minX, 1 - box.maxY, box.width, box.height],
                entityId: mode == .detection ? nil : face.entityID?.rawValue))
        }
        if mode == .grouping {
            for try await face in analyzer.allFaces { try append(face) }
        } else if !ready.isEmpty {
            let batches = try analyzer.fetchFaces(in: Array(ready))
            for try await item in batches {
                for face in item.faces { try append(face) }
            }
        }
        for id in result.keys {
            result[id]?.sort { $0.bounds.lexicographicallyPrecedes($1.bounds) }
        }
        return result
    }

    private static func checkCancellation(_ isCancelled: () -> Bool) throws {
        try Task.checkCancellation()
        if isCancelled() { throw CancellationError() }
    }

    private static func assetID(for asset: SystemFaceAsset, dimension: String, version: String) -> AssetID {
        var digest = SHA256()
        for part in [asset.photoId, asset.path, String(asset.size), String(asset.modifiedAt),
                     dimension, version] {
            digest.update(data: Data(part.utf8))
            digest.update(data: Data([0]))
        }
        return AssetID(hex(digest.finalize()))
    }
}
#endif
