// desktop/native/gather-core/Sources/GatherAnalysis/Similarity/ClusterGraph+Pipeline.swift

import Foundation
import GatherProtocol

/// Cut 5：单趟聚类（一次 HashNeighborhoodGraph / 多档并集行 + BFS）。
///
/// - 结果：DegreeGatedBFS.groups 的 wave 组内序（golden 锁定）；
/// - 状态：canonicalGroups() 的规范序（与 ClusterState 落库口径一致）；
/// - 趟数：旧路径对同一批输入做两次 O(n²) 邻接构建（clusterByHash + buildState），
///   本实现只做一次——result 与 state 同源。
///
/// 超过 defaultMaxBitsetEntries 时切换到 streaming 图。按档累计度数和并查集，
/// 优先复用稀疏邻接，超出边数上限时在各连通分量内枚举邻接。
///
/// global = 阈值图分量 + 度门控分组；sequential = 相邻条目连续段（无图、无 state）。
public enum ClusterGraphPipeline {
    /// 位集上限（原 ClusterEngine.defaultMaxBitsetEntries，5b-2a 迁入）。
    /// n <= 该值时用对称位集邻接；超过则用 StreamingNeighborhoodGraph。
    public static let defaultMaxBitsetEntries = 32_768

    /// 单档位全量：一次图构建同时产出 ClusterResult 与 ClusterState。
    /// - Parameter maxBitsetEntries: 位集上限注入（默认 32,768；0/负数强制 streaming）。
    public static func run(
        entries: [HashEntry],
        threshold: Int,
        minGroupSize: Int,
        maxBitsetEntries: Int = defaultMaxBitsetEntries,
        onProgress: ((Int, Int) -> Void)? = nil
    ) throws -> ClusterGraphOutcome {
        let ids = entries.map { entry in entry.photoId }
        let table = try HashGraphTable(hashes: entries.map { entry in entry.hash })
        var workspace = ClusterWorkspace(nodeCount: entries.count)

        if !entries.isEmpty, threshold >= table.pairDistanceUpperBound {
            let component = Array(entries.indices)
            workspace.setComponents([component])
            if entries.count >= minGroupSize { workspace.setGroups([component]) }
            onProgress?(entries.count, entries.count)
        } else if threshold == 0, table.width == 8 {
            let components = table.identicalComponents()
            workspace.setComponents(components)
            workspace.setGroups(components.filter { $0.count >= minGroupSize })
            if !entries.isEmpty { onProgress?(entries.count, entries.count) }
        } else if entries.count <= maxBitsetEntries {
            let graph = HashNeighborhoodGraph(
                table: table, threshold: threshold, onProgress: onProgress)
            _ = DegreeGatedBFS.components(of: graph, into: &workspace)
            _ = DegreeGatedBFS.groups(
                of: graph, minGroupSize: minGroupSize, into: &workspace)
        } else {
            // streaming：一趟同时得到度数 + 连通分量（并查集），随后把分组阶段的邻接
            // 枚举限定在节点所属分量内。任一条边两端必同分量 ⇒ 枚举集合与升序都不变，
            // 但代价从每组 O(n^2) 降到 Σ(分量大小^2)。原实现为度数、分量、分组各扫一趟。
            let summaries = table.streamingSummaries(
                thresholds: [threshold], onProgress: onProgress)
            let summary = summaries.tiers[0]
            let components = summary.components
            workspace.setComponents(components)
            let graph = StreamingNeighborhoodGraph(
                table: table, threshold: threshold, degrees: summary.degrees,
                components: components, adjacency: summaries.adjacency)
            _ = DegreeGatedBFS.groups(
                of: graph, minGroupSize: minGroupSize, into: &workspace)
        }

        return ClusterGraphOutcome(
            result: result(from: workspace, ids: ids),
            state: state(from: workspace, entries: entries, ids: ids),
            usedStreaming: entries.count > maxBitsetEntries
        )
    }

