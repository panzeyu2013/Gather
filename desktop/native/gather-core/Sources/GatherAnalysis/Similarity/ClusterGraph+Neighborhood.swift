// desktop/native/gather-core/Sources/GatherAnalysis/Similarity/ClusterGraph+Neighborhood.swift
// 邻接枚举协议 + 位集 / 多档并集 / streaming 图。

import Foundation
import GatherProtocol

// MARK: - 邻接枚举协议

/// BFS 只依赖这三个操作；位集图与 streaming 图都实现它。
/// `forEachNeighbor` 必须按节点下标升序、不重复、不含自身，且不物化邻居数组。
public protocol NeighborhoodGraph: Sendable {
    var nodeCount: Int { get }
    func degree(of node: Int) -> Int
    func forEachNeighbor(of node: Int, _ body: (Int) -> Void)
}

/// 度为 0 或 n-1 时邻居集合已确定，三种图均无需查表。
@inline(__always)
private func emitTrivialNeighbors(_ node: Int, degree: Int, count: Int, _ body: (Int) -> Void) -> Bool {
    if degree == 0 { return true }
    guard degree == count - 1 else { return false }
    for other in 0..<count where other != node { body(other) }
    return true
}

// MARK: - 位集图

/// n <= defaultMaxBitsetEntries（默认 32,768）的默认实现：对称位集邻接 + 度数。
public struct HashNeighborhoodGraph: NeighborhoodGraph, Sendable {
    public let nodeCount: Int
    public let threshold: Int

    private let tier: MultiThresholdTierGraph
    public var degreeSequence: [Int] { tier.degrees }

    public init(table: HashGraphTable, threshold: Int, onProgress: ((Int, Int) -> Void)? = nil) {
        self.nodeCount = table.count
        self.threshold = threshold
        self.tier = MultiThresholdHashGraph(
            table: table, thresholds: [threshold], onProgress: onProgress
        ).tierGraph(at: 0)
    }

    public func degree(of node: Int) -> Int { tier.degree(of: node) }

    @inline(__always)
    public func forEachNeighbor(of node: Int, _ body: (Int) -> Void) {
        tier.forEachNeighbor(of: node, body)
    }

    /// 连通分量（升序成员、按首成员升序）。语义同 DegreeGatedBFS.components。
    public func components() -> [[Int]] {
        DegreeGatedBFS.components(of: self)
    }

    /// 度门控分组。语义同 DegreeGatedBFS.groups。
    public func groups(minGroupSize: Int) -> [[Int]] {
        DegreeGatedBFS.groups(of: self, minGroupSize: minGroupSize)
    }
}

// MARK: - 多档位并集位图

/// 一次距离扫描只构造最高非全连接档的位图。低档遍历时复核距离，完全图直接枚举。
/// 所有档位均按下标升序枚举，峰值内存与单档位图同阶。
public struct MultiThresholdHashGraph: Sendable {
    public let nodeCount: Int
    /// 升序去重后的档位（构造前提）。
    public let thresholds: [Int]

    private let table: HashGraphTable
    private let rowWords: Int
    private let unionRows: [UInt64]
    private let unionThreshold: Int?
    private let degreesByTier: [[Int]]

    public init(
        table: HashGraphTable,
        thresholds: [Int],
        onProgress: ((Int, Int) -> Void)? = nil
    ) {
        precondition(!thresholds.isEmpty, "多档位图至少需要一个阈值")
        precondition(
            zip(thresholds, thresholds.dropFirst()).allSatisfy { $0 < $1 },
            "thresholds 必须升序去重"
        )
        let count = table.count
        self.nodeCount = count
        self.thresholds = thresholds
        self.table = table
        // 空图与完全图按度数直接枚举。并集只覆盖需要实际比较的档位。
        unionThreshold = thresholds.last { (0..<table.pairDistanceUpperBound).contains($0) }
        let rowWords = unionThreshold == nil ? 0 : (count + 63) >> 6
        self.rowWords = rowWords

        var unionRows = [UInt64](repeating: 0, count: count * rowWords)
        self.degreesByTier = table.scanTiers(sorted: thresholds, onProgress: onProgress) { a, b in
            unionRows[a * rowWords + (b >> 6)] |= UInt64(1) << UInt64(b & 63)
            unionRows[b * rowWords + (a >> 6)] |= UInt64(1) << UInt64(a & 63)
        }
        self.unionRows = unionRows
    }

    /// 第 index 档的邻接视图（升序枚举并集行中距离 <= thresholds[index] 的位）。
    public func tierGraph(at index: Int) -> MultiThresholdTierGraph {
        precondition(index >= 0 && index < thresholds.count, "档位下标越界")
        return MultiThresholdTierGraph(
            nodeCount: nodeCount,
            threshold: thresholds[index],
            filter: thresholds[index] == unionThreshold ? nil : table,
            rowWords: rowWords,
            rows: unionRows,
            degrees: degreesByTier[index]
        )
    }

    /// 第 index 档的度门控分组（与单档位图语义一致）。
    public func groups(at index: Int, minGroupSize: Int) -> [[Int]] {
        DegreeGatedBFS.groups(of: tierGraph(at: index), minGroupSize: minGroupSize)
    }
}

