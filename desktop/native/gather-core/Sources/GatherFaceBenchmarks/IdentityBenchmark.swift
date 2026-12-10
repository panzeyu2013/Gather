import Accelerate
import CoreGraphics
import Foundation
import GatherAnalysis
import GatherProtocol
import ImageIO
import Synchronization

struct IdentityManifest: Decodable {
    enum Split: String, Decodable {
        case calibration, test
    }

    struct Label: Decodable {
        let file: String
        let identity: String
        let photo: String?
        let split: Split
        let bbox: [Double]?

        var bounds: [Double] { bbox ?? [0, 0, 1, 1] }
    }

    let labels: [Label]
    let minimumIoU: Double?
    let targetFalseMatchRate: Double?
}

struct IdentityPrediction {
    let vector: [Double]?
    let seconds: Double
}

/// The encoder calls this once for every crop. A placeholder vector lets it
/// return geometry even when one or more of the models fail on that crop.
private final class IdentityModelProbe: FaceEmbeddingProvider {
    let spec = FaceEmbeddingSpec(modelId: "benchmark", modelVersion: "1", dimension: 1, signature: "benchmark")
    let models: [any FaceEmbeddingProvider]
    private let pending = Mutex<[[IdentityPrediction]]>([])

    init(models: [any FaceEmbeddingProvider]) {
        self.models = models
    }

    func embed(alignedFace: CGImage) throws -> [Double] {
        let result = models.map { model -> IdentityPrediction in
            let start = DispatchTime.now().uptimeNanoseconds
            let value = try? model.embed(alignedFace: alignedFace)
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            guard let value, value.count == model.spec.dimension, value.allSatisfy(\.isFinite),
                  value.contains(where: { $0 != 0 }) else {
                return IdentityPrediction(vector: nil, seconds: seconds)
            }
            return IdentityPrediction(vector: value, seconds: seconds)
        }
        pending.withLock { $0.append(result) }
        return [1]
    }

    func takePredictions() -> [[IdentityPrediction]] {
        pending.withLock { result in
            let predictions = result
            result = []
            return predictions
        }
    }
}

struct LabeledPrediction {
    let photo: String
    let identity: String
    let split: IdentityManifest.Split
    let quality: Double
    let predictions: [IdentityPrediction]
}

struct BenchmarkFaceLabel {
    let photo: String
    let identity: String
}

struct DetectedIdentityFace {
    let photo: String
    let labelIndex: Int?
    let quality: Double
    let aligned: Bool
    let predictions: [IdentityPrediction]
}

struct IdentityEvidence {
    let split: IdentityManifest.Split
    let photos: Set<String>
    let labels: [BenchmarkFaceLabel]
    let detections: [DetectedIdentityFace]
    let unreadablePhotos: Int

    var matched: [LabeledPrediction] {
        detections.compactMap { detection in
            guard let index = detection.labelIndex else { return nil }
            let label = labels[index]
            return LabeledPrediction(
                photo: label.photo, identity: label.identity, split: split,
                quality: detection.quality, predictions: detection.predictions)
        }
    }
}

struct PairCounts: Encodable {
    var same = 0
    var different = 0
    var acceptedSame = 0
    var acceptedDifferent = 0
}

private struct GroupingResult: Encodable {
    let similarityThreshold: Double
    let consolidation: Bool
    let groups: Int
    let ungrouped: Int
    let testPairs: PairCounts
    let seconds: Double
}

private struct IdentityComparison: Encodable {
    let signature: String
    let failedTestEncodings: Int
    let failedCalibrationEncodings: Int
    let calibrationThreshold: Double?
    let calibrationPairs: PairCounts?
    let testPairs: PairCounts?
    let encodingP50Milliseconds: Double
    let encodingP95Milliseconds: Double
    let groupings: [GroupingResult]
}

private struct IdentityReport: Encodable {
    let labels: Int
    let unreadablePhotos: Int
    let matchedLabels: Int
    let matchedAlignedLabels: Int
    let commonCalibrationLabels: Int
    let commonTestLabels: Int
    let commonCalibrationIdentities: Int
    let commonTestIdentities: Int
    let minimumIoU: Double
    let targetFalseMatchRate: Double
    let models: [IdentityComparison]
}

struct IdentityBenchmarkError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct IdentityBenchmarkInput {
    let output: URL
    let minimumIoU: Double
    let targetFalseMatchRate: Double
    let models: [any FaceEmbeddingProvider]
    private let photos: [URL: [IdentityManifest.Label]]
    private let root: URL