    /// 多档位全量共用精确邻接枚举。位集档存储最高档并集位图；streaming 档
    /// 优先共用稀疏邻接，按档分组。返回值保留输入档位顺序和重复项。
    /// - Parameter maxBitsetEntries: 位集上限注入（默认 32,768；0/负数强制 streaming）。
    public static func runTiers(
        entries: [HashEntry],
        thresholds: [Int],
        minGroupSize: Int,
        maxBitsetEntries: Int = defaultMaxBitsetEntries,
        onProgress: ((Int, Int) -> Void)? = nil
    ) throws -> [ClusterResult] {
        guard !thresholds.isEmpty else { return [] }
        guard !entries.isEmpty else {
            return thresholds.map { _ in ClusterResult(groups: [], ungrouped: []) }
        }

        let ids = entries.map { entry in entry.photoId }
        let table = try HashGraphTable(hashes: entries.map { entry in entry.hash })
        let unique = Set(thresholds).sorted()
        let nonnegative = unique.drop { $0 < 0 }
        var unresolved = Array(nonnegative.prefix { $0 < table.pairDistanceUpperBound })
        var byThreshold: [Int: ClusterResult] = [:]
        if nonnegative.startIndex > 0 {
            let isolated = minGroupSize <= 1
                ? ClusterResult(groups: ids.map { [$0] }, ungrouped: [])
                : ClusterResult(groups: [], ungrouped: ids)
            for tier in unique[..<nonnegative.startIndex] { byThreshold[tier] = isolated }
        }
        if unresolved.count < nonnegative.count {
            let complete = ids.count >= minGroupSize
                ? ClusterResult(groups: [ids], ungrouped: [])
                : ClusterResult(groups: [], ungrouped: ids)
            for tier in nonnegative.dropFirst(unresolved.count) { byThreshold[tier] = complete }
        }

        if unresolved.last == 0, table.width == 8 {
            unresolved.removeLast()
            byThreshold[0] = result(from: table.identicalComponents().filter { $0.count >= minGroupSize }, ids: ids)
        }
        if unresolved.isEmpty {
            onProgress?(entries.count, entries.count)
        } else if entries.count <= maxBitsetEntries {
            let graph = MultiThresholdHashGraph(
                table: table, thresholds: unresolved, onProgress: onProgress)
            for (index, tier) in unresolved.enumerated() {
                let groups = DegreeGatedBFS.groups(
                    of: graph.tierGraph(at: index), minGroupSize: minGroupSize)
                byThreshold[tier] = result(from: groups, ids: ids)
            }
        } else {
            // A normal precompute has up to four tiers. Bound working memory
            // for callers supplying a larger threshold list.
            let batchSize = 4
            let batchCount = (unresolved.count + batchSize - 1) / batchSize
            for start in stride(from: 0, to: unresolved.count, by: batchSize) {
                let batch = Array(unresolved[start..<min(start + batchSize, unresolved.count)])
                let summaries = table.streamingSummaries(thresholds: batch) { done, total in
                    // 各批各扫描一遍，保持进度分母为输入条数。
                    onProgress?((start / batchSize * total + done) / batchCount, total)
                }
                for (tier, summary) in zip(batch, summaries.tiers) {
                    let graph = StreamingNeighborhoodGraph(
                        table: table, threshold: tier,
                        degrees: summary.degrees,
                        components: summaries.adjacency == nil ? summary.components : nil,
                        adjacency: summaries.adjacency)
                    let groups = DegreeGatedBFS.groups(of: graph, minGroupSize: minGroupSize)
                    byThreshold[tier] = result(from: groups, ids: ids)
                }
            }
        }

        return thresholds.map { tier in byThreshold[tier]! }
    }

    // MARK: - sequential 模式（相邻条目连续段，无图）

    /// sequential 全量：相邻条目距离 <= threshold 的连续段（原 clusterSequentially）。
    /// 无图、无增量状态（调用方据 state == nil 清空 state）。
    public static func runSequential(
        entries: [HashEntry],
        threshold: Int,
        minGroupSize: Int,
        onProgress: ((Int, Int) -> Void)? = nil
    ) throws -> ClusterResult {
        guard !entries.isEmpty else { return ClusterResult(groups: [], ungrouped: []) }
        let table = try HashGraphTable(hashes: entries.map { entry in entry.hash })
        return sequentialResult(
            ids: entries.map { entry in entry.photoId },
            table: table,
            threshold: threshold,
            minGroupSize: minGroupSize,
            onProgress: onProgress
        )
    }

    /// sequential 多档：每档一趟相邻段扫描，返回值与 thresholds 同序。
    public static func runSequentialTiers(
        entries: [HashEntry],
        thresholds: [Int],
        minGroupSize: Int,
        onProgress: ((Int, Int) -> Void)? = nil
    ) throws -> [ClusterResult] {
        guard !thresholds.isEmpty else { return [] }
        guard !entries.isEmpty else {
            return thresholds.map { _ in ClusterResult(groups: [], ungrouped: []) }
        }
        let ids = entries.map { entry in entry.photoId }
        let table = try HashGraphTable(hashes: entries.map { entry in entry.hash })
        let total = thresholds.count * entries.count
        var completed = 0
        return thresholds.map { threshold in
            let result = sequentialResult(
                ids: ids, table: table, threshold: threshold, minGroupSize: minGroupSize
            ) { current, _ in
                onProgress?(min(completed + current, total), total)
            }
            completed += entries.count
            return result
        }
    }

