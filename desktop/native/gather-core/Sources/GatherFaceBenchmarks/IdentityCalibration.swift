import CryptoKit
import Foundation
import GatherAnalysis
import GatherProtocol

private struct ClusterParameters: Encodable, Equatable {
    let similarityThreshold: Double
    let minimumSamples: Int
    let coreQualityFloor: Double
    let ambiguityMargin: Double

    static let production = {
        let defaults = ClosureSettingsReader { _ in nil }
        return ClusterParameters(
            similarityThreshold: defaults.double(.defaultEps), minimumSamples: defaults.int(.defaultMinSamples),
            coreQualityFloor: defaults.double(.faceCoreQuality), ambiguityMargin: defaults.double(.faceMatchMargin))
    }()

    func group(_ entries: [EmbeddingEntry]) throws -> FaceClusterResult {
        try FaceClusterer.groupIdentities(
            entries: entries, similarityThreshold: similarityThreshold, minSamples: minimumSamples,
            coreQualityFloor: coreQualityFloor, ambiguityMargin: ambiguityMargin,
            isCancelled: Task<Never, Never>.checkCancellation)
    }
}

private struct ClusteringAccuracy: Encodable {
    let groups: Int
    let linkedFaces: Int
    let linkedLabels: Int
    let truePairs: Int
    let falsePairs: Int
    let unattributedPairs: Int
    let mixedGroups: Int
    let seconds: Double

    var falseMergeRate: Double {
        let linkedPairs = truePairs + falsePairs
        return linkedPairs > 0 ? Double(falsePairs) / Double(linkedPairs) : 0
    }

    func withinErrorBudget(of baseline: Self) -> Bool {
        falsePairs <= baseline.falsePairs && falseMergeRate <= baseline.falseMergeRate
    }
}

private struct ClusteringTrial: Encodable {
    let full: ClusteringAccuracy
    let incremental: ClusteringAccuracy

    var totalTruePairs: Int { full.truePairs + incremental.truePairs }

    func withinErrorBudget(of baseline: Self) -> Bool {
        full.withinErrorBudget(of: baseline.full) && incremental.withinErrorBudget(of: baseline.incremental)
    }

    func improvesRecall(over baseline: Self) -> Bool {
        full.truePairs >= baseline.full.truePairs && incremental.truePairs >= baseline.incremental.truePairs
            && totalTruePairs > baseline.totalTruePairs
    }

    func worstRecallGain(over baseline: Self) -> Int {
        min(full.truePairs - baseline.full.truePairs, incremental.truePairs - baseline.incremental.truePairs)
    }
}

private struct IdentityEvidenceSummary: Encodable {
    let photos: Int
    let initialPhotos: Int
    let identities: Int
    let labels: Int
    let detections: Int
    let matchedLabels: Int
    let alignedMatches: Int
    let unreadablePhotos: Int
    let sameIdentityPairs: Int
}

private struct ModelCalibration: Encodable {
    let signature: String
    let parameters: ClusterParameters
    let verificationThreshold: Double?
    let trials: Int
    let trialsWithinErrorBudget: Int
    let calibration: ClusteringTrial
}

private struct FrozenComparison: Encodable {
    let profile: ModelCalibration
    let holdout: ClusteringTrial
    let holdoutVerification: PairCounts?
    let failedHoldoutEncodings: Int
    let encodingP50Milliseconds: Double?
    let encodingP95Milliseconds: Double?
    let withinHoldoutErrorBudget: Bool
    let improvesHoldoutRecall: Bool
}

private struct CalibrationReport: Encodable {
    let minimumIoU: Double
    let targetVerificationFalseMatchRate: Double
    let calibration: IdentityEvidenceSummary
    let holdout: IdentityEvidenceSummary
    let baselineSignature: String
    let baselineParameters: ClusterParameters
    let baselineCalibration: ClusteringTrial
    let baselineHoldout: ClusteringTrial
    let profiles: [FrozenComparison]
}

private struct ClusteringWorkload {
    let evidence: IdentityEvidence
    let initialPhotos: Set<String>

    init(evidence: IdentityEvidence) throws {
        self.evidence = evidence
        // A fixed photo order independent of identity and filesystem enumeration.
        let keys = evidence.photos.map { photo in (photo, Array(SHA256.hash(data: Data(photo.utf8)))) }
        let order = keys.sorted {
            $0.1 == $1.1 ? $0.0 < $1.0 : $0.1.lexicographicallyPrecedes($1.1)
        }.map(\.0)
        initialPhotos = Set(order.prefix(order.count * 9 / 10))
        guard sameIdentityPairCount > 0, !initialPhotos.isEmpty,
              Set(evidence.labels.map(\.identity)).count >= 2 else {
            throw IdentityBenchmarkError(message: "Each split needs repeated identities and independent photos")
        }
    }

    private var sameIdentityPairCount: Int {
        let byIdentity = Dictionary(grouping: evidence.labels, by: \.identity)
        return byIdentity.values.reduce(0) { total, labels in
            let repeatedPhoto = Dictionary(grouping: labels, by: \.photo).values.reduce(0) { $0 + pairs($1.count) }
            return total + pairs(labels.count) - repeatedPhoto
        }
    }

