/// Compact, symmetric adjacency of the highest streaming tier. Every row is
/// sorted by node ID, so lower tiers preserve traversal order after filtering.
struct SparseHashAdjacency: Sendable {
    private let offsets: [Int]
    private let neighbors: [UInt32]

    private struct Edge {
        let first: Int32
        let second: UInt32
    }

    struct Builder {
        // A fixed ceiling keeps this an optimization when the graph is sparse.
        // The two packed directions use 16 MiB at the ceiling and the
        // temporary eight-byte edge records use another 16 MiB before capacity.
        private static let maxEdges = 2_097_152
        private var edges: [Edge] = []

        init?(table: HashGraphTable) {
            guard table.width == 8, (4_096...(Int(1) << 26)).contains(table.count) else { return nil }
            edges.reserveCapacity(min(table.count, Self.maxEdges))
        }

        mutating func append(_ first: Int, _ second: Int, distance: Int) -> Bool {
            guard edges.count < Self.maxEdges else { return false }
            edges.append(Edge(first: Int32(first), second: Self.pack(second, distance: distance)))
            return true
        }

        func build(degrees: [Int]) -> SparseHashAdjacency {
            var offsets = [0]
            offsets.reserveCapacity(degrees.count + 1)
            for degree in degrees {
                offsets.append(offsets[offsets.count - 1] + degree)
            }

            var cursor = offsets
            var neighbors = [UInt32](repeating: 0, count: edges.count * 2)
            for edge in edges {
                let first = Int(edge.first)
                let second = Int(edge.second >> 6)
                neighbors[cursor[first]] = edge.second
                cursor[first] += 1
                neighbors[cursor[second]] = Self.pack(first, distance: Int(edge.second & 63))
                cursor[second] += 1
            }
            neighbors.withUnsafeMutableBufferPointer { buffer in
                for node in degrees.indices where degrees[node] > 1 {
                    var row = UnsafeMutableBufferPointer(rebasing: buffer[offsets[node]..<offsets[node + 1]])
                    row.sort()
                }
            }
            return SparseHashAdjacency(offsets: offsets, neighbors: neighbors)
        }

        private static func pack(_ node: Int, distance: Int) -> UInt32 {
            (UInt32(node) << 6) | UInt32(distance)
        }
    }

    @inline(__always)
    func forEachNeighbor(of node: Int, threshold: Int, _ body: (Int) -> Void) {
        for offset in offsets[node]..<offsets[node + 1] {
            let packed = neighbors[offset]
            if Int(packed & 63) <= threshold { body(Int(packed >> 6)) }
        }
    }
}
