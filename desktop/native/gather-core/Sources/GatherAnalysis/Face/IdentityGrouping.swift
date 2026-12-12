import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

extension FaceClusterer {
    /// Quality-first complete-link grouping. Every core must match every other core;
    /// lower-quality faces may join a supported group without expanding its core.
    public static func groupIdentities(
        entries: [EmbeddingEntry],
        similarityThreshold: Double,
        minSamples: Int,
        coreQualityFloor: Double,
        ambiguityMargin: Double,
        consolidate: Bool = true,
        separations: [FaceIdentitySeparation] = [],
        onProgress: ((Int, Int) -> Void)? = nil,
        isCancelled: (() throws -> Void)? = nil
    ) throws -> FaceClusterResult {
        let result = try updateIdentityGroups(
            existing: [], newEntries: entries, similarityThreshold: similarityThreshold,
            minSamples: minSamples, coreQualityFloor: coreQualityFloor,
            ambiguityMargin: ambiguityMargin, consolidate: consolidate, separations: separations,
            onProgress: onProgress, isCancelled: isCancelled)
        return FaceClusterResult(clusters: result.assignments.map(\.entries), noise: result.noise)
    }

    /// Incremental analysis checks new or expanded groups for consolidation. The caller
    /// supplies only groups whose memberships may change automatically.
    public static func updateIdentityGroups(
        existing: [(clusterId: Int, entries: [EmbeddingEntry])],
        newEntries: [EmbeddingEntry],
        similarityThreshold: Double,
        minSamples: Int,
        coreQualityFloor: Double,
        ambiguityMargin: Double,
        consolidate: Bool = true,
        separations: [FaceIdentitySeparation] = [],
        suggestedPersonIds: [Int: String] = [:],
        onProgress: ((Int, Int) -> Void)? = nil,
        isCancelled: (() throws -> Void)? = nil
    ) throws -> IncrementalClusterResult {
        // Opposite signs identify the two sides of the same manual separation.
        var separationTags: [Int: [Int]] = [:]
        for (index, separation) in separations.enumerated() {
            let tag = index + 1
            for id in separation.members { separationTags[id, default: []].append(tag) }
            for id in separation.peers { separationTags[id, default: []].append(-tag) }
        }
        var groups: [IdentityGroup] = []
        for (id, members) in existing {
            try isCancelled?()
            let core = members.compactMap { entry in
                entry.quality >= coreQualityFloor && !entry.needsDetectorCorroboration ? IdentityVector(entry) : nil
            }.sorted(by: IdentityVector.precedes)
            guard !core.isEmpty else { continue }
            let photos = Set(members.map(\.photoId))
            guard photos.count == members.count else { continue }
            let tags = separationTags.isEmpty ? [] : Set(members.flatMap { separationTags[$0.observationId] ?? [] })
            groups.append(IdentityGroup(id: id, core: core, photos: photos,
                                        separationTags: tags))
        }

        var cores: [IdentityVector] = []
        var deferred: [IdentityVector] = []
        var noise: [EmbeddingEntry] = []
        let ordered = newEntries.sorted { lhs, rhs in
            let a = lhs.quality.isFinite ? lhs.quality : 0
            let b = rhs.quality.isFinite ? rhs.quality : 0
            return a == b ? lhs.observationId < rhs.observationId : a > b
        }
        for entry in ordered {
            try isCancelled?()
            guard let sample = IdentityVector(entry) else {
                noise.append(entry)
                continue
            }
            guard entry.quality >= coreQualityFloor, !entry.needsDetectorCorroboration else {
                deferred.append(sample)
                continue
            }
            cores.append(sample)
        }

        let batchSize = 32
        var coreScreen = RepresentativeScreen()
        for start in stride(from: 0, to: cores.count, by: batchSize) {
            try isCancelled?()
            let batch = cores[start..<min(start + batchSize, cores.count)]
            let screenedCount = groups.count
            let candidates = coreScreen.candidates(
                for: batch, groups: groups, floor: similarityThreshold - max(0, ambiguityMargin))
            for (offset, sample) in batch.enumerated() {
                try isCancelled?()
                let tags = separationTags[sample.entry.observationId] ?? []
                switch try destination(
                    for: sample, in: groups, threshold: similarityThreshold, margin: ambiguityMargin,
                    separationTags: tags,
                    candidates: candidates?[offset], screenedCount: screenedCount,
                    isCancelled: isCancelled
                ) {
                case .group(let index):
                    groups[index].add(sample, asCore: true, separationTags: tags)
                case .unknown:
                    groups.append(IdentityGroup(
                        id: nil, core: [sample], photos: [sample.entry.photoId],
                        separationTags: Set(tags), additions: [sample.entry]))
                case .ambiguous:
                    // A high-quality tie stays unresolved. It cannot be written as a
                    // border member and accidentally reconstructed as a core later.
                    noise.append(sample.entry)
                }
            }
            onProgress?(start + batch.count, newEntries.count)
        }

        let minimum = max(1, minSamples)
        groups = groups.filter { group in
            if group.core.count >= minimum { return true }
            noise.append(contentsOf: group.additions)
            return false
        }
        let merges = consolidate
            ? try consolidateIdentityGroups(
                &groups, threshold: similarityThreshold, margin: ambiguityMargin,
                suggestedPersonIds: suggestedPersonIds, isCancelled: isCancelled)
            : []
        var deferredScreen = RepresentativeScreen()
        for start in stride(from: 0, to: deferred.count, by: batchSize) {
            try isCancelled?()
            let batch = deferred[start..<min(start + batchSize, deferred.count)]
            let candidates = deferredScreen.candidates(
                for: batch, groups: groups, floor: min(1, similarityThreshold) - max(0.02, ambiguityMargin))
            for (offset, sample) in batch.enumerated() {
                try isCancelled?()
                let corroboration = sample.entry.needsDetectorCorroboration
                let tags = separationTags[sample.entry.observationId] ?? []
                if case let .group(index) = try destination(
                    for: sample, in: groups,
                    threshold: corroboration ? min(1, similarityThreshold + 0.03) : similarityThreshold,
                    margin: corroboration ? max(0.02, ambiguityMargin) : ambiguityMargin,
                    minimumCores: corroboration ? 2 : 1,
                    separationTags: tags,
                    candidates: candidates?[offset], screenedCount: groups.count,
                    isCancelled: isCancelled
                ) {
                    groups[index].add(sample, asCore: false, separationTags: tags)
                } else {
                    noise.append(sample.entry)
                }
            }
            onProgress?(cores.count + start + batch.count, newEntries.count)
        }
        onProgress?(newEntries.count, newEntries.count)
        return IncrementalClusterResult(
            assignments: groups.compactMap { group in
                guard !group.additions.isEmpty else { return nil }
                return IncrementalClusterAssignment(clusterId: group.id, entries: group.additions.sorted {
                    $0.observationId < $1.observationId
                })
            },
            noise: noise.sorted { $0.observationId < $1.observationId }, merges: merges)
    }
}

