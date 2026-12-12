// desktop/native/gather-core/Sources/GatherPersistence/Support/BatchRunner.swift

/// 有界并发处理，按输入索引返回结果。空输入不创建任务，非正并发度按 1 处理。
///
/// 每个 worker 串行取号，最多同时执行 `min(max(1, concurrency), items.count)` 个 body。
/// 任一 body 抛错会停止发新号，任务组取消其余 worker，等待在飞项退出后抛出
/// 最先观察到的错误。调用方取消时，若在飞项都正常返回，则保留已取号的前缀。
/// 每个 worker 独立保存结果，最后由父任务按索引合并，耗时和空间均与完成项数成正比。
public func batchAsync<T: Sendable, R: Sendable>(
    _ items: [T],
    concurrency: Int,
    body: @escaping @Sendable (T) async throws -> R
) async throws -> [R] {
    let limit = max(1, concurrency)
    guard !items.isEmpty, !Task.isCancelled else { return [] }
    let cursor = BatchCursor(count: items.count)
    var chunks: [[(Int, R)]] = []
    try await withThrowingTaskGroup(of: [(Int, R)].self) { group in
        for _ in 0..<min(limit, items.count) {
            if Task.isCancelled { break }
            group.addTask {
                var local: [(Int, R)] = []
                while !Task.isCancelled, let index = cursor.nextIndex() {
                    do {
                        local.append((index, try await body(items[index])))
                    } catch {
                        cursor.markFailed()
                        throw error
                    }
                }
                return local
            }
        }
        for try await chunk in group where !chunk.isEmpty {
            chunks.append(chunk)
        }
    }
    guard let first = chunks.first?.first else { return [] }
    if chunks.count == 1 { return chunks[0].map(\.1) }

    // 游标从 0 连续取号。取消仅停止发新号，在飞项要么返回，要么抛错使整个
    // group 失败。因此成功收集的索引恰为 0..<count，可在父任务线性回填。
    // 按实际完成数分配，避免提前取消时为整个输入分配空间。初值会被全量覆盖，
    // 即使 R 本身为 Optional，也保留每一项（包括 nil）。
    let count = chunks.reduce(0) { $0 + $1.count }
    var ordered = Array(repeating: first.1, count: count)
    for chunk in chunks {
        for (index, value) in chunk { ordered[index] = value }
    }
    return ordered
}