    init(arguments: [String], command: String) throws {
        guard arguments.count >= 2 else {
            throw IdentityBenchmarkError(message:
                "Usage: gather-face-benchmarks \(command) <labels.json> <new-report.json> [candidate.mlpackage ...]")
        }
        let manifestURL = URL(fileURLWithPath: arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
        output = URL(fileURLWithPath: arguments[1]).standardizedFileURL.resolvingSymlinksInPath()
        guard !FileManager.default.fileExists(atPath: output.path) else {
            throw IdentityBenchmarkError(message: "Identity report requires a new output file")
        }
        let manifest = try JSONValueCoding.decoder.decode(IdentityManifest.self, from: Data(contentsOf: manifestURL))
        minimumIoU = manifest.minimumIoU ?? 0.5
        targetFalseMatchRate = manifest.targetFalseMatchRate ?? 0.001
        guard minimumIoU > 0, minimumIoU <= 1, targetFalseMatchRate >= 0, targetFalseMatchRate < 1,
              !manifest.labels.isEmpty else {
            throw IdentityBenchmarkError(message: "Invalid identity benchmark thresholds or empty label set")
        }
        let manifestRoot = manifestURL.deletingLastPathComponent()
        root = manifestRoot
        photos = Dictionary(grouping: manifest.labels) { label in
            URL(fileURLWithPath: label.file, relativeTo: manifestRoot).standardizedFileURL.resolvingSymlinksInPath()
        }
        let calibrationIDs = Set(manifest.labels.filter { $0.split == .calibration }.map(\.identity))
        let testIDs = Set(manifest.labels.filter { $0.split == .test }.map(\.identity))
        let validLabels = manifest.labels.allSatisfy { label in
            let bbox = label.bounds
            return !label.identity.isEmpty && !label.file.isEmpty && label.photo?.isEmpty != true
                && bbox.count == 4 && bbox.allSatisfy { (0...1).contains($0) }
                && bbox[2] > 0 && bbox[3] > 0 && bbox[0] + bbox[2] <= 1.000001 && bbox[1] + bbox[3] <= 1.000001
        }
        guard validLabels, calibrationIDs.count >= 2, testIDs.count >= 2,
              calibrationIDs.isDisjoint(with: testIDs), photos[output] == nil else {
            throw IdentityBenchmarkError(message: "Provide valid face boxes and distinct identities in calibration and test")
        }
        var splitByPhoto: [String: IdentityManifest.Split] = [:]
        for (file, labels) in photos {
            let keys = Set(labels.map { photoKey(for: file, under: manifestRoot, label: $0) })
            guard keys.count == 1, let key = keys.first else {
                throw IdentityBenchmarkError(message: "Each input file must identify one source photo")
            }
            for label in labels {
                if let split = splitByPhoto[key], split != label.split {
                    throw IdentityBenchmarkError(message: "Calibration and test must use distinct source photos")
                }
                splitByPhoto[key] = label.split
            }
        }

        var providers = [try FaceEmbeddingModelFactory.make(modelPath: "", modelVersion: "")]
        for candidate in arguments.dropFirst(2) {
            if candidate == "--vision-feature-print" {
                providers.append(VisionFeaturePrintEmbedder())
            } else {
                providers.append(try FaceEmbeddingModelFactory.make(modelPath: candidate, modelVersion: "benchmark"))
            }
        }
        guard Set(providers.map(\.spec.signature)).count == providers.count else {
            throw IdentityBenchmarkError(message: "Each comparison model must have a distinct fingerprint")
        }
        models = providers
    }

    func evidence(for split: IdentityManifest.Split) throws -> IdentityEvidence {
        let probe = IdentityModelProbe(models: models)
        let defaults = ClosureSettingsReader { _ in nil }
        let maxDimension = defaults.int(.facePreviewMaxDimension)
        let confidence = defaults.double(.detectConfidence)
        let maxDetections = defaults.int(.maxDetections)
        let nms = defaults.double(.nmsThreshold)
        var labels: [BenchmarkFaceLabel] = []
        var photoIds = Set<String>()
        var detections: [DetectedIdentityFace] = []
        var failedPhotos = 0
        for file in photos.keys.sorted(by: { $0.path < $1.path }) {
            guard let annotations = photos[file], let first = annotations.first, first.split == split else { continue }
            try Task.checkCancellation()
            let photo = photoKey(for: file, under: root, label: first)
            photoIds.insert(photo)
            let firstLabel = labels.count
            labels.append(contentsOf: annotations.map { BenchmarkFaceLabel(photo: photo, identity: $0.identity) })
            try autoreleasepool {
                let faces: [FaceEncodeResult]
                do {
                    let preview = try RAWDecoder.getPreview(path: file.path, maxDimension: maxDimension)
                    guard let source = CGImageSourceCreateWithData(preview.buffer as CFData, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                        throw IdentityBenchmarkError(message: "Cannot decode photo")
                    }
                    faces = try FaceEncoder.encodeFacesDetailed(
                        in: image, confidenceThreshold: confidence, maxDetections: maxDetections,
                        embedder: probe, nmsThreshold: nms).faces
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    _ = probe.takePredictions()
                    failedPhotos += 1
                    return
                }
                let predictions = probe.takePredictions()
                guard predictions.count == faces.count else {
                    throw IdentityBenchmarkError(message: "Mismatch between encoded crops and returned detections")
                }
                let detectedBoxes = faces.map { faceRect($0.bbox) }
                let overlaps = annotations.map { label in
                    let target = faceRect(label.bounds)
                    return detectedBoxes.map { FaceQuality.intersectionOverUnion(target, $0) }
                }
                var labelByDetection = [Int: Int]()
                for index in annotations.indices {
                    guard let match = uniqueBest(in: overlaps[index], minimum: minimumIoU),
                          uniqueBest(in: overlaps.map { $0[match] }, minimum: minimumIoU) == index else { continue }
                    labelByDetection[match] = firstLabel + index
                }
                for (index, face) in faces.enumerated() {
                    detections.append(DetectedIdentityFace(
                        photo: photo, labelIndex: labelByDetection[index], quality: face.quality,
                        aligned: face.aligned, predictions: predictions[index]))
                }
            }
        }
        return IdentityEvidence(
            split: split, photos: photoIds, labels: labels, detections: detections, unreadablePhotos: failedPhotos)
    }
}

private func photoKey(for file: URL, under root: URL, label: IdentityManifest.Label) -> String {
    if let photo = label.photo { return photo }
    let prefix = root.path == "/" ? "/" : root.path + "/"
    if file.path.hasPrefix(prefix) { return String(file.path.dropFirst(prefix.count)) }
    return file.path
}

func compareIdentities(arguments: [String]) throws {
    let input = try IdentityBenchmarkInput(arguments: arguments, command: "compare-identities")
    let calibrationEvidence = try input.evidence(for: .calibration)
    let testEvidence = try input.evidence(for: .test)
    let samples = calibrationEvidence.matched + testEvidence.matched
    let aligned = (calibrationEvidence.detections + testEvidence.detections).count {
        $0.aligned && $0.labelIndex != nil
    }
    let targetFMR = input.targetFalseMatchRate

    let common = samples.filter { $0.predictions.allSatisfy { $0.vector != nil } }
    let calibration = common.filter { $0.split == .calibration }
    let test = common.filter { $0.split == .test }
    let calibrationIdentities = Set(calibration.map(\.identity)).count
    let testIdentities = Set(test.map(\.identity)).count
    guard calibrationIdentities >= 2, calibration.count > calibrationIdentities,
          testIdentities >= 2, test.count > testIdentities else {
        throw IdentityBenchmarkError(message: "Too few matched faces from different identities and repeated identities")
    }
    let comparisons = try input.models.enumerated().map { index, model -> IdentityComparison in
        let calibrationHistogram = pairHistogram(calibration, model: index)
        let testHistogram = pairHistogram(test, model: index)
        guard calibrationHistogram.hasBothPairTypes, testHistogram.hasBothPairTypes else {
            throw IdentityBenchmarkError(message: "Each split needs same-identity and different-identity pairs across photos")
        }
        let thresholdBin = calibrationHistogram.thresholdBin(targetFMR: targetFMR)
        let threshold = thresholdBin.map { Double($0) / 1000 }
        let timings = samples.compactMap { sample -> Double? in
            let prediction = sample.predictions[index]
            return prediction.vector == nil ? nil : prediction.seconds * 1000
        }.sorted()
        let failures = samples.filter { $0.predictions[index].vector == nil }
        let production = FaceClusterer.defaultSimilarityThreshold
        let thresholds = threshold.flatMap { $0 == production ? nil : $0 }.map { [production, $0] } ?? [production]
        let groupings = try thresholds.flatMap { score in
            try [false, true].map { try measureGrouping(test, model: index, threshold: score, consolidate: $0) }
        }
        return IdentityComparison(
            signature: model.spec.signature, failedTestEncodings: failures.filter { $0.split == .test }.count,
            failedCalibrationEncodings: failures.filter { $0.split == .calibration }.count,
            calibrationThreshold: threshold, calibrationPairs: thresholdBin.map { calibrationHistogram.counts(at: $0) },
            testPairs: thresholdBin.map { testHistogram.counts(at: $0) },
            encodingP50Milliseconds: timings[(timings.count - 1) / 2],
            encodingP95Milliseconds: timings[Int(Double(timings.count - 1) * 0.95)],
            groupings: groupings)
    }
    let report = IdentityReport(
        labels: calibrationEvidence.labels.count + testEvidence.labels.count,
        unreadablePhotos: calibrationEvidence.unreadablePhotos + testEvidence.unreadablePhotos,
        matchedLabels: samples.count, matchedAlignedLabels: aligned,
        commonCalibrationLabels: calibration.count, commonTestLabels: test.count,
        commonCalibrationIdentities: calibrationIdentities, commonTestIdentities: testIdentities,
        minimumIoU: input.minimumIoU, targetFalseMatchRate: targetFMR, models: comparisons)
    try FaceBenchmarkCoding.reportEncoder.encode(report).write(to: input.output, options: .withoutOverwriting)
}

private func faceRect(_ bounds: [Double]) -> CGRect {
    CGRect(x: bounds[0], y: bounds[1], width: bounds[2], height: bounds[3])
}

private func uniqueBest(in scores: [Double], minimum: Double) -> Int? {
    guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }),
          scores[best] >= minimum,
          !scores.indices.contains(where: { $0 != best && scores[best] - scores[$0] < 0.1 })
    else { return nil }
    return best
}

