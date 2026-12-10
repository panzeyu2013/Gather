import Foundation
import GatherAnalysis
import GatherProtocol
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum FaceBenchmarkCoding {
    static let reportEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

// 只读原始素材。所有预览、向量与评测输出仅写到调用者指定目录。
struct Sample: Codable {
    let id: Int
    let photo: String
    let bbox: [Double]
    let quality: Double
    let aligned: Bool
    let embedding: [Double]
    let detectionSource: FaceDetectionSource
}
struct PhotoRun: Codable {
    let photo: String
    let decodeSeconds: Double
    let baselineSeconds: Double
    let sfaceSeconds: Double
    let baselineFailures: Int
    let sfaceFailures: Int
}
struct Sweep: Codable {
    let model: String
    let algorithm: String
    let similarityThreshold: Double
    let clusterSizes: [Int]
    let clusters: [[Int]]
    let noise: [Int]
    let seconds: Double
}
struct SystemRun: Codable {
    let coldSeconds: Double
    let warmSeconds: Double
    let observations: [SystemSample]
    let partitionsMatch: Bool
}
struct SystemSample: Codable, Equatable {
    let photo: String
    let bounds: [Double]
    let group: String?
}
private struct BenchmarkPhoto: Codable {
    let name: String
    let url: URL
}
struct FusionRun: Codable {
    let detectorSeconds: Double
    let encodingSeconds: Double
    let systemAnalyzedPhotos: Int
    let fallbackPhotos: [String]
    let failedPhotos: [String]
    let singlePhotoFetchSeconds: Double?
    let singlePhotoFetchMatches: Bool?
    let observations: [Sample]
    let encodingFailures: Int
    let clusters: [[Int]]
    let systemOnlyReview: [Int]
}
struct Report: Codable {
    let date: String
    let inputPhotos: Int
    let modelSpec: String
    let photos: [PhotoRun]
    let failures: [String]
    let baseline: [Sample]
    let sface: [Sample]
    let sweeps: [Sweep]
    let system: SystemRun?
    let systemError: String?
    let fusion: FusionRun?
    let fusionError: String?
    let limitation: String
}
func writeJPEG(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw NSError(domain: "Benchmark", code: 1)
    }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw NSError(domain: "Benchmark", code: 2) }
}
func run() async throws {
    let args = CommandLine.arguments
    if args.dropFirst().first == "compare-identities" {
        try compareIdentities(arguments: Array(args.dropFirst(2)))
        return
    }
    if args.dropFirst().first == "calibrate-identities" {
        try calibrateIdentities(arguments: Array(args.dropFirst(2)))
        return
    }
    if args.count == 4, args[1] == "--system-benchmark-worker" {
        let photos = try JSONValueCoding.decoder.decode([BenchmarkPhoto].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
        let result = try await runSystemBenchmark(photos: photos.map { ($0.name, $0.url) })
        try JSONValueCoding.encoder.encode(result).write(to: URL(fileURLWithPath: args[3]), options: .atomic)
        return
    }
    guard args.count == 3 else {
        print("Usage: gather-face-benchmarks <read-only-photo-folder> <output-folder>")
        print("       gather-face-benchmarks compare-identities <labels.json> <new-report.json> [candidate.mlpackage ...]")
        print("       gather-face-benchmarks calibrate-identities <labels.json> <new-report.json> [candidate.mlpackage ...]")
        return
    }
    let root = URL(fileURLWithPath: args[1]).standardizedFileURL.resolvingSymlinksInPath()
    let output = URL(fileURLWithPath: args[2]).standardizedFileURL.resolvingSymlinksInPath()
    guard output.path != root.path, !output.path.hasPrefix(root.path + "/") else {
        throw NSError(domain: "Benchmark", code: 3, userInfo: [NSLocalizedDescriptionKey: "Output must be outside the source folder"])
    }
    let fm = FileManager.default
    try fm.createDirectory(at: output.appendingPathComponent("faces"), withIntermediateDirectories: true)
    let relativePaths = fm.enumerator(atPath: root.path)?.allObjects as? [String] ?? []
    let photos = relativePaths.sorted().compactMap { relative -> (name: String, url: URL)? in
        let url = root.appendingPathComponent(relative)
        guard !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }),
              RAWDecoder.supports("." + url.pathExtension),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return (relative, url)
    }
    guard !photos.isEmpty else { throw NSError(domain: "Benchmark", code: 4, userInfo: [NSLocalizedDescriptionKey: "No supported photos found"]) }
    let sfaceModel = try FaceEmbeddingModelFactory.make(modelPath: "", modelVersion: "")
    let oldModel = VisionFeaturePrintEmbedder()
    var baseline: [Sample] = [], sface: [Sample] = [], runs: [PhotoRun] = [], failures: [String] = []
    for (index, input) in photos.enumerated() {
        let (relative, photo) = input
        autoreleasepool {
            do {
                let started = Date()
                let preview = try RAWDecoder.getPreview(path: photo.path, maxDimension: 2048)
                let decoded = Date()
                guard let source = CGImageSourceCreateWithData(preview.buffer as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw NSError(domain: "Benchmark", code: 5) }
                let oldStart = Date()
                let old = try FaceEncoder.encodeFacesDetailed(in: image, embedder: oldModel)
                let oldTime = Date().timeIntervalSince(oldStart)
                let newStart = Date()
                let new = try FaceEncoder.encodeFacesDetailed(in: image, embedder: sfaceModel)
                let newTime = Date().timeIntervalSince(newStart)
                for face in old.faces {
                    baseline.append(Sample(id: baseline.count, photo: relative, bbox: face.bbox,
                        quality: face.quality, aligned: face.aligned, embedding: face.embedding,
                        detectionSource: face.detectionSource))
                }
                for face in new.faces {
                    let id = sface.count
                    sface.append(Sample(id: id, photo: relative, bbox: face.bbox,
                        quality: face.quality, aligned: face.aligned, embedding: face.embedding,
                        detectionSource: face.detectionSource))
                    let b = face.bbox
                    let rectangle = CGRect(x: b[0] * Double(image.width), y: b[1] * Double(image.height),
                        width: b[2] * Double(image.width), height: b[3] * Double(image.height)).integral
                    if let crop = image.cropping(to: rectangle) {
                        try writeJPEG(crop, to: output.appendingPathComponent("faces/\(id).jpg"))
                    }
                }
                runs.append(PhotoRun(photo: relative, decodeSeconds: decoded.timeIntervalSince(started),
                    baselineSeconds: oldTime, sfaceSeconds: newTime, baselineFailures: old.encodeFailures, sfaceFailures: new.encodeFailures))
                print("\(index + 1)/\(photos.count) \(photo.lastPathComponent) faces=\(new.faces.count) baseline=\(String(format: "%.3f", oldTime))s sface=\(String(format: "%.3f", newTime))s")

            } catch {
                failures.append("\(photo.lastPathComponent): \(error.localizedDescription)")
                print("\(index + 1)/\(photos.count) failed: \(error)")
            }
        }
    }
    var sweeps: [Sweep] = []
    for (name, samples) in [("vision-featureprint", baseline), ("sface", sface)] {
        let entries = samples.map { EmbeddingEntry(observationId: $0.id, photoId: $0.photo,
            embedding: $0.embedding.map(Float.init), quality: $0.quality) }
        for threshold in [0.4, 0.5, 0.6, 0.65, 0.7, 0.75] {
            for algorithm in ["dbscan", "complete-link"] {
                let start = Date()
                let result = if algorithm == "dbscan" {
                    try FaceClusterer.clusterEmbeddings(entries: entries, eps: threshold, minPts: 2, coreQualityFloor: 0.35)
                } else {
                    try FaceClusterer.groupIdentities(
                        entries: entries, similarityThreshold: threshold, minSamples: 2, coreQualityFloor: 0.35,
                        ambiguityMargin: 0.01, consolidate: false)
                }
                sweeps.append(Sweep(
                    model: name, algorithm: algorithm, similarityThreshold: threshold, clusterSizes: result.clusters.map(\.count),
                    clusters: result.clusters.map { $0.map(\.observationId) }, noise: result.noise.map(\.observationId),
                    seconds: Date().timeIntervalSince(start)))
            }
        }
    }

    var system: SystemRun?
    var systemError: String?
    var fusion: FusionRun?
    var fusionError: String?
    if SystemFaceAnalyzer.isAvailable {
        do {
            system = try runIsolatedSystemBenchmark(photos: photos)
        } catch {
            systemError = error.localizedDescription
        }
        do {
            fusion = try await runFusionBenchmark(photos: photos, embedder: sfaceModel)
        } catch {
            fusionError = error.localizedDescription
        }
    }
    let report = Report(date: ISO8601DateFormatter().string(from: Date()), inputPhotos: photos.count,
        modelSpec: sfaceModel.spec.signature, photos: runs, failures: failures, baseline: baseline, sface: sface,
        sweeps: sweeps, system: system, systemError: systemError, fusion: fusion, fusionError: fusionError,
        limitation: "The input folder has no identity annotations. This report measures detections, partitions and time. The Vision rows exclude model loading. The macOS rows include indexing and grouping. Fusion rows use system detection boxes with local grouping.")
    try FaceBenchmarkCoding.reportEncoder.encode(report).write(to: output.appendingPathComponent("report.json"), options: .atomic)
    print("Report: \(output.appendingPathComponent("report.json").path)")
}

