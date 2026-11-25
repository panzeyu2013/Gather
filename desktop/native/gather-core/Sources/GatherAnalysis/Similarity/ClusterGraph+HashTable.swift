// desktop/native/gather-core/Sources/GatherAnalysis/Similarity/ClusterGraph+HashTable.swift
// 自 ClusterGraph.swift（Cut 5）纯移动：哈希表段逐字未改；private 存储随类型整体
// 迁入本文件，无跨文件引用，未放宽访问级。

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

    public init(hashes: [String]) throws {
        var width = 8
        for hash in hashes {
            let byteCount = max(1, (hash.utf8.count + 1) / 2)
            if byteCount > width { width = byteCount }
        }

        var bytes = [UInt8](repeating: 0, count: hashes.count * width)
        var words: [UInt64] = []
        if width == 8 { words.reserveCapacity(hashes.count) }

        for (index, hash) in hashes.enumerated() {
            if hash.isEmpty { throw ClusterGraphError.invalidHash(hash) }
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
            if width == 8 {
                var word: UInt64 = 0
                for byte in 0..<8 {
                    word = (word << 8) | UInt64(bytes[base + byte])
                }
                words.append(word)
            }
        }

        self.count = hashes.count
        self.width = width
        self.bytes = bytes
        self.words = words
    }

    /// 两个节点下标的汉明距离。前提：0 <= a, b < count（width == 8 时 words.count == count）。
    /// 朴素写法：width == 8 只做 xor + popcount，逐字节冷路径见下；两条路径都保留
    /// 数组下标自带的边界检查（越界即 trap，不换成 withUnsafeBufferPointer）。
    ///
    /// 热路径不要在每次比较时重判 width：调用方在**循环外**分派一次后走 `distance8`
    /// （HashNeighborhoodGraph / MultiThresholdHashGraph 的建图循环）。
    @inline(__always)
    public func distance(_ a: Int, _ b: Int) -> Int {
        if width == 8 { return (words[a] ^ words[b]).nonzeroBitCount }
        return byteWiseDistance(a, b)
    }

    /// width == 8 的定宽快路径：输出与 `distance` 逐位相同（同一 `words[a] ^ words[b]`），
    /// 同样带边界检查（`words[a]` 越界仍 trap）。前提 0 <= a, b < count 且 width == 8；
    /// width 由调用方在循环外判定一次，故本函数体只剩 xor + popcount。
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
        var result = thresholds.map { _ in [Int](repeating: 0, count: count) }
        guard !thresholds.isEmpty, count > 1 else { return result }
        let step = max(512, Int(Double(count) * 0.02))
        for a in 0..<count {
            if (a + 1) % step == 0 || a + 1 == count {
                onProgress?(a + 1, count)
            }
            for b in (a + 1)..<count {
                let distance = self.distance(a, b)
                for tierIndex in 0..<thresholds.count where distance <= thresholds[tierIndex] {
                    result[tierIndex][a] += 1
                    result[tierIndex][b] += 1
                }
            }
        }
        return result
    }

    /// streaming 快路径：**一趟** O(n²) 同时算出节点度与连通分量（并查集）。
    ///
    /// 与「degreesByTier(thresholds: [t]) 一趟 + DegreeGatedBFS.components 一趟」的
    /// 结果逐位相同，但只扫一遍距离：streaming（n > defaultMaxBitsetEntries）原本为
    /// 度数、分量各扫一趟，本函数把两趟合成一趟。
    ///
    /// 规范化与 componentsImpl 一致：分量内成员升序、分量按首成员升序。
    /// - Parameter threshold: 负值 = 空图（各节点自成一分量、度 0）；
    ///   >= maxDistance = 完全图（单分量、度 = count - 1）。两者都不做距离扫描。
    func degreesAndComponents(
        threshold: Int,
        onProgress: ((Int, Int) -> Void)? = nil
    ) -> (degrees: [Int], components: [[Int]]) {
        guard count > 0 else { return ([], []) }
        if threshold < 0 {
            return ([Int](repeating: 0, count: count), (0..<count).map { [$0] })
        }
        if threshold >= maxDistance {
            return ([Int](repeating: count - 1, count: count), [Array(0..<count)])
        }

        var degrees = [Int](repeating: 0, count: count)
        var parent = Array(0..<count)
        var sizes = [Int](repeating: 1, count: count)
        let step = max(512, Int(Double(count) * 0.02))
        // width 分派在循环外（与 HashNeighborhoodGraph 同口径）：dHash 常态 64 位
        // 走 xor + popcount，内层不再每次重判宽度。
        let words = self.words
        if width == 8 {
            for a in 0..<count {
                if (a + 1) % step == 0 || a + 1 == count {
                    onProgress?(a + 1, count)
                }
                let wordA = words[a]
                for b in (a + 1)..<count where (wordA ^ words[b]).nonzeroBitCount <= threshold {
                    degrees[a] += 1
                    degrees[b] += 1
                    Self.union(a, b, &parent, &sizes)
                }
            }
        } else {
            for a in 0..<count {
                if (a + 1) % step == 0 || a + 1 == count {
                    onProgress?(a + 1, count)
                }
                for b in (a + 1)..<count where distance(a, b) <= threshold {
                    degrees[a] += 1
                    degrees[b] += 1
                    Self.union(a, b, &parent, &sizes)
                }
            }
        }

        return (degrees, Self.componentsFromUnionFind(&parent, count: count))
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