/// A group can only match when its first core matches. Compute these necessary
/// comparisons in blocks, then verify candidates against every core with the
/// original cosine implementation. Leaders added during a block are checked individually.
private struct RepresentativeScreen {
    #if canImport(Accelerate)
    private var leaders: [Float] = []
    private var leaderCount = 0
    private var dimension: Int?
    private var products: [Float] = []
    #endif

    /// Groups are appended within one phase. Their first core stays fixed until
    /// consolidation, which starts a separate screen.
    mutating func candidates(
        for batch: ArraySlice<IdentityVector>, groups: [IdentityGroup], floor: Double
    ) -> [[Int]]? {
        #if canImport(Accelerate)
        guard groups.count >= 64, batch.count >= 4,
              let dimension = batch.first?.values.count, dimension > 0,
              self.dimension == nil || self.dimension == dimension,
              batch.allSatisfy({ $0.values.count == dimension }) else { return nil }
        self.dimension = dimension
        for group in groups[leaderCount...] {
            let leader = group.core[0].values
            guard leader.count == dimension else { return nil }
            leaders.append(contentsOf: leader)
            leaderCount += 1
        }
        let queries = batch.flatMap(\.values)
        var transposed = [Float](repeating: 0, count: queries.count)
        vDSP_mtrans(queries, 1, &transposed, 1, vDSP_Length(dimension), vDSP_Length(batch.count))
        // Use a permissive screen around the cutoff. Exact cosine still decides
        // the threshold and margin for every surviving group.
        let tolerance = max(1e-5, Double(dimension) * Double(Float.ulpOfOne) * 2)
        let lowerBound = Float(floor - tolerance)
        var matches = [[Int]](repeating: [], count: batch.count)
        let blockSize = 8_192
        let blockCapacity = min(groups.count, blockSize) * batch.count
        if products.count < blockCapacity {
            products = [Float](repeating: 0, count: min(blockSize * batch.count,
                                                       max(blockCapacity, products.count * 2)))
        }
        for start in stride(from: 0, to: groups.count, by: blockSize) {
            let count = min(blockSize, groups.count - start)
            leaders.withUnsafeBufferPointer { buffer in
                vDSP_mmul(
                    buffer.baseAddress! + start * dimension, 1, transposed, 1, &products, 1,
                    vDSP_Length(count), vDSP_Length(batch.count), vDSP_Length(dimension))
            }
            for group in 0..<count {
                let offset = group * batch.count
                for sample in matches.indices {
                    let score = products[offset + sample]
                    if !score.isFinite || score >= lowerBound { matches[sample].append(start + group) }
                }
            }
        }
        return matches
        #else
        return nil
        #endif
    }
}

