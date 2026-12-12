/// Exact candidate enumeration for selective distances on 64-bit hashes.
/// If all blocks differ by more than their local radii, the total distance is
/// at least the sum of those radii plus one per block, above the requested
/// radius. Every edge therefore occurs in at least one probed bucket.
struct HammingBucketIndex {
    private struct Block {
        let shift: Int
        let masks: [UInt16]
        // Prepending in input order makes each chain strictly descending.
        // Only the prefix above the current row can contain untested pairs.
        let head: [Int32]
        let next: [Int32]

        init(words: [UInt64], shift: Int, masks: [UInt16]) {
            self.shift = shift
            self.masks = masks
            var head = [Int32](repeating: -1, count: 65_536)
            var next = [Int32](repeating: -1, count: words.count)
            for (index, word) in words.enumerated() {
                let key = Self.key(word, shift: shift)
                next[index] = head[key]
                head[key] = Int32(index)
            }
            self.head = head
            self.next = next
        }

        @inline(__always)
        static func key(_ word: UInt64, shift: Int) -> Int {
            Int(UInt16(truncatingIfNeeded: word >> shift))
        }
    }

    private static func masks(radius: Int) -> [UInt16] {
        var masks: [UInt16] = [0]
        for first in 0..<16 where radius >= 1 {
            let one = UInt16(1) << first
            masks.append(one)
            for second in (first + 1)..<16 where radius >= 2 {
                let two = one | (UInt16(1) << second)
                masks.append(two)
                for third in (second + 1)..<16 where radius >= 3 {
                    masks.append(two | (UInt16(1) << third))
                }
            }
        }
        return masks
    }

    private let blocks: [Block]
    private let words: [UInt64]
    private let threshold: Int

    init?(words: [UInt64], threshold: Int) {
        guard words.count >= 4_096, words.count <= Int32.max, (0...12).contains(threshold) else {
            return nil
        }
        let blockCount = min(4, threshold + 1)
        let masks = (0..<blockCount).map { Self.masks(radius: (threshold - $0) / blockCount) }
        let probeCost = masks.reduce(0) { $0 + 2 * $1.count }
        guard probeCost <= words.count / 16 else { return nil }
        let blocks = masks.enumerated().map { block, masks in
            Block(words: words, shift: block * 16, masks: masks)
        }

        // A bucket probe costs more than a sequential XOR/popcount. Sample
        // evenly spaced rows and keep the direct scan for crowded buckets or
        // when the fixed probe overhead dominates. The sample only chooses an
        // implementation. It never decides whether a particular edge exists.
        let sampleCount = 64
        var work = probeCost * sampleCount
        let limit = words.count * sampleCount / 16
        for row in 0..<sampleCount {
            let word = words[row * words.count / sampleCount]
            for block in blocks {
                let key = Block.key(word, shift: block.shift)
                for mask in block.masks {
                    let address = key ^ Int(mask)
                    var member = block.head[address]
                    while member >= 0 {
                        work += 1
                        if work > limit { return nil }
                        member = block.next[Int(member)]
                    }
                }
            }
        }
        self.blocks = blocks
        self.words = words
        self.threshold = threshold
    }

    @inline(__always)
    func forEachEdge(onProgress: ((Int, Int) -> Void)?, _ body: (Int, Int, Int) -> Void) {
        let count = words.count
        let step = max(512, count / 50)
        let rowBudget = count / 8
        var visited = [Int32](repeating: -1, count: count)
        for first in 0..<count {
            if (first + 1) % step == 0 || first + 1 == count {
                onProgress?(first + 1, count)
            }
            let word = words[first]
            let stamp = Int32(first)
            var remaining = rowBudget
            probes: for block in blocks {
                let key = Block.key(word, shift: block.shift)
                for mask in block.masks {
                    let address = key ^ Int(mask)
                    var member = block.head[address]
                    while member > stamp {
                        remaining -= 1
                        if remaining < 0 { break probes }
                        let second = Int(member)
                        member = block.next[second]
                        guard visited[second] != stamp else { continue }
                        visited[second] = stamp
                        let distance = (word ^ words[second]).nonzeroBitCount
                        if distance <= threshold { body(first, second, distance) }
                    }
                }
            }
            // The sample may miss a locally crowded row. Bound bucket work and
            // finish through the exact direct scan, skipping pairs already tested.
            if remaining < 0 {
                for second in (first + 1)..<count where visited[second] != stamp {
                    let distance = (word ^ words[second]).nonzeroBitCount
                    if distance <= threshold { body(first, second, distance) }
                }
            }
        }
    }
}