    var summary: IdentityEvidenceSummary {
        IdentityEvidenceSummary(
            photos: evidence.photos.count, initialPhotos: initialPhotos.count,
            identities: Set(evidence.labels.map(\.identity)).count, labels: evidence.labels.count,
            detections: evidence.detections.count,
            matchedLabels: evidence.detections.count { $0.labelIndex != nil },
            alignedMatches: evidence.detections.count { $0.aligned && $0.labelIndex != nil },
            unreadablePhotos: evidence.unreadablePhotos, sameIdentityPairs: sameIdentityPairCount)
    }

    func entries(for model: Int) -> [EmbeddingEntry] {
        evidence.detections.enumerated().compactMap { index, face in
            guard let vector = face.predictions[model].vector else { return nil }
            return EmbeddingEntry(
                observationId: index, photoId: face.photo, embedding: vector.map(Float.init), quality: face.quality)
        }
    }

    func full(_ parameters: ClusterParameters, entries: [EmbeddingEntry]) throws -> ClusteringAccuracy {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try parameters.group(entries)
        let end = DispatchTime.now().uptimeNanoseconds
        return measure(result.clusters, seconds: Double(end - start) / 1_000_000_000)
    }

    func incremental(
        _ parameters: ClusterParameters, entries: [EmbeddingEntry]
    ) throws -> ClusteringAccuracy {
        let initial = entries.filter { initialPhotos.contains($0.photoId) }
        let seed = try parameters.group(initial)
        let start = DispatchTime.now().uptimeNanoseconds
        var clusters = Dictionary(uniqueKeysWithValues: seed.clusters.enumerated().map { ($0.offset, $0.element) })
        let covered = Set(seed.clusters.joined().map(\.observationId))
        // Match the service: old noise can join once there is enough new evidence.
        let update = try FaceClusterer.updateIdentityGroups(
            existing: seed.clusters.enumerated().map { ($0.offset, $0.element) },
            newEntries: entries.filter { !covered.contains($0.observationId) },
            similarityThreshold: parameters.similarityThreshold, minSamples: parameters.minimumSamples,
            coreQualityFloor: parameters.coreQualityFloor, ambiguityMargin: parameters.ambiguityMargin,
            isCancelled: Task<Never, Never>.checkCancellation)
        for merge in update.merges {
            guard let moved = clusters.removeValue(forKey: merge.sourceClusterId),
                  clusters[merge.targetClusterId] != nil else {
                throw IdentityBenchmarkError(message: "Incremental grouping returned an invalid cluster move")
            }
            clusters[merge.targetClusterId, default: []].append(contentsOf: moved)
        }
        var nextId = seed.clusters.count
        for assignment in update.assignments {
            if let id = assignment.clusterId {
                guard clusters[id] != nil else {
                    throw IdentityBenchmarkError(message: "Incremental grouping referenced an unknown cluster")
                }
                clusters[id, default: []].append(contentsOf: assignment.entries)
            } else {
                clusters[nextId] = assignment.entries
                nextId += 1
            }
        }
        let end = DispatchTime.now().uptimeNanoseconds
        return measure(clusters.values, seconds: Double(end - start) / 1_000_000_000)
    }

    func trial(_ parameters: ClusterParameters, entries: [EmbeddingEntry]) throws -> ClusteringTrial {
        try ClusteringTrial(full: full(parameters, entries: entries), incremental: incremental(parameters, entries: entries))
    }

    private func measure(_ clusters: some Collection<[EmbeddingEntry]>, seconds: Double) -> ClusteringAccuracy {
        var linkedFaces = 0
        var linkedLabels = 0
        var truePairs = 0
        var falsePairs = 0
        var unattributedPairs = 0
        var mixedGroups = 0
        for members in clusters {
            var byIdentity: [String: Int] = [:]
            var knownCount = 0
            for member in members {
                if let label = evidence.detections[member.observationId].labelIndex {
                    byIdentity[evidence.labels[label].identity, default: 0] += 1
                    knownCount += 1
                }
            }
            let samePairs = byIdentity.values.reduce(0) { $0 + pairs($1) }
            let knownPairs = pairs(knownCount)
            truePairs += samePairs
            falsePairs += knownPairs - samePairs
            unattributedPairs += pairs(members.count) - knownPairs
            linkedFaces += members.count
            linkedLabels += knownCount
            if byIdentity.count > 1 { mixedGroups += 1 }
        }
        return ClusteringAccuracy(
            groups: clusters.count, linkedFaces: linkedFaces, linkedLabels: linkedLabels,
            truePairs: truePairs, falsePairs: falsePairs, unattributedPairs: unattributedPairs,
            mixedGroups: mixedGroups, seconds: seconds)
    }
}

private func pairs(_ count: Int) -> Int { count * (count - 1) / 2 }