private struct IdentityVector {
    let entry: EmbeddingEntry
    let values: [Float]

    init?(_ entry: EmbeddingEntry) {
        var squareNorm = 0.0
        for value in entry.embedding { squareNorm += Double(value) * Double(value) }
        guard squareNorm > 0, squareNorm.isFinite else { return nil }
        let norm = squareNorm.squareRoot()
        self.entry = entry
        values = entry.embedding.map { Float(Double($0) / norm) }
    }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.entry.quality == rhs.entry.quality
            ? lhs.entry.observationId < rhs.entry.observationId
            : lhs.entry.quality > rhs.entry.quality
    }

    func cosine(to other: Self) -> Double {
        guard values.count == other.values.count else { return -.infinity }
        #if canImport(Accelerate)
        var dot: Float = 0
        vDSP_dotpr(values, 1, other.values, 1, &dot, vDSP_Length(values.count))
        return min(1, Double(dot))
        #else
        return min(1, zip(values, other.values).reduce(0.0) { $0 + Double($1.0) * Double($1.1) })
        #endif
    }
}

private struct IdentityGroup {
    let id: Int?
    var core: [IdentityVector]
    var photos: Set<String>
    var separationTags: Set<Int>
    var additions: [EmbeddingEntry] = []

    mutating func add(_ sample: IdentityVector, asCore: Bool, separationTags: [Int]) {
        if asCore { core.append(sample) }
        photos.insert(sample.entry.photoId)
        self.separationTags.formUnion(separationTags)
        additions.append(sample.entry)
    }

    func minimumSimilarity(
        to sample: IdentityVector, threshold: Double, isCancelled: (() throws -> Void)?
    ) throws -> Double {
        var lowest = 1.0
        for (index, anchor) in core.enumerated() {
            if index > 0 && index.isMultiple(of: 128) { try isCancelled?() }
            lowest = min(lowest, sample.cosine(to: anchor))
            if lowest < threshold { break }
        }
        return lowest
    }
}

private struct ConsolidationEvidence {
    let exemplars: [IdentityVector]
    let entity: String?
    let personId: String?

    init(group: IdentityGroup, personId: String?) {
        let core = group.core
        let hints = core.compactMap { $0.entry.systemIdentityHint }
        if hints.count >= 2, let hint = hints.first, hints.allSatisfy({ $0 == hint }) {
            entity = hint
        } else {
            entity = nil
        }
        self.personId = personId
        // Start with the highest-quality face, then cover different appearances
        // using actual observations instead of averages.
        let first = core.indices.min { IdentityVector.precedes(core[$0], core[$1]) }!
        var exemplars = [core[first]]
        var closest = [Double](repeating: -.infinity, count: core.count)
        closest[first] = .infinity
        while exemplars.count < min(4, core.count) {
            let previous = exemplars[exemplars.count - 1]
            for index in core.indices where closest[index] != .infinity {
                closest[index] = max(closest[index], previous.cosine(to: core[index]))
            }
            let next = core.indices.min {
                closest[$0] == closest[$1]
                    ? IdentityVector.precedes(core[$0], core[$1])
                    : closest[$0] < closest[$1]
            }!
            exemplars.append(core[next])
            closest[next] = .infinity
        }
        self.exemplars = exemplars
    }

