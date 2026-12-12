// desktop/native/gather-core/Sources/GatherAnalysis/Similarity/ClusterGraph+HashTable.swift
// 固定宽度哈希与多档度数统计。

import Foundation
import GatherProtocol

// MARK: - 哈希表

/// hex 哈希的定宽字节表：所有哈希右对齐零填充到同一宽度（最小 8 字节，
/// 与 dHash 的 64 位常态一致），宽度为 8 时只存 UInt64。
public struct HashGraphTable: Sendable {
    /// 节点数（= 输入哈希数）。
    public let count: Int
    /// 每行字节宽度；最小 8（短哈希按零填充到 8 字节）。
    public let width: Int

    private let bytes: [UInt8]
    private let words: [UInt64]

    /// 理论上界：width 字节的最大汉明距离。threshold >= maxDistance 时任意两点相邻。
    public var maxDistance: Int { width * 8 }

    public init(hashes: [String]) throws {
        let width = hashes.reduce(8) { max($0, ($1.utf8.count + 1) / 2) }
        self.count = hashes.count
        self.width = width
        if width == 8 {
            // 每次移入一个十六进制位，短串天然左补零；无需构造每行 UTF-8 数组。
            self.words = try hashes.map { hash in
                guard !hash.isEmpty else { throw ClusterGraphError.invalidHash(hash) }
                var word: UInt64 = 0
                for digit in hash.utf8 { word = (word << 4) | UInt64(try Self.hexValue(digit)) }
                return word
            }
            self.bytes = []
            return
        }

        var bytes = [UInt8](repeating: 0, count: hashes.count * width)
        for (index, hash) in hashes.enumerated() {
            guard !hash.isEmpty else { throw ClusterGraphError.invalidHash(hash) }
            // 按半字节右对齐：奇数位从低半字节开始，仍按输入顺序报告首个非法字符。
            var position = (index + 1) * width * 2 - hash.utf8.count
            for digit in hash.utf8 {
                let value = try Self.hexValue(digit)
                bytes[position / 2] |= position.isMultiple(of: 2) ? value << 4 : value
                position += 1
            }
        }
        self.bytes = bytes
        self.words = []
    }

    /// 两个节点下标的汉明距离。前提：0 <= a, b < count（width == 8 时 words.count == count）。
    /// 建图循环在循环外分派宽度，常态 dHash 只做 xor + popcount，保留数组边界检查。
    @inline(__always)
    public func distance(_ a: Int, _ b: Int) -> Int {
        if width == 8 { return distance8(a, b) }
        return byteWiseDistance(a, b)
    }

    /// 前提：0 <= a, b < count 且 width == 8。
    @inline(__always)
    internal func distance8(_ a: Int, _ b: Int) -> Int {
        (words[a] ^ words[b]).nonzeroBitCount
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

    /// 多档位度数预扫：一次 O(n²) 距离遍历同时得到每个档位的节点度。
    /// streaming 图（n > defaultMaxBitsetEntries）没有邻接位集可复用，必须先拿度数；
    /// 与旧引擎的多档度数预扫同阶，供 DegreeGatedBFS 的种子/扩张门控使用。
    /// 返回顺序与 thresholds 一致（允许未排序/重复）。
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
        if thresholds.count == 1, (0..<maxDistance).contains(thresholds[0]) {
            var degrees = [Int](repeating: 0, count: count)
            forEachEdge(upTo: thresholds[0], onProgress: onProgress) { a, b, _ in
                degrees[a] += 1
                degrees[b] += 1
            }
            return [degrees]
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
        let end = thresholds.firstIndex { $0 >= maxDistance } ?? thresholds.endIndex
        var degrees = thresholds.indices.map {
            [Int](repeating: $0 < end ? 0 : count - 1, count: count)
        }
        guard count > 0 else { return degrees }
        guard end > 0, thresholds[end - 1] >= 0 else {
            onProgress?(count, count)
            return degrees
        }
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
            degrees[index][a] += 1
            degrees[index][b] += 1
            onEdge(a, b)
        }
        for index in 1..<end {
            let previous = degrees[index - 1]
            for node in 0..<count { degrees[index][node] += previous[node] }
        }
        return degrees
    }

    /// 每对只计算一次距离。最高档外的点对直接跳过，不触碰度数或位图。
    @inline(__always)
    internal func forEachEdge(
        upTo limit: Int, onProgress: ((Int, Int) -> Void)?, _ edge: (Int, Int, Int) -> Void
    ) {
        let step = max(512, Int(Double(count) * 0.02))
        if limit == 0, width == 8 {
            // 零距离只可能出现在同一桶里；同值按原始输入顺序枚举一次。
            var prior: [UInt64: [Int]] = [:]
            for (b, word) in words.enumerated() {
                if (b + 1) % step == 0 || b + 1 == count { onProgress?(b + 1, count) }
                if let matches = prior[word] { for a in matches { edge(a, b, 0) } }
                prior[word, default: []].append(b)
            }
            return
        }
        @inline(__always)
        func scan(_ distance: (Int, Int) -> Int) {
            for a in 0..<count {
                if (a + 1) % step == 0 || a + 1 == count { onProgress?(a + 1, count) }
                for b in (a + 1)..<count {
                    let value = distance(a, b)
                    if value <= limit { edge(a, b, value) }
                }
            }
        }
        if width == 8 { scan(distance8) } else { scan(byteWiseDistance) }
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