func calibrateIdentities(arguments: [String]) throws {
    let input = try IdentityBenchmarkInput(arguments: arguments, command: "calibrate-identities")
    let calibration = try ClusteringWorkload(evidence: input.evidence(for: .calibration))
    let baselineCalibration = try calibration.trial(.production, entries: calibration.entries(for: 0))
    let matchedCalibration = calibration.evidence.matched.filter { $0.predictions.allSatisfy { $0.vector != nil } }
    let profiles = try input.models.enumerated().map { index, model in
        let verification = pairHistogram(matchedCalibration, model: index)
        guard verification.hasBothPairTypes else {
            throw IdentityBenchmarkError(message: "Calibration needs matches from repeated and distinct identities")
        }
        return try tune(
            signature: model.spec.signature, model: index, workload: calibration, baseline: baselineCalibration,
            verificationBin: verification.thresholdBin(targetFMR: input.targetFalseMatchRate))
    }
    print("Locked \(profiles.count) model profiles on \(calibration.evidence.labels.count) calibration labels.")
    fflush(nil)

    // Lock one profile per fingerprint before decoding or scoring any holdout image.
    let holdout = try ClusteringWorkload(evidence: input.evidence(for: .test))
    let baselineHoldout = try holdout.trial(.production, entries: holdout.entries(for: 0))
    let matchedHoldout = holdout.evidence.matched.filter { $0.predictions.allSatisfy { $0.vector != nil } }
    let comparisons = try profiles.enumerated().map { index, profile in
        let result = try holdout.trial(profile.parameters, entries: holdout.entries(for: index))
        let verification = pairHistogram(matchedHoldout, model: index)
        let timings = holdout.evidence.detections.compactMap { face -> Double? in
            guard face.labelIndex != nil, face.predictions[index].vector != nil else { return nil }
            return face.predictions[index].seconds * 1_000
        }.sorted()
        let acceptedVerification = profile.verificationThreshold.flatMap { threshold in
            verification.hasBothPairTypes ? verification.counts(at: Int((threshold * 1000).rounded())) : nil
        }
        return FrozenComparison(
            profile: profile, holdout: result, holdoutVerification: acceptedVerification,
            failedHoldoutEncodings: holdout.evidence.detections.count { $0.predictions[index].vector == nil },
            encodingP50Milliseconds: timings.isEmpty ? nil : timings[(timings.count - 1) / 2],
            encodingP95Milliseconds: timings.isEmpty ? nil : timings[Int(Double(timings.count - 1) * 0.95)],
            withinHoldoutErrorBudget: result.withinErrorBudget(of: baselineHoldout),
            improvesHoldoutRecall: result.improvesRecall(over: baselineHoldout))
    }
    let report = CalibrationReport(
        minimumIoU: input.minimumIoU, targetVerificationFalseMatchRate: input.targetFalseMatchRate,
        calibration: calibration.summary, holdout: holdout.summary,
        baselineSignature: input.models[0].spec.signature, baselineParameters: .production,
        baselineCalibration: baselineCalibration, baselineHoldout: baselineHoldout, profiles: comparisons)
    try FaceBenchmarkCoding.reportEncoder.encode(report).write(to: input.output, options: .withoutOverwriting)
}

private func tune(
    signature: String, model: Int, workload: ClusteringWorkload, baseline: ClusteringTrial, verificationBin: Int?
) throws -> ModelCalibration {
    let entries = workload.entries(for: model)
    var bins = Set(stride(from: 300, through: 900, by: 25))
    if let verificationBin { bins.insert(verificationBin) }
    var trials = 0
    var safe = 0
    var winner: (parameters: ClusterParameters, result: ClusteringTrial)?
    // Visit stricter configurations first and retain them on exact recall ties.
    for bin in bins.sorted(by: >) {
        for samples in [3, 2] {
            for quality in [0.50, 0.35, 0.25] {
                for margin in [0.05, 0.025, 0.01] {
                    try Task.checkCancellation()
                    let parameters = ClusterParameters(
                        similarityThreshold: Double(bin) / 1000, minimumSamples: samples,
                        coreQualityFloor: quality, ambiguityMargin: margin)
                    trials += 1
                    let full = try workload.full(parameters, entries: entries)
                    guard full.withinErrorBudget(of: baseline.full) else { continue }
                    let incremental = try workload.incremental(parameters, entries: entries)
                    guard incremental.withinErrorBudget(of: baseline.incremental) else { continue }
                    safe += 1
                    let result = ClusteringTrial(full: full, incremental: incremental)
                    let score = (result.worstRecallGain(over: baseline), result.totalTruePairs)
                    let previous = winner.map { ($0.result.worstRecallGain(over: baseline), $0.result.totalTruePairs) }
                    if previous.map({ score > $0 }) ?? true {
                        winner = (parameters, result)
                    }
                }
            }
        }
    }
    guard let winner else {
        throw IdentityBenchmarkError(message: "No cluster profile met the calibration error budget for \(signature)")
    }
    return ModelCalibration(
        signature: signature, parameters: winner.parameters,
        verificationThreshold: verificationBin.map { Double($0) / 1000 },
        trials: trials, trialsWithinErrorBudget: safe, calibration: winner.result)
}
