// desktop/native/gather-core/Tests/GatherCoreTests/Similarity/StreamingClusteringEquivalenceTests.swift
// 回归：streaming 聚类快路径（一趟并查集出度数+分量、分组只在分量内枚举）与历史路径
// 逐位等价。三类锚点：
//   ① degreesAndComponents vs「度数预扫 + BFS 分量」；
//   ② 分量限定图 vs 全表扫描图（分量 / 多种 minGroupSize 的分组）；
//   ③ ClusterGraphPipeline 强制 streaming vs 位集：result 与 state 同源同值；
//   ④ 退化阈值（< 0 空图、>= maxDistance 完全图）两条路径一致。
import Foundation
import Testing
@testable import GatherAnalysis
import GatherProtocol

@Suite("streaming 聚类快路径等价性")
struct StreamingClusteringEquivalenceTests {
    // MARK: - 确定性数据

    /// planted 簇：clusters 个中心，每簇 perCluster 个成员（中心上翻 1...6 位）。
    private static func plantedEntries(
        clusters: Int, perCluster: Int, seed: UInt64
    ) -> [HashEntry] {
        var random = ClusterGraphRandom(seed: seed)
        var centers: [UInt64] = []
        for _ in 0..<clusters { centers.append(random.next()) }
        var entries: [HashEntry] = []
        entries.reserveCapacity(clusters * perCluster)
        for index in 0..<(clusters * perCluster) {
            var value = centers[index % clusters]
            let flips = random.int(6) + 1
            for _ in 0..<flips { value ^= UInt64(1) << UInt64(random.int(64)) }
            entries.append(HashEntry(photoId: "p\(index)", hash: graphHex(value)))
        }
        return entries
    }

    // MARK: - ① 度数 + 分量