    func support(from other: Self, minimum: Double) -> Double? {
        var links = SIMD16<Double>(repeating: -.infinity)
        var bestOnRight = SIMD4<Double>(repeating: -.infinity)
        var strongest = (left: 0, right: 0, score: -Double.infinity)
        var weakestSupport = 1.0
        for (left, exemplar) in exemplars.enumerated() {
            var bestOnLeft = -Double.infinity
            for (right, peer) in other.exemplars.enumerated() {
                let score = exemplar.cosine(to: peer)
                guard score >= minimum else { continue }
                bestOnLeft = max(bestOnLeft, score)
                bestOnRight[right] = max(bestOnRight[right], score)
                links[left * 4 + right] = score
                if score > strongest.score { strongest = (left, right, score) }
            }
            guard bestOnLeft >= minimum else { return nil }
            weakestSupport = min(weakestSupport, bestOnLeft)
        }
        for right in other.exemplars.indices {
            guard bestOnRight[right] >= minimum else { return nil }
            weakestSupport = min(weakestSupport, bestOnRight[right])
        }
        // Use the strongest link with a disjoint peer, or take the best
        // alternative from each of its two endpoints.
        var disjoint = -Double.infinity
        var sharesLeft = -Double.infinity
        var sharesRight = -Double.infinity
        for left in exemplars.indices {
            for right in other.exemplars.indices {
                let score = links[left * 4 + right]
                if left == strongest.left {
                    if right != strongest.right { sharesLeft = max(sharesLeft, score) }
                } else if right == strongest.right {
                    sharesRight = max(sharesRight, score)
                } else {
                    disjoint = max(disjoint, score)
                }
            }
        }
        let supportedPair = max(disjoint, min(sharesLeft, sharesRight))
        guard supportedPair >= minimum else { return nil }
        return min(weakestSupport, supportedPair)
    }
}

private struct ConsolidationRanking {
    var best: (index: Int, score: Double, acceptable: Bool)?
    var runnerUp = -Double.infinity

    mutating func record(_ index: Int, score: Double, acceptable: Bool) {
        if let best, best.score >= score {
            runnerUp = max(runnerUp, score)
        } else {
            runnerUp = best?.score ?? -.infinity
            best = (index, score, acceptable)
        }
    }

    func winner(margin: Double) -> Int? {
        guard let best, best.acceptable, best.score - runnerUp >= margin else { return nil }
        return best.index
    }
}