/// Calibrate at 0.001 cosine resolution while keeping memory independent of the
/// number of negative pairs. Bins from -1000 to 1000 represent the full score range.
struct PairHistogram {
    var same = [Int](repeating: 0, count: 2001)
    var different = [Int](repeating: 0, count: 2001)

    var hasBothPairTypes: Bool {
        same.contains { $0 > 0 } && different.contains { $0 > 0 }
    }

    func counts(at bin: Int) -> PairCounts {
        let start = bin + 1000
        return PairCounts(
            same: same.reduce(0, +), different: different.reduce(0, +),
            acceptedSame: same[start...].reduce(0, +), acceptedDifferent: different[start...].reduce(0, +))
    }

    func thresholdBin(targetFMR: Double) -> Int? {
        let budget = Int(Double(different.reduce(0, +)) * targetFMR)
        var accepted = 0
        for index in stride(from: 2000, through: 1000, by: -1) {
            accepted += different[index]
            if accepted > budget { return index == 2000 ? nil : index - 999 }
        }
        return 0
    }
}

func pairHistogram(_ samples: [LabeledPrediction], model: Int) -> PairHistogram {
    let vectors = samples.map { $0.predictions[model].vector! }
    var histogram = PairHistogram()
    for left in samples.indices {
        for right in (left + 1)..<samples.count where samples[left].photo != samples[right].photo {
            var score = 0.0
            vDSP_dotprD(vectors[left], 1, vectors[right], 1, &score, vDSP_Length(vectors[left].count))
            let bin = min(2000, max(0, Int(floor(score * 1000)) + 1000))
            if samples[left].identity == samples[right].identity {
                histogram.same[bin] += 1
            } else {
                histogram.different[bin] += 1
            }
        }
    }
    return histogram
}

