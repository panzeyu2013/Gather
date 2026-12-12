// desktop/native/gather-core/Sources/GatherAnalysis/Similarity/ClusterGraph+DegreeGatedBFS.swift

import Foundation
import GatherProtocol

// MARK: - 度门控 BFS

/// 全仓唯一的分量 / 度门控分组实现。算法与生产主路径（波次 BFS）逐位一致：
/// 种子升序、每波按下标升序采纳、稀疏节点随组不扩张、组内首元素为种子。
public enum DegreeGatedBFS {
    /// 连通分量：成员升序，分量按首成员升序。
    public static func components<Graph: NeighborhoodGraph>(of graph: Graph) -> [[Int]] {
        componentsImpl(of: graph)
    }

    /// 连通分量并写入 workspace.components（workspace.groups 不变）。
    public static func components<Graph: NeighborhoodGraph>(
        of graph: Graph,
        into workspace: inout ClusterWorkspace
    ) -> [[Int]] {
        let result = componentsImpl(of: graph)
        workspace.beginComponents(nodeCount: graph.nodeCount)
        workspace.setComponents(result)
        return result
    }

    /// 度门控分组：组内首元素为种子，其余按波次发现序（每波升序）。
    public static func groups<Graph: NeighborhoodGraph>(
        of graph: Graph,
        minGroupSize: Int
    ) -> [[Int]] {
        groupsImpl(of: graph, minGroupSize: minGroupSize)
    }

    /// 分组并写入 workspace.groups（workspace.components 不变）。
    public static func groups<Graph: NeighborhoodGraph>(
        of graph: Graph,
        minGroupSize: Int,
        into workspace: inout ClusterWorkspace
    ) -> [[Int]] {
        let result = groupsImpl(of: graph, minGroupSize: minGroupSize)
        workspace.beginGroups(nodeCount: graph.nodeCount)
        workspace.setGroups(result)
        return result
    }

    // MARK: 实现

    private static func componentsImpl<Graph: NeighborhoodGraph>(of graph: Graph) -> [[Int]] {
        let count = graph.nodeCount
        guard count > 0 else { return [] }

        var visited = [Bool](repeating: false, count: count)
        var queue: [Int] = []
        queue.reserveCapacity(count)
        var result: [[Int]] = []
        var visitedCount = 0

        for start in 0..<count where !visited[start] {
            visited[start] = true
            visitedCount += 1
            queue.removeAll(keepingCapacity: true)
            queue.append(start)
            var members: [Int] = [start]

            while let current = queue.popLast() {
                // 全部节点都已入分量：本分量已完整（队列中剩余节点均属本分量），
                // 无需再枚举邻域。对稠密图把 O(n^2) 的邻接枚举降为一次扫描。
                if visitedCount == count { break }
                graph.forEachNeighbor(of: current) { neighbor in
                    guard !visited[neighbor] else { return }
                    visited[neighbor] = true
                    visitedCount += 1
                    queue.append(neighbor)
                    members.append(neighbor)
                }
            }

            members.sort()
            result.append(members)
        }
        return result
    }

    private static func groupsImpl<Graph: NeighborhoodGraph>(
        of graph: Graph,
        minGroupSize: Int
    ) -> [[Int]] {
        let count = graph.nodeCount
        guard count > 0 else { return [] }

        var inGroup = [Bool](repeating: false, count: count)
        var groupedCount = 0
        var result: [[Int]] = []

        for seed in 0..<count {
            if inGroup[seed] { continue }
            if graph.degree(of: seed) + 1 < minGroupSize { continue }

            var group: [Int] = [seed]
            inGroup[seed] = true

            // group 同时是分波队列。发现即标记，下一波内的重复邻居与本波中
            // 尚未展开的节点都不会再次入队。只排序新波，保留种子和既有波次。
            var start = 0
            while start < group.count && groupedCount + group.count < count {
                let end = group.count
                for index in start..<end {
                    let node = group[index]
                    if index > 0, graph.degree(of: node) + 1 < minGroupSize { continue }
                    graph.forEachNeighbor(of: node) { neighbor in
                        guard !inGroup[neighbor] else { return }
                        inGroup[neighbor] = true
                        group.append(neighbor)
                    }
                    if groupedCount + group.count == count { break }
                }
                // 首波是单个种子的升序邻居，无需重排。
                if start > 0, group.count - end > 1 { group[end...].sort() }
                start = end
            }
            groupedCount += group.count
            result.append(group)
            if groupedCount == count { break }
        }
        return result
    }
}
