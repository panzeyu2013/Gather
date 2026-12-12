// desktop/native/gather-core/Sources/GatherAnalysis/Similarity/ClusterGraph+HashTable.swift

import Foundation
import GatherProtocol

// MARK: - 哈希表

/// hex 哈希的定宽字节表：所有哈希右对齐零填充到同一宽度（最小 8 字节，
/// 与 dHash 的 64 位常态一致），宽度为 8 时另存 UInt64 快路径。
public struct HashGraphTable: Sendable {
    /// 节点数（= 输入哈希数）。
    public let count: Int
    /// 每行字节宽度；最小 8（短哈希按零填充到 8 字节）。
    public let width: Int

    private let bytes: [UInt8]
    private let words: [UInt64]

    /// 理论上界：width 字节的最大汉明距离。threshold >= maxDistance 时任意两点相邻。
    public var maxDistance: Int { width * 8 }
    /// Every difference between two rows must be in a bit that differs from the first row.
    let pairDistanceUpperBound: Int

    public init(hashes: [String]) throws {
        var width = 8
        for hash in hashes {
            let byteCount = max(1, (hash.utf8.count + 1) / 2)
            if byteCount > width { width = byteCount }
        }

        var bytes = [UInt8](repeating: 0, count: width == 8 ? 0 : hashes.count * width)
        var words: [UInt64] = []
        var varyingBits: UInt64 = 0
        if width == 8 { words.reserveCapacity(hashes.count) }

        for (index, hash) in hashes.enumerated() {
            if hash.isEmpty { throw ClusterGraphError.invalidHash(hash) }
            if width == 8 {
                var word: UInt64 = 0
                for digit in hash.utf8 { word = (word << 4) | UInt64(try Self.hexValue(digit)) }
                if let first = words.first { varyingBits |= word ^ first }
                words.append(word)
                continue
            }
            var chars = Array(hash.utf8)
            if chars.count % 2 != 0 { chars.insert(48, at: 0) } // '0'
            let pairs = chars.count / 2
            let base = index * width
            // 与 BigInt 大端展开一致：hex 的字节对落在数组高端，低位（低索引）补 0。
            for byte in 0..<width {
                let pairIndex = byte - (width - pairs)
                guard pairIndex >= 0 else { continue }
                let hi = try Self.hexValue(chars[2 * pairIndex])
                let lo = try Self.hexValue(chars[2 * pairIndex + 1])
                bytes[base + byte] = (hi << 4) | lo
            }
        }

        self.count = hashes.count
        self.width = width
        self.bytes = bytes
        self.words = words
        self.pairDistanceUpperBound = width == 8 ? varyingBits.nonzeroBitCount : width * 8
    }

    /// 两个节点下标的汉明距离。前提：0 <= a, b < count（width == 8 时 words.count == count）。
    /// 朴素写法：width == 8 只做 xor + popcount，逐字节冷路径见下；两条路径都保留
    /// 数组下标自带的边界检查（越界即 trap，不换成 withUnsafeBufferPointer）。
    ///
    /// 图的边枚举在循环前选择定宽索引或直接扫描。
    @inline(__always)
    public func distance(_ a: Int, _ b: Int) -> Int {
        if width == 8 { return (words[a] ^ words[b]).nonzeroBitCount }
        return byteWiseDistance(a, b)
    }

    private func byteWiseDistance(_ a: Int, _ b: Int) -> Int {
        let offsetA = a * width, offsetB = b * width
        var distance = 0
        for byte in 0..<width {
            distance += Int((bytes[offsetA + byte] ^ bytes[offsetB + byte]).nonzeroBitCount)
        }
        return distance
    }

    /// 是否在阈值内相邻（自身不与自身相邻，与邻接位集的构造一致）。
    @inline(__always)
    public func isNeighbor(_ a: Int, _ b: Int, threshold: Int) -> Bool {
        a != b && distance(a, b) <= threshold
    }

    /// Enumerates each matching pair once, after exact distance verification.
    /// Pair visitation order is private to graph construction.
    @inline(__always)
    func forEachEdge(
        upTo threshold: Int,
        onProgress: ((Int, Int) -> Void)?,
        _ body: (Int, Int, Int) -> Void
    ) {
        if let index = width == 8 ? HammingBucketIndex(words: words, threshold: threshold) : nil {
            index.forEachEdge(onProgress: onProgress, body)
            return
        }

        let step = max(512, count / 50)
        if width == 8 {
            for first in 0..<count {
                if (first + 1) % step == 0 || first + 1 == count {
                    onProgress?(first + 1, count)
                }
                let word = words[first]
                for second in (first + 1)..<count {
                    let distance = (word ^ words[second]).nonzeroBitCount
                    if distance <= threshold { body(first, second, distance) }
                }
            }
        } else {
            for first in 0..<count {
                if (first + 1) % step == 0 || first + 1 == count {
                    onProgress?(first + 1, count)
                }
                for second in (first + 1)..<count {
                    let distance = self.distance(first, second)
                    if distance <= threshold { body(first, second, distance) }
                }
            }
        }
    }