    @Test("degreesAndComponents 与「度数预扫 + BFS 分量」逐位相同")
    func degreesAndComponentsMatchLegacyPass() throws {
        let cases: [(clusters: Int, perCluster: Int, seed: UInt64, threshold: Int)] = [
            (5, 40, 0xA11CE, 8),
            (3, 90, 0xB0B, 4),
            (8, 25, 0xC0FFEE, 12),
            (4, 30, 0xD00D, -1),   // 空图退化档
            (4, 30, 0xD00E, 64),   // 完全图退化档（>= maxDistance）
        ]
        for item in cases {
            let entries = Self.plantedEntries(
                clusters: item.clusters, perCluster: item.perCluster, seed: item.seed)
            let table = try HashGraphTable(hashes: entries.map { $0.hash })
            let legacyDegrees = table.degreesByTier(thresholds: [item.threshold])[0]
            let legacyComponents = DegreeGatedBFS.components(
                of: StreamingNeighborhoodGraph(
                    table: table, threshold: item.threshold, degrees: legacyDegrees))
            let fast = table.streamingSummaries(thresholds: [item.threshold]).tiers[0]
            #expect(fast.degrees == legacyDegrees, "degrees 不一致 threshold=\(item.threshold)")
            #expect(
                fast.components == legacyComponents,
                "components 不一致 threshold=\(item.threshold)")
        }
    }

    // MARK: - ② 分量限定图

    @Test("分量限定图与全表扫描图的分量 / 分组逐位相同")
    func scopedGraphMatchesUnscopedGraph() throws {
        for seed in [UInt64(0x1), 0x2, 0x3] {
            let entries = Self.plantedEntries(clusters: 6, perCluster: 30, seed: seed)
            let table = try HashGraphTable(hashes: entries.map { $0.hash })
            let tier = table.streamingSummaries(thresholds: [8]).tiers[0]
            let unscoped = StreamingNeighborhoodGraph(
                table: table, threshold: 8, degrees: tier.degrees)
            let scoped = StreamingNeighborhoodGraph(
                table: table, threshold: 8, degrees: tier.degrees, components: tier.components)
            #expect(
                DegreeGatedBFS.components(of: scoped) == DegreeGatedBFS.components(of: unscoped),
                "分量不一致 seed=\(seed)")
            for minGroupSize in [1, 3, 10] {
                #expect(
                    DegreeGatedBFS.groups(of: scoped, minGroupSize: minGroupSize)
                        == DegreeGatedBFS.groups(of: unscoped, minGroupSize: minGroupSize),
                    "分组不一致 seed=\(seed) minGroupSize=\(minGroupSize)")
            }
        }
    }

    // MARK: - ③ Pipeline 两条路径

    @Test("Pipeline 强制 streaming 与位集：result 与 state 逐位相同（1,000 节点）")
    func pipelineStreamingMatchesBitset() throws {
        // 1,000 节点 = 10 个 100 人分量：位集路径是独立实现（显式邻接位图），
        // 与 streaming 的「并查集 + 分量内枚举」互为参照。
        let entries = Self.plantedEntries(clusters: 10, perCluster: 100, seed: 0xFEED)
        let bitset = try ClusterGraphPipeline.run(
            entries: entries, threshold: 8, minGroupSize: 3, maxBitsetEntries: 1 << 20)
        let streaming = try ClusterGraphPipeline.run(
            entries: entries, threshold: 8, minGroupSize: 3, maxBitsetEntries: 0)
        #expect(bitset.usedStreaming == false)
        #expect(streaming.usedStreaming == true)
        #expect(bitset.result == streaming.result)
        #expect(bitset.state == streaming.state)
    }

    // MARK: - ③b 多档位

    @Test("runTiers 与「逐档 run」结果逐位相同（streaming 与位集两条路径）")
    func tiersMatchPerTierRuns() throws {
        let entries = Self.plantedEntries(clusters: 5, perCluster: 24, seed: 0xCAFE)
        let tiers = [4, 8, 12, 16]
        for limit in [0, 1 << 20] {
            let perTier = try tiers.map { tier in
                try ClusterGraphPipeline.run(
                    entries: entries, threshold: tier,
                    minGroupSize: 3, maxBitsetEntries: limit).result
            }
            let shared = try ClusterGraphPipeline.runTiers(
                entries: entries, thresholds: tiers,
                minGroupSize: 3, maxBitsetEntries: limit)
            #expect(perTier == shared, "多档不一致 maxBitsetEntries=\(limit)")
        }
    }

    @Test("streaming 多档共享距离扫描保留输入顺序、重复档和边界阈值")
    func streamingTiersPreserveOrderAndBoundaries() throws {
        let entries = Self.plantedEntries(clusters: 5, perCluster: 24, seed: 0xCAFE)
        let tiers = [64, 12, 12, 0, 6, -1, 2, 30, 3, -4, -3, -2]
        var progress: [Int] = []
        let shared = try ClusterGraphPipeline.runTiers(
            entries: entries, thresholds: tiers, minGroupSize: 3, maxBitsetEntries: 0
        ) { done, total in
            #expect(total == entries.count)
            progress.append(done)
        }
        #expect(progress == [entries.count / 2, entries.count])
        let separate = try tiers.map { tier in
            try ClusterGraphPipeline.run(
                entries: entries, threshold: tier, minGroupSize: 3).result
        }
        #expect(shared == separate)
    }

    @Test("混合全连通档与常规档保留阈值边界和输入顺序")
    func completeTiersMatchExplicitEdges() throws {
        let entries = [
            HashEntry(photoId: "z", hash: "F"),
            HashEntry(photoId: "a", hash: "000d"),
            HashEntry(photoId: "m", hash: "c"),
        ]
        let ids = entries.map(\.photoId)
        let tiers = [2, -1, 1, 0, 2]
        let table = try HashGraphTable(hashes: entries.map(\.hash))
        for minimum in [1, 2, 4] {
            let expected = tiers.map { tier in
                let graph = HashNeighborhoodGraph(table: table, threshold: tier)
                let groups = graph.groups(minGroupSize: minimum).map { $0.map { ids[$0] } }
                let grouped = Set(groups.flatMap { $0 })
                return ClusterResult(groups: groups, ungrouped: ids.filter { !grouped.contains($0) })
            }
            for limit in [0, 100] {
                let actual = try ClusterGraphPipeline.runTiers(
                    entries: entries, thresholds: tiers, minGroupSize: minimum, maxBitsetEntries: limit)
                #expect(actual == expected)
                let full = try ClusterGraphPipeline.run(
                    entries: entries, threshold: 2, minGroupSize: minimum, maxBitsetEntries: limit)
                #expect(full.result == expected[0])
                #expect(full.state?.components == [ids])
                #expect(full.usedStreaming == (limit == 0))
            }
        }
    }

    @Test("多个父节点逆序发现同一波成员，提前收齐时仍按下标去重排序")
    func sharedFrontierFinishesInOrder() throws {
        let entries = [0, 6, 3, 1, 2, 4].enumerated().map {
            HashEntry(photoId: String($0.offset), hash: String($0.element))
        }
        for limit in [0, 6] {
            let outcome = try ClusterGraphPipeline.run(
                entries: entries, threshold: 1, minGroupSize: 3, maxBitsetEntries: limit)
            #expect(outcome.result.groups == [["0", "3", "4", "5", "1", "2"]])
            #expect(outcome.state?.groups == [entries.map(\.photoId)])
        }
    }

    @Test("稀疏邻接多档与位集的分组和单档落库分量一致")
    func sparseTiersAndStateMatchBitset() throws {
        let entries = Self.plantedEntries(clusters: 512, perCluster: 8, seed: 0xA55A)
        let tiers = [4, 0, 2, -1, 4]
        let shared = try ClusterGraphPipeline.runTiers(
            entries: entries, thresholds: tiers, minGroupSize: 3, maxBitsetEntries: 0)
        let bitset = try ClusterGraphPipeline.runTiers(
            entries: entries, thresholds: tiers, minGroupSize: 3)
        #expect(shared == bitset)
        let streamed = try ClusterGraphPipeline.run(
            entries: entries, threshold: 4, minGroupSize: 3, maxBitsetEntries: 0)
        let reference = try ClusterGraphPipeline.run(entries: entries, threshold: 4, minGroupSize: 3)
        #expect(streamed.state == reference.state)
        #expect(streamed.result == shared[0])
    }

    @Test("分块候选枚举与逐对汉明距离完全一致")
    func hammingBucketEdgesMatchBruteForce() throws {
        var random = ClusterGraphRandom(seed: 0xFA7E)
        var words = (0..<4_096).map { _ in random.next() }
        let boundaryDistances = [[1, 1, 1, 1], [2, 0, 1, 1], [2, 1, 0, 1], [2, 1, 1, 0]]
        for (index, distances) in boundaryDistances.enumerated() {
            var mask: UInt64 = 0
            for (block, distance) in distances.enumerated() {
                mask |= ((UInt64(1) << distance) - 1) << (16 * block)
            }
            words[2 * index + 1] = words[2 * index] ^ mask
        }
        words[8] = words[9]
        let index = try #require(HammingBucketIndex(words: words, threshold: 4))
        var actual = Set<Int>()
        var unique = true
        index.forEachEdge(onProgress: nil) { first, second, _ in
            if !actual.insert(first * words.count + second).inserted { unique = false }
        }

        var expected = Set<Int>()
        for first in words.indices {
            for second in (first + 1)..<words.count {
                if (words[first] ^ words[second]).nonzeroBitCount <= 4 {
                    expected.insert(first * words.count + second)
                }
            }
        }
        #expect(unique)
        #expect(actual == expected)
        #expect(expected.count >= 5)
    }

    @Test("采样遗漏局部密集桶时逐行回退仍只列出每条边一次")
    func hammingBucketCrowdedRowFallback() throws {
        var random = ClusterGraphRandom(seed: 0xB0D6E7)
        var words = (0..<4_096).map { _ in random.next() }
        // The index samples every 64th row. Keep those rows unchanged and
        // make a dense cluster between them, larger than the per-row budget.
        let crowded = (1..<550).filter { !$0.isMultiple(of: 64) }
        for row in crowded { words[row] = 0 }
        let index = try #require(HammingBucketIndex(words: words, threshold: 0))
        var actual = Set<Int>()
        var duplicates = false
        index.forEachEdge(onProgress: nil) { first, second, _ in
            if !actual.insert(first * words.count + second).inserted { duplicates = true }
        }
        let expected = Set(crowded.enumerated().flatMap { offset, first in
            crowded.dropFirst(offset + 1).map { first * words.count + $0 }
        })
        #expect(!duplicates)
        #expect(actual == expected)
        #expect(HammingBucketIndex(
            words: [UInt64](repeating: 0, count: words.count), threshold: 0) == nil)
    }

    @Test("稀疏邻接按节点升序过滤各档距离")
    func sparseAdjacencySortsNodesAndRetainsDistances() throws {
        let table = try HashGraphTable(hashes: [String](repeating: "0", count: 4_096))
        var builder = try #require(SparseHashAdjacency.Builder(table: table))
        let edges = [(1, 4, 3), (0, 4, 7), (0, 2, 4), (2, 4, 6), (0, 1, 13)]
        var degrees = [Int](repeating: 0, count: table.count)
        for (first, second, distance) in edges {
            let appended = builder.append(first, second, distance: distance)
            #expect(appended)
            degrees[first] += 1
            degrees[second] += 1
        }
        let adjacency = builder.build(degrees: degrees)
        for node in 0..<6 {
            for tier in [0, 4, 7, 13] {
                var actual: [Int] = []
                adjacency.forEachNeighbor(of: node, threshold: tier) { actual.append($0) }
                let expected: [Int] = edges.compactMap { first, second, distance in
                    guard distance <= tier else { return nil }
                    if first == node { return second }
                    if second == node { return first }
                    return nil
                }
                #expect(actual == expected.sorted())
            }
        }
    }

    // MARK: - ③c 多档并集图的度数

    @Test("并集多档位每档度数 = 逐档位集图的度数序列")
    func multiTierDegreesMatchSingleTier() throws {
        let entries = Self.plantedEntries(clusters: 5, perCluster: 40, seed: 0x1234)
        let table = try HashGraphTable(hashes: entries.map { $0.hash })
        let tiers = [4, 8, 12]
        let multi = MultiThresholdHashGraph(table: table, thresholds: tiers)
        for (index, tier) in tiers.enumerated() {
            let single = HashNeighborhoodGraph(table: table, threshold: tier)
            let multiDegrees = (0..<entries.count).map { multi.tierGraph(at: index).degree(of: $0) }
            #expect(multiDegrees == single.degreeSequence, "度数不一致 tier=\(tier)")
        }
    }

    // MARK: - ④ 退化阈值

    @Test("退化阈值（空图 / 完全图）两条路径一致")
    func degenerateThresholdsMatch() throws {
        let entries = Self.plantedEntries(clusters: 4, perCluster: 12, seed: 0xBEEF)
        for threshold in [-1, 64] {
            let bitset = try ClusterGraphPipeline.run(
                entries: entries, threshold: threshold, minGroupSize: 3, maxBitsetEntries: 1 << 20)
            let streaming = try ClusterGraphPipeline.run(
                entries: entries, threshold: threshold, minGroupSize: 3, maxBitsetEntries: 0)
            #expect(bitset.result == streaming.result, "result 不一致 threshold=\(threshold)")
            #expect(bitset.state == streaming.state, "state 不一致 threshold=\(threshold)")
        }
    }
}
