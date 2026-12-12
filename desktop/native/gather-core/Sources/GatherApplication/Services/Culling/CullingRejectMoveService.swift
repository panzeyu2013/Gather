// 按计划逐张锁住源和目标照片及其侧车，单项失败不阻断其他照片。
import Foundation
import GatherProtocol
import GatherPersistence
import GatherDelivery

public struct CullingRejectMoveService: Sendable {
    /// 归档后重算 sessions.photo_count（侧栏/控制中心直接显示这个数）。
    private let refreshPhotoCount: @Sendable (String) throws -> Void
    /// 与写回/清理共用的按 xmpPath 文件锁；nil = 测试/未接线（退化为不加锁）。
    private let fileLock: XMPFileLock?

    /// 为什么 mover 是方法参数而不是字段：RejectedMover 存了一个非 Sendable 的
    /// relocate 闭包（它自身已是 @unchecked Sendable，属存量预算）。塞进本类型会逼
    /// 本类型也标 @unchecked——而预算 60/60 没有余量；传参数则由调用方持有。
    public init(
        refreshPhotoCount: @escaping @Sendable (String) throws -> Void,
        fileLock: XMPFileLock?
    ) {
        self.refreshPhotoCount = refreshPhotoCount
        self.fileLock = fileLock
    }

    /// 执行规划结果：逐张加锁搬移，失败隔离（单张失败不中断整批）。
    public func move(
        _ plan: RejectedMovePlanner.Plan,
        mover: RejectedMover,
        sessionId: String
    ) async throws -> CullingMoveRejectedResult {
        var moved: [String] = []
        var newPaths: [String] = []
        var failures: [MetadataApplyFailureDTO] = []
        for item in plan.items {
            let target = mover.availableTarget(for: item, in: plan.destination)
            do {
                if let fileLock {
                    let paths = [item.filepath, target]
                    try await fileLock.run(paths: paths + paths.map(TSPath.xmpSidecarPath)) {
                        try mover.move(item, to: target)
                    }
                } else {
                    try mover.move(item, to: target)
                }
                moved.append(item.photoId)
                newPaths.append(target)
            } catch {
                failures.append(MetadataApplyFailureDTO(
                    photoId: item.photoId, message: String(describing: error)))
            }
        }
        // 有照片移出成功才重算；失败项不改变可见集合。
        // 重算走单条 UPDATE … = (SELECT COUNT(*) …)：算与写原子完成。
        if !moved.isEmpty {
            do {
                try refreshPhotoCount(sessionId)
            } catch {
                GatherLogger.log(
                    "move_rejected: refresh session photo_count failed: \(error)", level: .warn)
            }
        }
        return CullingMoveRejectedResult(
            moved: moved, newPaths: newPaths, skipped: plan.skipped, failed: failures)
    }
}