    /// All tiers share exact distance enumeration. The result retains the caller's
    /// order and permits duplicate thresholds.
    public func degreesByTier(
        thresholds: [Int],
        onProgress: ((Int, Int) -> Void)? = nil
    ) -> [[Int]] {
        var result = thresholds.map { _ in [Int](repeating: 0, count: count) }
        guard let maxTier = thresholds.max(), count > 1 else { return result }
        forEachEdge(upTo: maxTier, onProgress: onProgress) { first, second, distance in
            for tier in thresholds.indices where distance <= thresholds[tier] {
                result[tier][first] += 1
                result[tier][second] += 1
            }
        }
        return result
    }

    /// Streaming tiers share a distance scan while keeping each tier's own union-find.
    /// The component output remains sorted by first member, with members in input order.
    func streamingSummaries(
        thresholds: [Int],
        onProgress: ((Int, Int) -> Void)? = nil
    ) -> (tiers: [(degrees: [Int], components: [[Int]])], adjacency: SparseHashAdjacency?) {
        guard count > 0 else { return (thresholds.map { _ in ([], []) }, nil) }
        let tiers = thresholds.filter { $0 >= 0 && $0 < maxDistance }
        var states = tiers.map { _ in ComponentBuilder(count: count) }

        var adjacency: SparseHashAdjacency?
        if let maxTier = tiers.indices.max(by: { tiers[$0] < tiers[$1] }) {
            var builder = SparseHashAdjacency.Builder(table: self)
            forEachEdge(upTo: tiers[maxTier], onProgress: onProgress) { first, second, distance in
                for tier in tiers.indices where distance <= tiers[tier] {
                    states[tier].addEdge(first, second)
                }
                if builder?.append(first, second, distance: distance) == false {
                    builder = nil
                }
            }
            adjacency = builder?.build(degrees: states[maxTier].degrees)
        }

        var index = 0
        let summaries: [(degrees: [Int], components: [[Int]])] = thresholds.map { threshold in
            if threshold < 0 {
                return ([Int](repeating: 0, count: count), (0..<count).map { [$0] })
            }
            if threshold >= maxDistance {
                return ([Int](repeating: count - 1, count: count), [Array(0..<count)])
            }
            defer { index += 1 }
            return states[index].finish()
        }
        return (summaries, adjacency)
    }

    private struct ComponentBuilder {
        var degrees: [Int]
        var parent: [Int]
        var sizes: [Int]

        init(count: Int) {
            degrees = [Int](repeating: 0, count: count)
            parent = Array(0..<count)
            sizes = [Int](repeating: 1, count: count)
        }

        @inline(__always)
        mutating func addEdge(_ first: Int, _ second: Int) {
            degrees[first] += 1
            degrees[second] += 1
            HashGraphTable.union(first, second, &parent, &sizes)
        }

        mutating func finish() -> (degrees: [Int], components: [[Int]]) {
            (degrees, HashGraphTable.componentsFromUnionFind(&parent, count: degrees.count))
        }
    }

    /// 并查集 -> 规范序分量（成员升序、分量按首成员升序，与 componentsImpl 一致）。
    private static func componentsFromUnionFind(
        _ parent: inout [Int], count: Int
    ) -> [[Int]] {
        // 按首个成员出现的顺序归并（i 升序 => 成员升序、分量按首成员升序）。
        var segmentByRoot: [Int: Int] = [:]
        segmentByRoot.reserveCapacity(64)
        var components: [[Int]] = []
        components.reserveCapacity(64)
        for node in 0..<count {
            let root = findRoot(node, &parent)
            if let segment = segmentByRoot[root] {
                components[segment].append(node)
            } else {
                segmentByRoot[root] = components.count
                components.append([node])
            }
        }
        return components
    }

    /// 并查集查找：路径减半（迭代实现，无递归；深树不会爆栈）。
    @inline(__always)
    private static func findRoot(_ node: Int, _ parent: inout [Int]) -> Int {
        var current = node
        while parent[current] != current {
            parent[current] = parent[parent[current]]
            current = parent[current]
        }
        return current
    }

    /// 并查集合并：按大小把小树挂到大树上（find 保持近似 O(α)）。
    @inline(__always)
    private static func union(_ a: Int, _ b: Int, _ parent: inout [Int], _ sizes: inout [Int]) {
        var rootA = findRoot(a, &parent)
        var rootB = findRoot(b, &parent)
        guard rootA != rootB else { return }
        if sizes[rootA] < sizes[rootB] { swap(&rootA, &rootB) }
        parent[rootB] = rootA
        sizes[rootA] += sizes[rootB]
    }

    private static func hexValue(_ value: UInt8) throws -> UInt8 {
        switch value {
        case 48...57: return value - 48            // '0'-'9'
        case 97...102: return value - 87           // 'a'-'f'
        case 65...70: return value - 55            // 'A'-'F'
        default:
            throw ClusterGraphError.invalidHash(String(UnicodeScalar(value)))
        }
    }
}