    // MARK: - 模式分发（服务侧统一注入点）

    /// global -> run（单趟图，result + state）；sequential -> runSequential（state = nil）。
    /// DuplicateService / AppComposition 的默认 provider 与 SimilarityService 的
    /// clusterProvider 都只调这一个入口，避免两处各写一份 switch。
    public static func run(
        entries: [HashEntry],
        threshold: Int,
        minGroupSize: Int,
        mode: HashGroupingMode,
        maxBitsetEntries: Int = defaultMaxBitsetEntries,
        onProgress: ((Int, Int) -> Void)? = nil
    ) throws -> ClusterGraphOutcome {
        switch mode {
        case .global:
            return try run(
                entries: entries, threshold: threshold,
                minGroupSize: minGroupSize, maxBitsetEntries: maxBitsetEntries,
                onProgress: onProgress)
        case .sequential:
            return ClusterGraphOutcome(
                result: try runSequential(
                    entries: entries, threshold: threshold,
                    minGroupSize: minGroupSize, onProgress: onProgress),
                state: nil,
                usedStreaming: false
            )
        }
    }

    /// 多档模式分发：global -> runTiers（多档并集行），sequential -> runSequentialTiers。
    public static func runTiers(
        entries: [HashEntry],
        thresholds: [Int],
        minGroupSize: Int,
        mode: HashGroupingMode,
        maxBitsetEntries: Int = defaultMaxBitsetEntries,
        onProgress: ((Int, Int) -> Void)? = nil
    ) throws -> [ClusterResult] {
        switch mode {
        case .global:
            return try runTiers(
                entries: entries, thresholds: thresholds,
                minGroupSize: minGroupSize, maxBitsetEntries: maxBitsetEntries,
                onProgress: onProgress)
        case .sequential:
            return try runSequentialTiers(
                entries: entries, thresholds: thresholds,
                minGroupSize: minGroupSize, onProgress: onProgress)
        }
    }

    /// 相邻段扫描（全仓唯一实现；进度每 1024 条 + 结束时上报，与旧 sequential 一致）。
    private static func sequentialResult(
        ids: [String],
        table: HashGraphTable,
        threshold: Int,
        minGroupSize: Int,
        onProgress: ((Int, Int) -> Void)? = nil
    ) -> ClusterResult {
        var groups: [[String]] = []
        var ungrouped: [String] = []
        var run: [String] = [ids[0]]

        func flush() {
            if run.count >= minGroupSize { groups.append(run) }
            else { ungrouped.append(contentsOf: run) }
        }

        for index in 1..<ids.count {
            if index % 1024 == 0 { onProgress?(index, ids.count) }
            if table.distance(index - 1, index) <= threshold {
                run.append(ids[index])
            } else {
                flush()
                run = [ids[index]]
            }
        }
        flush()
        onProgress?(ids.count, ids.count)
        return ClusterResult(groups: groups, ungrouped: ungrouped)
    }

    // MARK: 映射

    private static func result(from workspace: ClusterWorkspace, ids: [String]) -> ClusterResult {
        if workspace.groups.isEmpty { return ClusterResult(groups: [], ungrouped: ids) }
        return ClusterResult(
            groups: workspace.groupIDs(ids),
            ungrouped: workspace.ungroupedNodes.map { node in ids[node] }
        )
    }

    private static func result(from groups: [[Int]], ids: [String]) -> ClusterResult {
        var workspace = ClusterWorkspace(nodeCount: ids.count)
        workspace.setGroups(groups)
        return result(from: workspace, ids: ids)
    }

    private static func state(from workspace: ClusterWorkspace, entries: [HashEntry], ids: [String]) -> ClusterState {
        var hashes: [String: String] = [:]
        hashes.reserveCapacity(entries.count)
        for entry in entries { hashes[entry.photoId] = entry.hash }
        return ClusterState(
            components: workspace.componentIDs(ids),
            groups: workspace.canonicalGroups().map { group in group.map { node in ids[node] } },
            hashes: hashes
        )
    }
}
