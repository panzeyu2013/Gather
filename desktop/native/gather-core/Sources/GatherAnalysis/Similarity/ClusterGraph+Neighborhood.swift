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

    private let rowWords: Int
    private let rows: [UInt64]
    private let degrees: [Int]

    /// 节点度数序列（升序下标）。供 StreamingNeighborhoodGraph 的调用方复用，
    /// 避免为同一批输入再做一趟 O(n^2) 的度数预扫。
    public var degreeSequence: [Int] { degrees }

    /// - Parameter onProgress: 逐行扫描进度（当前行 / 总行数）；仅用于 UI/诊断，
    ///   不影响分组结果。5b-1 起由 SimilarityService 的聚类相位直接透传。
    public init(
        table: HashGraphTable,
        threshold: Int,
        onProgress: ((Int, Int) -> Void)? = nil
    ) {
        let count = table.count
        self.nodeCount = count
        self.threshold = threshold
        guard (0..<table.maxDistance).contains(threshold) else {
            // 空图和完全图按度数直接枚举，不分配 O(n²) 位图。
            self.rowWords = 0
            self.rows = []
            self.degrees = [Int](repeating: threshold < 0 ? 0 : count - 1, count: count)
            if count > 0, threshold >= 0 { onProgress?(count, count) }
            return
        }
        let rowWords = (count + 63) >> 6
        self.rowWords = rowWords
        var rows = [UInt64](repeating: 0, count: count * rowWords)
        var degrees = [Int](repeating: 0, count: count)
        if table.width == 8, threshold > 0 {
            // dHash 热路径保留直接内循环，避免逐对调用距离闭包。
            let step = max(512, Int(Double(count) * 0.02))
            for a in 0..<count {
                if (a + 1) % step == 0 || a + 1 == count { onProgress?(a + 1, count) }
                let rowBase = a * rowWords
                for b in (a + 1)..<count {
                    guard table.distance8(a, b) <= threshold else { continue }
                    rows[rowBase + (b >> 6)] |= UInt64(1) << UInt64(b & 63)
                    rows[b * rowWords + (a >> 6)] |= UInt64(1) << UInt64(a & 63)
                    degrees[a] += 1
                    degrees[b] += 1
                }
            }
        } else {
            table.forEachEdge(upTo: threshold, onProgress: onProgress) { a, b, _ in
                rows[a * rowWords + (b >> 6)] |= UInt64(1) << UInt64(b & 63)
                rows[b * rowWords + (a >> 6)] |= UInt64(1) << UInt64(a & 63)
                degrees[a] += 1
                degrees[b] += 1
            }
        }
        self.rows = rows
        self.degrees = degrees
    }

    public func degree(of node: Int) -> Int { degrees[node] }

    @inline(__always)
    public func forEachNeighbor(of node: Int, _ body: (Int) -> Void) {
        guard !emitTrivialNeighbors(node, degree: degrees[node], count: nodeCount, body) else { return }
        let base = node * rowWords
        for word in 0..<rowWords {
            var bits = rows[base + word]
            while bits != 0 {
                body((word << 6) + bits.trailingZeroBitCount)
                bits &= bits - 1
            }
        }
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
        let needsRows = thresholds.contains { (0..<table.maxDistance).contains($0) }
        let rowWords = needsRows ? (count + 63) >> 6 : 0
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
            table: table,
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

    private let table: HashGraphTable
    private let rowWords: Int
    private let rows: [UInt64]
    private let degrees: [Int]

    init(
        nodeCount: Int,
        threshold: Int,
        table: HashGraphTable,
        rowWords: Int,
        rows: [UInt64],
        degrees: [Int]
    ) {
        self.nodeCount = nodeCount
        self.threshold = threshold
        self.table = table
        self.rowWords = rowWords
        self.rows = rows
        self.degrees = degrees
    }

    public func degree(of node: Int) -> Int { degrees[node] }

    @inline(__always)
    public func forEachNeighbor(of node: Int, _ body: (Int) -> Void) {
        guard !emitTrivialNeighbors(node, degree: degrees[node], count: nodeCount, body) else { return }
        let base = node * rowWords
        for word in 0..<rowWords {
            var bits = rows[base + word]
            while bits != 0 {
                let other = (word << 6) + bits.trailingZeroBitCount
                if table.distance(node, other) <= threshold {
                    body(other)
                }
                bits &= bits - 1
            }
        }
    }
}

// MARK: - Streaming 图

/// n > defaultMaxBitsetEntries 的省内存回退：只存 degrees，邻接按需 O(n) 扫描。
/// 额外空间 O(n)；一次邻接枚举 O(n) 次距离比较，整体 O(n^2) 时间。
/// `degrees` 必须由调用方按同一 threshold 预先算好（生产路径在度数预扫中顺带得到）。
public struct StreamingNeighborhoodGraph: NeighborhoodGraph, Sendable {
    public let nodeCount: Int
    public let threshold: Int

    private let table: HashGraphTable
    private let degrees: [Int]

    public init(table: HashGraphTable, threshold: Int, degrees: [Int]) {
        precondition(degrees.count == table.count, "degrees 数量必须与哈希表节点数一致")
        self.table = table
        self.nodeCount = table.count
        self.threshold = threshold
        self.degrees = degrees
    }

    public func degree(of node: Int) -> Int { degrees[node] }

    @inline(__always)
    public func forEachNeighbor(of node: Int, _ body: (Int) -> Void) {
        var remaining = degrees[node]
        guard !emitTrivialNeighbors(node, degree: remaining, count: nodeCount, body) else { return }
        for other in 0..<nodeCount where other != node {
            if table.distance(node, other) <= threshold {
                body(other)
                remaining -= 1
                if remaining == 0 { return }
            }
        }
    }
}