/// 多档位并集图上的单档视图：邻接 = 并集行 ∩ 当前阈值（逐位二次核验）。
public struct MultiThresholdTierGraph: NeighborhoodGraph, Sendable {
    public let nodeCount: Int
    public let threshold: Int

    // 最高非全连接档即并集本身（含单档图），无需保留哈希表或逐边复核。
    fileprivate let filter: HashGraphTable?
    fileprivate let rowWords: Int
    fileprivate let rows: [UInt64]
    fileprivate let degrees: [Int]

    public func degree(of node: Int) -> Int { degrees[node] }

    @inline(__always)
    public func forEachNeighbor(of node: Int, _ body: (Int) -> Void) {
        var remaining = degrees[node]
        guard !emitTrivialNeighbors(node, degree: remaining, count: nodeCount, body) else { return }
        let base = node * rowWords
        for word in 0..<rowWords {
            var bits = rows[base + word]
            while bits != 0 {
                let other = (word << 6) + bits.trailingZeroBitCount
                bits &= bits - 1
                // 只计入当前档的邻居，找到最后一个后可跳过行末剩余的字。
                if let filter, filter.distance(node, other) > threshold { continue }
                body(other)
                remaining -= 1
                if remaining == 0 { return }
            }
        }
    }
}

// MARK: - Streaming 图

/// n > defaultMaxBitsetEntries 的省内存回退：只存 degrees，邻接按需扫描。
/// 额外空间 O(n)；一次邻接枚举 O(n) 次距离比较，整体 O(n^2) 时间。
/// degrees 必须由调用方按同一 threshold 预先算好（生产路径在度数预扫中顺带得到）。
///
/// 可选分量索引（components 非 nil）：邻接枚举只在节点所属连通分量内进行。
/// 等价性：阈值图的任一条边两端必在同一连通分量内，因此「分量内过滤」与「全表过滤」
/// 枚举的是同一个集合；分量成员按升序存储 ⇒ 枚举顺序（升序）也不变。
/// 收益：每组扩张的代价从 O(n) 降到 O(该分量大小)。
/// 稀疏图可以直接枚举已缓存的精确邻接行，避免在大连通分量中重新比较距离。
public struct StreamingNeighborhoodGraph: NeighborhoodGraph, Sendable {
    public let nodeCount: Int
    public let threshold: Int

    private let table: HashGraphTable
    private let degrees: [Int]
    private let adjacency: SparseHashAdjacency?
    /// 分量成员扁平表（每段升序）与段起点，仅 components 非 nil 时有内容。
    private let flatMembers: [Int]
    private let segmentStarts: [Int]
    private let segmentOf: [Int]

    public init(table: HashGraphTable, threshold: Int, degrees: [Int]) {
        self.init(table: table, threshold: threshold, degrees: degrees, components: nil)
    }

    /// - Parameter components: 阈值图的连通分量（componentsImpl / degreesAndComponents
    ///   的规范序输出，必须覆盖全部节点）。nil = 逐节点全表扫描（行为与历史实现一致）。
    init(
        table: HashGraphTable,
        threshold: Int,
        degrees: [Int],
        components: [[Int]]?,
        adjacency: SparseHashAdjacency? = nil
    ) {
        precondition(degrees.count == table.count, "degrees 数量必须与哈希表节点数一致")
        if let components {
            precondition(
                components.reduce(0) { $0 + $1.count } == table.count,
                "components 必须覆盖全部节点")
        }
        self.table = table
        self.nodeCount = table.count
        self.threshold = threshold
        self.degrees = degrees
        self.adjacency = adjacency
        if adjacency == nil, let components, !components.isEmpty {
            var flat: [Int] = []
            flat.reserveCapacity(table.count)
            var starts: [Int] = []
            starts.reserveCapacity(components.count + 1)
            var segmentOf = [Int](repeating: 0, count: table.count)
            starts.append(0)
            for (segment, members) in components.enumerated() {
                for member in members {
                    segmentOf[member] = segment
                    flat.append(member)
                }
                starts.append(flat.count)
            }
            self.flatMembers = flat
            self.segmentStarts = starts
            self.segmentOf = segmentOf
        } else {
            self.flatMembers = []
            self.segmentStarts = []
            self.segmentOf = []
        }
    }

    public func degree(of node: Int) -> Int { degrees[node] }

    @inline(__always)
    public func forEachNeighbor(of node: Int, _ body: (Int) -> Void) {
        var remaining = degrees[node]
        guard !emitTrivialNeighbors(node, degree: remaining, count: nodeCount, body) else { return }
        if let adjacency {
            adjacency.forEachNeighbor(of: node, threshold: threshold, body)
            return
        }
        if segmentStarts.isEmpty {
            for other in 0..<nodeCount where other != node {
                if table.distance(node, other) <= threshold {
                    body(other)
                    remaining -= 1
                    if remaining == 0 { return }
                }
            }
            return
        }
        let segment = segmentOf[node]
        let lower = segmentStarts[segment]
        let upper = segmentStarts[segment + 1]
        for index in lower..<upper {
            let other = flatMembers[index]
            if other != node, table.distance(node, other) <= threshold { body(other) }
        }
    }
}
