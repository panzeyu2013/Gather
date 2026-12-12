// desktop/native/gather-core/Sources/GatherApplication/Services/FileOps/RejectedMover.swift
// P1 / D：把淘汰照片移出工作目录（默认 <sessionRoot>/_rejects）。
//
// 安全边界：
// - 只移动、不删除（交付前要可恢复；删文件不可撤销）；
// - 逐张独立执行，失败不中断整批；
// - 移动成功后立刻改写 photos.filepath 并写 archived_at（同一事务由 relocate 闭包负责）。
//
// 其他变体仍使用侧车时只复制侧车，共享备份留在原交付。内嵌备份始终跟随 JPEG。
import Foundation
import GatherProtocol
import GatherPersistence

public struct RejectedMoveFailure: Equatable, Sendable {
    public var photoId: String
    public var message: String
    public init(photoId: String, message: String) {
        self.photoId = photoId
        self.message = message
    }
}

public struct RejectedMoveResult: Equatable, Sendable {
    public var moved: [String]
    public var newPaths: [String]
    public var failed: [RejectedMoveFailure]
    public init(moved: [String], newPaths: [String], failed: [RejectedMoveFailure]) {
        self.moved = moved
        self.newPaths = newPaths
        self.failed = failed
    }
}

/// 单张移出输入。sharesSidecar 由调用方按"同 stem 是否还有未移出的兄弟"计算。
public struct RejectedMoveItem: Equatable, Sendable {
    public var photoId: String
    public var filepath: String
    public var sharesSidecar: Bool

    public init(photoId: String, filepath: String, sharesSidecar: Bool) {
        self.photoId = photoId
        self.filepath = filepath
        self.sharesSidecar = sharesSidecar
    }
}

public final class RejectedMover: @unchecked Sendable {
    public static let folderName = "_rejects"
    private let photoRepo: any PhotoRepository
    private let fileManager: FileManager
    /// 路径迁移（photos.filepath + archived_at + deliveries/intents + keyword origins +
    /// sidecar bindings + asset_files）由宿主在**一个事务**内完成；nil = 仅改 filepath
    /// （测试/未接线场景，此时不写 archived_at）。
    /// 参数：photoId, oldPath, newPath, sharesSidecar。
    private let relocate: ((String, String, String, Bool) throws -> Void)?

    public init(
        photoRepo: any PhotoRepository,
        fileManager: FileManager = .default,
        relocate: ((String, String, String, Bool) throws -> Void)? = nil
    ) {
        self.photoRepo = photoRepo
        self.fileManager = fileManager
        self.relocate = relocate
    }

    /// photos: 调用方保证这批照片已确认淘汰、且已按资产展开。
    /// 备份文件搬迁失败（目标已存在等）：整张移出按失败回滚，绝不覆盖既有备份。
    public enum MoveError: Error, Equatable, CustomStringConvertible {
        case backupConflict(String)
        public var description: String {
            switch self {
            case .backupConflict(let path):
                return "备份目标已存在，拒绝覆盖：\(path)"
            }
        }
    }

    func availableTarget(for item: RejectedMoveItem, in root: String) -> String {
        let initial = TSPath.join(root, TSPath.basename(item.filepath))
        if !fileManager.fileExists(atPath: initial), !fileManager.fileExists(atPath: TSPath.xmpSidecarPath(initial)) {
            return initial
        }
        return PhotoFileOpsService.coexistingPath(target: initial)
    }

    /// 锁内只使用事先选定的目标。排队时若出现重名，不可换用未加锁的路径。
    func move(_ item: RejectedMoveItem, to target: String) throws {
        var actions: [PhotoFileAction] = []
        try fileManager.createDirectory(atPath: TSPath.dirname(target), withIntermediateDirectories: true)
        guard !fileManager.fileExists(atPath: TSPath.xmpSidecarPath(target)) else {
            throw GatherError.invalidParameter(field: "target", reason: "目标已有侧车")
        }
        let files = try PhotoCompanions(paths: [item.filepath], manager: fileManager)
        let sidecar = files.sidecar(for: item.filepath)
        let shares = item.sharesSidecar || files.hasSibling(of: item.filepath, excluding: [item.filepath])
        actions.append(try PhotoFileAction(item.filepath, target, photoId: item.photoId))
        if let sidecar {
            actions.append(try PhotoFileAction(
                sidecar, TSPath.xmpSidecarPath(target), kind: shares ? .copy : .move))
        }
        try files.planBackups(
            from: item.filepath, to: target, moveSidecar: !shares,
            manager: fileManager, actions: &actions)
        try PhotoMoveJournal.execute(actions, repo: photoRepo, manager: fileManager) {
            if let relocate {
                try relocate(item.photoId, item.filepath, target, shares)
            } else {
                try photoRepo.updateFilepath(photoId: item.photoId, filepath: target)
            }
        }
    }

    public func move(items: [RejectedMoveItem], destinationRoot: String) -> RejectedMoveResult {
        var moved: [String] = []
        var newPaths: [String] = []
        var failed: [RejectedMoveFailure] = []
        for item in items {
            do {
                let target = availableTarget(for: item, in: destinationRoot)
                try move(item, to: target)
                moved.append(item.photoId)
                newPaths.append(target)
            } catch {
                let message = String(describing: error)
                failed.append(RejectedMoveFailure(photoId: item.photoId, message: message))
            }
        }
        return RejectedMoveResult(moved: moved, newPaths: newPaths, failed: failed)
    }
}