private func measureGrouping(
    _ samples: [LabeledPrediction], model: Int, threshold: Double, consolidate: Bool
) throws -> GroupingResult {
    let entries = samples.enumerated().map { index, sample in
        EmbeddingEntry(observationId: index, photoId: sample.photo,
                       embedding: sample.predictions[model].vector!.map(Float.init), quality: sample.quality)
    }
    let start = DispatchTime.now().uptimeNanoseconds
    let result = try FaceClusterer.groupIdentities(
        entries: entries, similarityThreshold: threshold, minSamples: FaceClusterer.defaultMinSamples,
        coreQualityFloor: 0.35, ambiguityMargin: 0.01, consolidate: consolidate)
    let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
    var clusters = [Int?](repeating: nil, count: samples.count)
    for (cluster, members) in result.clusters.enumerated() {
        for member in members { clusters[member.observationId] = cluster }
    }
    var pairs = PairCounts()
    for left in samples.indices {
        for right in (left + 1)..<samples.count {
            let grouped = clusters[left] != nil && clusters[left] == clusters[right]
            if samples[left].identity == samples[right].identity && samples[left].photo != samples[right].photo {
                pairs.same += 1
                if grouped { pairs.acceptedSame += 1 }
            } else {
                pairs.different += 1
                if grouped { pairs.acceptedDifferent += 1 }
            }
        }
    }
    return GroupingResult(similarityThreshold: threshold, consolidation: consolidate, groups: result.clusters.count,
                          ungrouped: result.noise.count, testPairs: pairs, seconds: seconds)
}