private func consolidateIdentityGroups(
    _ groups: inout [IdentityGroup],
    threshold: Double,
    margin: Double,
    suggestedPersonIds: [Int: String],
    isCancelled: (() throws -> Void)?
) throws -> [IdentityClusterMerge] {
    let eligibleIndices = groups.indices.filter { groups[$0].core.count >= 2 }
    let eligible = eligibleIndices.map { groups[$0] }
    let changed = eligible.indices.filter { index in
        // Consolidation is driven by newly added core evidence, never a weak retry.
        !eligible[index].additions.isEmpty
    }
    guard eligible.count >= 2, !changed.isEmpty else { return [] }
    let changedSet = Set(changed)
    let margin = max(1e-6, margin)
    let ordinaryThreshold = min(1, threshold + 0.02)
    let contradictionFloor = max(-1, threshold - 0.12)
    let comparisonFloor = threshold - margin
    var evidence: [Int: ConsolidationEvidence] = [:]
    var rankings = [ConsolidationRanking](repeating: ConsolidationRanking(), count: eligible.count)

    func evidenceForGroup(_ index: Int) -> ConsolidationEvidence {
        if let cached = evidence[index] { return cached }
        let group = eligible[index]
        let result = ConsolidationEvidence(group: group, personId: group.id.flatMap { suggestedPersonIds[$0] })
        evidence[index] = result
        return result
    }

    func compare(_ left: Int, _ right: Int) throws {
        let a = eligible[left], b = eligible[right]
        guard a.core[0].cosine(to: b.core[0]) >= contradictionFloor,
              a.photos.isDisjoint(with: b.photos),
              !a.separationTags.contains(where: { b.separationTags.contains(-$0) }) else { return }
        let lhs = evidenceForGroup(left), rhs = evidenceForGroup(right)
        if let person = lhs.personId, let peer = rhs.personId, person != peer { return }
        guard let score = lhs.support(from: rhs, minimum: comparisonFloor) else { return }
        for sample in a.core {
            try isCancelled?()
            if try b.minimumSimilarity(to: sample, threshold: contradictionFloor, isCancelled: isCancelled)
                < contradictionFloor { return }
        }
        let corroborated = lhs.entity != nil && lhs.entity == rhs.entity
        let acceptable = score >= (corroborated ? threshold : ordinaryThreshold)
        rankings[left].record(right, score: score, acceptable: acceptable)
        rankings[right].record(left, score: score, acceptable: acceptable)
    }

    var consolidationScreen = RepresentativeScreen()
    func rank(_ queries: [Int], excluding excluded: Set<Int>) throws {
        let querySet = Set(queries)
        let allCandidates = Array(eligible.indices)
        let batchSize = 32
        for start in stride(from: 0, to: queries.count, by: batchSize) {
            try isCancelled?()
            let indices = queries[start..<min(start + batchSize, queries.count)]
            let leaders = indices.map { eligible[$0].core[0] }
            let matches = consolidationScreen.candidates(
                for: leaders[...], groups: eligible, floor: contradictionFloor)
            for (offset, left) in indices.enumerated() {
                try isCancelled?()
                let candidates = matches?[offset] ?? allCandidates
                for right in candidates {
                    if right.isMultiple(of: 128) { try isCancelled?() }
                    guard left != right, !excluded.contains(right),
                          left < right || !querySet.contains(right) else { continue }
                    try compare(left, right)
                }
            }
        }
    }

    try rank(changed, excluding: [])
    // A proposed incumbent must also prefer this match over other incumbents.
    let proposed = Set(changed.compactMap { rankings[$0].winner(margin: margin) }).subtracting(changedSet)
    try rank(proposed.sorted(), excluding: changedSet)

    var absorbed = Set<Int>()
    var merges: [IdentityClusterMerge] = []
    for left in changed {
        guard let right = rankings[left].winner(margin: margin),
              rankings[right].winner(margin: margin) == left,
              !absorbed.contains(eligibleIndices[left]), !absorbed.contains(eligibleIndices[right])
        else { continue }
        let a = eligibleIndices[left], b = eligibleIndices[right]
        let aWins = (groups[a].id ?? Int.max, a) < (groups[b].id ?? Int.max, b)
        let target = aWins ? a : b
        let source = aWins ? b : a
        if let targetId = groups[target].id, let sourceId = groups[source].id {
            merges.append(IdentityClusterMerge(sourceClusterId: sourceId, targetClusterId: targetId))
        }
        groups[target].core += groups[source].core
        groups[target].photos.formUnion(groups[source].photos)
        groups[target].separationTags.formUnion(groups[source].separationTags)
        groups[target].additions += groups[source].additions
        absorbed.insert(source)
    }
    if !absorbed.isEmpty {
        groups = groups.enumerated().compactMap { absorbed.contains($0.offset) ? nil : $0.element }
    }
    return merges
}

private enum IdentityDestination {
    case group(Int)
    case unknown
    case ambiguous
}

private func destination(
    for sample: IdentityVector,
    in groups: [IdentityGroup],
    threshold: Double,
    margin: Double,
    minimumCores: Int = 1,
    separationTags: [Int] = [],
    candidates: [Int]? = nil,
    screenedCount: Int = 0,
    isCancelled: (() throws -> Void)?
) throws -> IdentityDestination {
    var best: (index: Int, score: Double)?
    var runnerUp = -Double.infinity
    let comparisonFloor = threshold - max(0, margin)
    func check(_ index: Int) throws {
        let group = groups[index]
        if index.isMultiple(of: 128) { try isCancelled?() }
        guard group.core.count >= minimumCores, !group.photos.contains(sample.entry.photoId),
              !separationTags.contains(where: { group.separationTags.contains(-$0) }) else { return }
        let score = try group.minimumSimilarity(to: sample, threshold: comparisonFloor, isCancelled: isCancelled)
        guard score >= comparisonFloor else { return }
        if let current = best, current.score >= score {
            runnerUp = max(runnerUp, score)
        } else {
            runnerUp = best?.score ?? -.infinity
            best = (index, score)
        }
    }
    if let candidates {
        for index in candidates { try check(index) }
        for index in screenedCount..<groups.count { try check(index) }
    } else {
        for index in groups.indices { try check(index) }
    }
    guard let best, best.score >= threshold else { return .unknown }
    if best.score - runnerUp < margin { return .ambiguous }
    return .group(best.index)
}
