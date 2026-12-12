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

    public func move(items: [RejectedMoveItem], destinationRoot: String) -> RejectedMoveResult {
        var moved: [String] = []
        var newPaths: [String] = []
        var failed: [RejectedMoveFailure] = []
        for item in items {
            var actions: [PhotoFileAction] = []
            do {
                try fileManager.createDirectory(atPath: destinationRoot, withIntermediateDirectories: true)
                let name = (item.filepath as NSString).lastPathComponent
                let base = (name as NSString).deletingPathExtension
                let ext = (name as NSString).pathExtension
                let files = try PhotoCompanions(paths: [item.filepath], manager: fileManager)
                let sidecar = files.sidecar(for: item.filepath)
                let shares = item.sharesSidecar || files.hasSibling(of: item.filepath, excluding: [item.filepath])
                // 同名冲突：加序号；照片与 sidecar 必须同时可用，绝不覆盖也绝不让
                // sidecar 撞名导致照片已移走、元数据留在原地。
                var target = (destinationRoot as NSString).appendingPathComponent(name)
                var index = 2
                while fileManager.fileExists(atPath: target)
                    || fileManager.fileExists(atPath: TSPath.xmpSidecarPath(target)) {
                    target = (destinationRoot as NSString)
                        .appendingPathComponent(base + "-" + String(index) + "." + ext)
                    index += 1
                }
                try fileManager.moveItem(atPath: item.filepath, toPath: target)
                actions.append(PhotoFileAction(source: item.filepath, target: target, isCopy: false))

                // sidecar 必须跟着走：只移照片会把 XMP 留在原目录，元数据与照片失联。
                // 共享 sidecar（兄弟仍在工作区）必须复制：搬走会让留下的 RAW 失去 .xmp，
                // Capture One 读到的是"无元数据"。
                if let sidecar {
                    let destSidecar = (target as NSString).deletingPathExtension + ".xmp"
                    if shares {
                        try fileManager.copyItem(atPath: sidecar, toPath: destSidecar)
                    } else {
                        try fileManager.moveItem(atPath: sidecar, toPath: destSidecar)
                    }
                    actions.append(PhotoFileAction(
                        source: sidecar, target: destSidecar, isCopy: shares))
                }

                try files.moveBackups(
                    from: item.filepath, to: target, moveSidecar: !shares,
                    manager: fileManager, actions: &actions)

                if let relocate {
                    try relocate(item.photoId, item.filepath, target, shares)
                } else {
                    try photoRepo.updateFilepath(photoId: item.photoId, filepath: target)
                }
                moved.append(item.photoId)
                newPaths.append(target)
            } catch {
                // 任一步失败（含 sidecar/登记）→ 把已产生的副作用全部撤销。
                // 回滚本身失败时不能静默：文件会留在 _rejects、DB 仍指旧路径，
                // 必须把"需人工恢复"的具体路径写进失败原因。
                var rollbackErrors: [String] = []
                for action in actions.reversed() {
                    guard fileManager.fileExists(atPath: action.target) else { continue }
                    do {
                        if action.isCopy {
                            try fileManager.removeItem(atPath: action.target)
                        } else {
                            try fileManager.moveItem(atPath: action.target, toPath: action.source)
                        }
                    } catch {
                        rollbackErrors.append(
                            "\(action.target) -> \(action.isCopy ? "删除副本" : action.source): \(error)")
                    }
                }
                var message = String(describing: error)
                if !rollbackErrors.isEmpty {
                    message += "；回滚失败（文件可能留在 \(Self.folderName)，需人工恢复）："
                        + rollbackErrors.joined(separator: " | ")
                }
                failed.append(RejectedMoveFailure(photoId: item.photoId, message: message))
            }
        }
        return RejectedMoveResult(moved: moved, newPaths: newPaths, failed: failed)
    }
}
