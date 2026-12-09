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

    private struct Random {
        private var state: UInt64

        init(seed: UInt64) { state = seed }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func int(_ bound: Int) -> Int { Int(next() % UInt64(max(1, bound))) }
    }

    private static func hex(_ value: UInt64) -> String {
        let raw = String(value, radix: 16)
        return String(repeating: "0", count: max(0, 16 - raw.count)) + raw
    }

    /// planted 簇：clusters 个中心，每簇 perCluster 个成员（中心上翻 1...6 位）。
    private static func plantedEntries(
        clusters: Int, perCluster: Int, seed: UInt64
    ) -> [HashEntry] {
        var random = Random(seed: seed)
        var centers: [UInt64] = []
        for _ in 0..<clusters { centers.append(random.next()) }
        var entries: [HashEntry] = []
        entries.reserveCapacity(clusters * perCluster)
        for index in 0..<(clusters * perCluster) {
            var value = centers[index % clusters]
            let flips = random.int(6) + 1
            for _ in 0..<flips { value ^= UInt64(1) << UInt64(random.int(64)) }
            entries.append(HashEntry(photoId: "p\(index)", hash: hex(value)))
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
            let fast = table.degreesAndComponents(threshold: item.threshold)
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
            let (degrees, components) = table.degreesAndComponents(threshold: 8)
            let unscoped = StreamingNeighborhoodGraph(
                table: table, threshold: 8, degrees: degrees)
            let scoped = StreamingNeighborhoodGraph(
                table: table, threshold: 8, degrees: degrees, components: components)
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
