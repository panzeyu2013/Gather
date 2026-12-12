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
            // 按半字节右对齐：奇数位从低半字节开始，仍按输入顺序报告首个非法字符。
            var position = (index + 1) * width * 2 - hash.utf8.count
            for digit in hash.utf8 {
                let value = try Self.hexValue(digit)
                bytes[position / 2] |= position.isMultiple(of: 2) ? value << 4 : value
                position += 1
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
        let step = max(512, count / 50)
        if threshold == 0, width == 8 {
            // 零距离只可能出现在同一桶里；同值按原始输入顺序枚举一次。
            var prior: [UInt64: [Int]] = [:]
            for (b, word) in words.enumerated() {
                if (b + 1) % step == 0 || b + 1 == count { onProgress?(b + 1, count) }
                if let matches = prior[word] { for a in matches { body(a, b, 0) } }
                prior[word, default: []].append(b)
            }
            return
        }
        if let index = width == 8 ? HammingBucketIndex(words: words, threshold: threshold) : nil {
            index.forEachEdge(onProgress: onProgress, body)
            return
        }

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
        guard !thresholds.isEmpty, count > 1 else {
            return thresholds.map { _ in [Int](repeating: 0, count: count) }
        }
        if width == 8, thresholds == [0] {
            var counts: [UInt64: Int] = [:]
            for word in words { counts[word, default: 0] += 1 }
            onProgress?(count, count)
            return [words.map { counts[$0, default: 1] - 1 }]
        }
        let order = thresholds.indices.sorted { thresholds[$0] < thresholds[$1] }
        let degrees = scanTiers(sorted: order.map { thresholds[$0] }, onProgress: onProgress) { _, _ in }
        var result = [[Int]](repeating: [], count: order.count)
        for (tier, index) in order.enumerated() { result[index] = degrees[tier] }
        return result
    }

    /// 一条边只在首次命中的档位计数。最后按档做前缀和，得到每档的完整度数。
    /// 64 位 dHash 只有 65 种距离，查表后总成本为 O(n² + n × 档数)。
    internal func scanTiers(
        sorted thresholds: [Int], onProgress: ((Int, Int) -> Void)?, onEdge: (Int, Int) -> Void
    ) -> [[Int]] {
        // 全连接档位直接给出度数，不把每一对节点都写入并集，否则低档也会退化成全表扫描。
        let end = thresholds.firstIndex { $0 >= pairDistanceUpperBound } ?? thresholds.endIndex
        guard count > 0 else { return thresholds.map { _ in [] } }
        guard end > 0, thresholds[end - 1] >= 0 else {
            onProgress?(count, count)
            return thresholds.map { [Int](repeating: $0 < 0 ? 0 : count - 1, count: count) }
        }
        if thresholds.count == 1 {
            var degrees = [Int](repeating: 0, count: count)
            forEachEdge(upTo: thresholds[0], onProgress: onProgress) { a, b, _ in
                degrees[a] += 1
                degrees[b] += 1
                onEdge(a, b)
            }
            return [degrees]
        }
        // 边枚举期间保持一块可变缓冲区，避免每条边都触发嵌套数组的独占检查。
        var flat = [Int](repeating: 0, count: end * count)
        let limit = thresholds[end - 1]
        var tier = 0
        let firstTier = (0...DHash.bitCount).map { distance in
            while tier < thresholds.count && thresholds[tier] < distance { tier += 1 }
            return tier
        }
        forEachEdge(upTo: limit, onProgress: onProgress) { a, b, distance in
            // 超长哈希从 64 位对应档继续找。distance <= limit，必有命中档。
            var index = firstTier[min(distance, DHash.bitCount)]
            if distance > DHash.bitCount {
                while thresholds[index] < distance { index += 1 }
            }
            let base = index * count
            flat[base + a] += 1
            flat[base + b] += 1
            onEdge(a, b)
        }
        for index in count..<flat.count {
            flat[index] += flat[index - count]
        }
        return thresholds.indices.map { tier in
            if tier >= end { return [Int](repeating: count - 1, count: count) }
            return Array(flat[(tier * count)..<((tier + 1) * count)])
        }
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