func benchmarkAssets(_ photos: [(name: String, url: URL)]) throws -> [SystemFaceAsset] {
    try photos.map { photo in
        let attributes = try photo.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return SystemFaceAsset(
            photoId: photo.name, path: photo.url.path,
            size: Int64(attributes.fileSize ?? 0), modifiedAt: attributes.contentModificationDate?.timeIntervalSince1970 ?? 0)
    }
}

private func runIsolatedSystemBenchmark(photos: [(name: String, url: URL)]) throws -> SystemRun {
    // Two independent native indexes have triggered an unrecoverable Core Data
    // failure in one process. Keep the cold native and fusion runs independent.
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("GatherSystemBenchmarkRun-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let manifest = scratch.appendingPathComponent("photos.json")
    let report = scratch.appendingPathComponent("result.json")
    let inputs = photos.map { BenchmarkPhoto(name: $0.name, url: $0.url) }
    try JSONValueCoding.encoder.encode(inputs).write(to: manifest)
    let process = Process()
    process.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = ["--system-benchmark-worker", manifest.path, report.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw NSError(domain: "Benchmark", code: 6, userInfo: [
            NSLocalizedDescriptionKey: "System benchmark worker failed (\(process.terminationStatus))"
        ])
    }
    return try JSONValueCoding.decoder.decode(SystemRun.self, from: Data(contentsOf: report))
}

func runSystemBenchmark(photos: [(name: String, url: URL)]) async throws -> SystemRun {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("GatherSystemBenchmark-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let assets = try benchmarkAssets(photos)
    let start = Date()
    let cold = try await SystemFaceAnalyzer.analyze(
        assets: assets, workingDirectory: directory, maxDimension: 2048, isCancelled: { false })
    let coldSeconds = Date().timeIntervalSince(start)
    let warmStart = Date()
    let warm = try await SystemFaceAnalyzer.analyze(
        assets: assets, workingDirectory: directory, maxDimension: 2048, isCancelled: { false })
    let warmSeconds = Date().timeIntervalSince(warmStart)
    let samples = assets.flatMap { asset in
        (cold[asset.photoId] ?? []).map { SystemSample(photo: asset.photoId, bounds: $0.bounds, group: $0.entityId) }
    }
    return SystemRun(
        coldSeconds: coldSeconds, warmSeconds: warmSeconds, observations: samples, partitionsMatch: cold == warm)
}

func runFusionBenchmark(
    photos: [(name: String, url: URL)], embedder: FaceEmbeddingProvider
) async throws -> FusionRun {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("GatherFaceFusionBenchmark-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let assets = try benchmarkAssets(photos)
    let detectionStart = Date()
    let hints = try await SystemFaceAnalyzer.analyze(
        assets: assets, workingDirectory: directory, maxDimension: 2048, mode: .detection, isCancelled: { false })
    let detectorSeconds = Date().timeIntervalSince(detectionStart)
    var singlePhotoFetchSeconds: Double?
    var singlePhotoFetchMatches: Bool?
    if let photo = assets.last(where: { !(hints[$0.photoId] ?? []).isEmpty }) {
        let start = Date()
        let subset = try await SystemFaceAnalyzer.analyze(
            assets: assets, workingDirectory: directory, maxDimension: 2048,
            mode: .detection, requestedPhotoIds: [photo.photoId], isCancelled: { false })
        singlePhotoFetchSeconds = Date().timeIntervalSince(start)
        singlePhotoFetchMatches = subset.count == 1 && subset[photo.photoId] == hints[photo.photoId]
    }
    let encodingStart = Date()
    var samples: [Sample] = []
    var failedPhotos: [String] = []
    var failures = 0
    for asset in assets {
        do {
            try autoreleasepool {
                let preview = try RAWDecoder.getPreview(path: asset.path, maxDimension: 2048)
                let result = try FaceEncoder.encodeFacesDetailed(
                    in: preview.buffer, embedder: embedder, systemFaces: hints[asset.photoId] ?? [])
                failures += result.encodeFailures
                for face in result.faces {
                    samples.append(Sample(
                        id: samples.count, photo: asset.photoId, bbox: face.bbox,
                        quality: face.quality, aligned: face.aligned, embedding: face.embedding,
                        detectionSource: face.detectionSource))
                }
            }
        } catch {
            failedPhotos.append(asset.photoId)
        }
    }
    let encodingSeconds = Date().timeIntervalSince(encodingStart)
    let grouping = try FaceClusterer.groupIdentities(
        entries: samples.map { sample in
            EmbeddingEntry(
                observationId: sample.id, photoId: sample.photo, embedding: sample.embedding.map(Float.init),
                quality: sample.quality, needsDetectorCorroboration: sample.detectionSource == .systemOnly)
        }, similarityThreshold: 0.65, minSamples: 2, coreQualityFloor: 0.35,
        ambiguityMargin: 0.01)
    return FusionRun(
        detectorSeconds: detectorSeconds, encodingSeconds: encodingSeconds,
        systemAnalyzedPhotos: hints.count, fallbackPhotos: assets.map(\.photoId).filter { hints[$0] == nil },
        failedPhotos: failedPhotos, singlePhotoFetchSeconds: singlePhotoFetchSeconds,
        singlePhotoFetchMatches: singlePhotoFetchMatches,
        observations: samples, encodingFailures: failures,
        clusters: grouping.clusters.map { $0.map(\.observationId) },
        systemOnlyReview: grouping.noise.filter(\.needsDetectorCorroboration).map(\.observationId))
}

do { try await run() } catch { print("Benchmark failed: \(error)"); exit(1) }
