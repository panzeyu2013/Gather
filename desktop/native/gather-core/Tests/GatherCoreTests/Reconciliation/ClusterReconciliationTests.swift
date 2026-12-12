// desktop/native/gather-core/Tests/GatherCoreTests/Reconciliation/ClusterReconciliationTests.swift
// dHash 聚类对账测试（Phase 1 任务 1.5「对账测试框架」第二批）。
// fixture 是冻结的 TS 参照（seed 固定、随仓库入库的静态 golden；生成器已随旧栈
// 删除）。共享只读解码结果，变更 golden 必须人工签核并在评审里给依据。

import Foundation
import Testing
@testable import GatherAnalysis

struct ClusterGraphFixture: Decodable {
    static let loaded = Result {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/cluster-fixtures.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    let seed: Int
    let cases: [Case]
    let multiCases: [MultiCase]

    struct Case: Decodable {
        let name: String
        let mode: String
        let threshold: Int
        let minGroupSize: Int
        let entries: [Entry]
        let expected: Expected
    }

    struct MultiCase: Decodable {
        let name: String
        let mode: String
        let thresholds: [Int]
        let minGroupSize: Int
        let entries: [Entry]
        let expected: [Expected]
    }

    struct Entry: Decodable {
        let photoId: String
        let hash: String
        var value: HashEntry { HashEntry(photoId: photoId, hash: hash) }
    }

    struct Expected: Decodable {
        let groups: [[String]]
        let ungrouped: [String]
    }
}

struct ClusterReconciliationTests {
    private static func mode(from raw: String) -> HashGroupingMode {
        raw == "sequential" ? .sequential : .global
    }

    // 单阈值：golden fixture（cluster-fixtures.json）逐组/逐成员/组序逐位一致。
    @Test func pipelineMatchesFixture() throws {
        let fixture = try ClusterGraphFixture.loaded.get()
        #expect(fixture.seed == 20260809)
        #expect(fixture.cases.count == 17)
        #expect(fixture.cases.filter { $0.mode == "global" }.count == 15)
        for c in fixture.cases {
            let result = try ClusterGraphPipeline.run(
                entries: c.entries.map(\.value),
                threshold: c.threshold,
                minGroupSize: c.minGroupSize,
                mode: Self.mode(from: c.mode)).result
            #expect(result.groups == c.expected.groups, "case \(c.name): groups")
            #expect(result.ungrouped == c.expected.ungrouped, "case \(c.name): ungrouped")
        }
    }

    // 多阈值：每层结果与 fixture 期望一致（global 走多档并集行）。
    @Test func pipelineTiersMatchesFixture() throws {
        let fixture = try ClusterGraphFixture.loaded.get()
        for c in fixture.multiCases {
            let results = try ClusterGraphPipeline.runTiers(
                entries: c.entries.map(\.value),
                thresholds: c.thresholds,
                minGroupSize: c.minGroupSize,
                mode: Self.mode(from: c.mode))
            #expect(results.count == c.expected.count, "case \(c.name): 层数")
            for (index, tier) in c.expected.enumerated() {
                #expect(results[index].groups == tier.groups, "case \(c.name) tier \(index): groups")
                #expect(results[index].ungrouped == tier.ungrouped, "case \(c.name) tier \(index): ungrouped")
            }
        }
    }

    // 超大规模回退（streaming 图，n > defaultMaxBitsetEntries 时启用）与位集图
    // 在同一阈值下必须给出相同分量与分组：用完整度数序列构造 streaming 图，
    // 逐组（含组序/组内序）比对。原用例比的是 recomputedBfs（已删）。
    @Test func streamingPathAgreesWithBitsetPath() throws {
        let fixture = try ClusterGraphFixture.loaded.get()
        for c in fixture.cases where c.mode == "global" {
            let table = try HashGraphTable(hashes: c.entries.map(\.hash))
            let full = HashNeighborhoodGraph(table: table, threshold: c.threshold)
            let streaming = StreamingNeighborhoodGraph(
                table: table, threshold: c.threshold, degrees: full.degreeSequence)
            #expect(
                DegreeGatedBFS.components(of: streaming) == DegreeGatedBFS.components(of: full),
                "case \(c.name): streaming 与位集分量不一致")
            #expect(
                DegreeGatedBFS.groups(of: streaming, minGroupSize: c.minGroupSize)
                    == DegreeGatedBFS.groups(of: full, minGroupSize: c.minGroupSize),
                "case \(c.name): streaming 与位集分组不一致")
        }
    }
}
