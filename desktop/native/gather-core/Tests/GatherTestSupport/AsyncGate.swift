// GatherTestSupport：幂等的一次性放行闸，供并发测试控制在飞请求。
import Foundation

/// 线程安全：continuations 和 released 始终由 lock 保护，锁外恢复等待者。
public final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var released = false

    public init() {}

    public var waitingCount: Int { lock.withLock { continuations.count } }

    public func wait() async {
        await withCheckedContinuation { continuation in
            // 检查和入队必须在同一临界区，否则中间的一次 release 会永久漏掉该等待者。
            let parked = lock.withLock {
                guard !released else { return false }
                continuations.append(continuation)
                return true
            }
            if !parked { continuation.resume() }
        }
    }

    public func release() {
        let pending = lock.withLock {
            released = true
            defer { continuations = [] }
            return continuations
        }
        pending.forEach { $0.resume() }
    }
}
