import Foundation
import GatherPersistence
import GatherProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private enum MoveIssue: Error, CustomStringConvertible {
    case unsafe(String)
    case pending(String)
    var description: String {
        switch self {
        case .unsafe(let path): "文件已变化或无法确认归属，已停止搬迁：\(path)"
        case .pending(let path): "文件搬迁尚未完成，需人工恢复或重新启动后重试：\(path)"
        }
    }
}

struct PhotoFileAction: Codable {
    enum Kind: String, Codable { case move, copy, displace }
    let source: String
    let target: String
    let kind: Kind
    let photoId: String?
    private let original: FileVersion
    private let digest: String?
    private var installed: FileVersion?

    init(_ source: String, _ target: String, kind: Kind = .move, photoId: String? = nil) throws {
        guard let original = try FileVersion.existing(at: source), source != target else { throw MoveIssue.unsafe(source) }
        self.source = source
        self.target = target
        self.kind = kind
        self.photoId = photoId
        self.original = original
        digest = kind == .move ? nil : try FileHasher.sha256File(source)
    }

    static func displace(_ path: String) throws -> Self {
        try Self(path, path + ".gather-replaced-" + newUUIDString(), kind: .displace)
    }

    func aliases(_ other: Self) -> Bool {
        original.device == other.original.device && original.inode == other.original.inode
    }

    /// 同卷移动保留文件身份。复制或跨卷移动后先持久化新的身份，才允许后续步骤继续。
    mutating func apply(_ manager: FileManager) throws -> Bool {
        guard try FileVersion.existing(at: source) == original, try FileVersion.existing(at: target) == nil else {
            throw MoveIssue.unsafe(target)
        }
        if kind == .copy { try manager.copyItem(atPath: source, toPath: target) }
        else { try manager.moveItem(atPath: source, toPath: target) }
        guard let after = try FileVersion.existing(at: target), after.size == original.size else {
            throw MoveIssue.unsafe(target)
        }
        if kind != .copy && after.device == original.device {
            guard after == original else { throw MoveIssue.unsafe(target) }
            return false
        }
        installed = after
        return true
    }

    private func verifyTarget() throws {
        guard try FileVersion.existing(at: target) == (installed ?? original) else { throw MoveIssue.unsafe(target) }
        if let digest, try FileHasher.sha256File(target) != digest { throw MoveIssue.unsafe(target) }
    }

    func verifyCommitted() throws {
        if kind != .displace { try verifyTarget() }
    }

    func finish(_ manager: FileManager) throws {
        guard kind == .displace, try FileVersion.existing(at: target) != nil else { return }
        guard digest != nil else { throw MoveIssue.unsafe(target) }
        try verifyTarget()
        try manager.removeItem(atPath: target)
    }

    func undo(_ manager: FileManager, displaced: Self?) throws {
        let current = try FileVersion.existing(at: source)
        let dest = try FileVersion.existing(at: target)
        if current == original {
            // 尚未开始，或上次恢复已把原目标放回。
            if dest == nil || dest == displaced?.original { return }
            guard kind == .copy, installed != nil, let digest,
                  try FileHasher.sha256File(source) == digest else { throw MoveIssue.unsafe(target) }
            try verifyTarget()
            try manager.removeItem(atPath: target)
        } else {
            guard current == nil, kind != .copy else { throw MoveIssue.unsafe(source) }
            try verifyTarget()
            try manager.moveItem(atPath: target, toPath: source)
        }
    }
}

/// 每个库只有一份活动计划。文件锁覆盖计划落盘至 SQLite 提交和收尾，数据库事务内不做文件操作。
struct PhotoMoveJournal: Codable {
    private let version: Int
    private let database: FileVersion?
    private let directories: [MoveDirectoryProof]
    private(set) var actions: [PhotoFileAction]

    init(actions: [PhotoFileAction], storage: String?) throws {
        version = 1
        database = try storage.flatMap(FileVersion.existing(at:))
        directories = try Set(actions.flatMap { [TSPath.dirname($0.source), TSPath.dirname($0.target)] })
            .sorted().map(MoveDirectoryProof.init)
        self.actions = actions
        guard storage == nil || database != nil else { throw MoveIssue.unsafe(storage ?? "") }
    }

    static func location(_ storage: String) -> URL {
        let db = URL(fileURLWithPath: storage)
        return db.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(db.lastPathComponent + ".photo-move.json")
    }

    private static func locked<T>(_ storage: String?, _ body: (URL?) throws -> T) throws -> T {
        guard let storage else { return try body(nil) }
        let url = location(storage)
        let fd = try MoveJournal.acquire(at: url, files: .default)
        defer { _ = close(fd) }
        return try body(url)
    }

    func persist(to url: URL?) throws {
        if let url { try MoveJournal.save(self, at: url) }
    }

    mutating func apply(_ index: Int, to url: URL?, manager: FileManager) throws {
        if try actions[index].apply(manager) { try persist(to: url) }
    }

    /// 搬迁和恢复都以登记的原片为锚点，日志不能单独授权操作无关路径。
    private func committed(in repo: any PhotoRepository) throws -> Bool {
        let current = try Set(actions.flatMap { [TSPath.dirname($0.source), TSPath.dirname($0.target)] })
            .sorted().map(MoveDirectoryProof.init)
        guard current == directories else { throw MoveIssue.unsafe("directory") }
        let photos = actions.filter { $0.photoId != nil }
        let ids = photos.compactMap(\.photoId)
        guard !ids.isEmpty, ids.count <= PhotoFileOpsService.maxItems,
              Set(ids).count == ids.count, Set(actions.map(\.target)).count == actions.count else {
            throw MoveIssue.unsafe("journal")
        }
        let paths = Dictionary(uniqueKeysWithValues: try repo.getLookupByIds(ids).map { ($0.id, $0.filepath) })
        var committed = 0
        var targets = Set<String>()
        for photo in photos {
            guard photo.kind == .move, let id = photo.photoId, let actual = paths[id],
                  actual == photo.source || actual == photo.target else { throw MoveIssue.unsafe(photo.source) }
            if actual == photo.target { committed += 1 }
            targets.insert(photo.target)
            targets.insert(TSPath.xmpSidecarPath(photo.target))
        }
        for action in actions {
            guard [action.source, action.target].allSatisfy({
                $0.hasPrefix("/") && !$0.contains("\0") && !$0.split(separator: "/").contains("..")
            }) else { throw MoveIssue.unsafe(action.source) }
            if action.photoId != nil { continue }
            if action.kind == .displace {
                // 大小写别名、硬链接或目录别名可能把原片本身当作“待替换目标”。
                guard !actions.contains(where: { $0.kind != .displace && action.aliases($0) }) else {
                    throw MoveIssue.unsafe(action.source)
                }
                let prefix = action.source + ".gather-replaced-"
                let xmp = (action.source as NSString).pathExtension.lowercased() == "xmp"
                guard targets.contains(action.source) || (xmp && targets.contains(TSPath.xmpSidecarPath(action.source))),
                      action.target.hasPrefix(prefix), UUID(uuidString: String(action.target.dropFirst(prefix.count))) != nil
                else { throw MoveIssue.unsafe(action.target) }
            } else {
                guard photos.contains(where: { photo in
                    let old = TSPath.xmpSidecarPath(photo.source), new = TSPath.xmpSidecarPath(photo.target)
                    if XMPBackupNaming.fold(action.source) == XMPBackupNaming.fold(old) {
                        return action.target == new
                    }
                    guard action.kind == .move else { return false }
                    return [(old, new), (photo.source, photo.target)].contains { from, to in
                        action.target != action.source && XMPBackupNaming.relocated(
                            backupPath: action.source, oldXMPPath: from, newXMPPath: to) == action.target
                    }
                }) else { throw MoveIssue.unsafe(action.source) }
            }
        }
        guard committed == 0 || committed == ids.count else { throw MoveIssue.unsafe("journal") }
        return committed > 0
    }

    private func rollback(_ manager: FileManager) throws {
        let displaced = actions.filter { $0.kind == .displace }
        var firstError: Error?
        for action in actions.reversed() {
            do { try action.undo(manager, displaced: displaced.first { $0.source == action.target }) }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    static func execute(
        _ actions: [PhotoFileAction], repo: any PhotoRepository, manager: FileManager = .default,
        commit: () throws -> Void
    ) throws {
        let storage = repo.photoStoragePath
        try locked(storage) { url in
            if let url, try FileVersion.existing(at: url.path) != nil { throw MoveIssue.pending(url.path) }
            var plan = try Self(actions: actions, storage: storage)
            guard try !plan.committed(in: repo) else { throw MoveIssue.unsafe("journal") }
            let displaced = Set(actions.filter { $0.kind == .displace }.map(\.source))
            for action in actions where !displaced.contains(action.target) {
                guard try FileVersion.existing(at: action.target) == nil else { throw MoveIssue.unsafe(action.target) }
            }
            try plan.persist(to: url)
            do {
                for index in actions.indices { try plan.apply(index, to: url, manager: manager) }
                try commit()
            } catch {
                do {
                    // 提交返回异常时也先核实状态，不能让已经提交的照片回到旧路径。
                    guard try !plan.committed(in: repo) else { throw MoveIssue.pending(url?.path ?? "") }
                    try plan.rollback(manager)
                    if let url { try manager.removeItem(at: url) }
                } catch {
                    throw MoveIssue.pending("\(url?.path ?? "") \(error)")
                }
                throw error
            }
            // 事务已提交。收尾出错后只能保留计划重试，不能再把照片搬回去。
            do {
                if !displaced.isEmpty {
                    for action in plan.actions { try action.verifyCommitted() }
                    for action in plan.actions { try action.finish(manager) }
                }
                if let url { try manager.removeItem(at: url) }
            } catch {
                GatherLogger.log("file move cleanup pending: \(error)", level: .warn)
            }
        }
    }

    static func recover(_ repo: any PhotoRepository) throws {
        guard let storage = repo.photoStoragePath else { return }
        try locked(storage) { url in
            guard let url, let version = try FileVersion.existing(at: url.path) else { return }
            let plan = try JSONValueCoding.decoder.decode(Self.self, from: Data(contentsOf: url))
            guard try FileVersion(url.path) == version else { throw MoveIssue.unsafe(url.path) }
            guard plan.version == 1, let db = try FileVersion.existing(at: storage),
                  db.device == plan.database?.device, db.inode == plan.database?.inode,
                  db.birthSeconds == plan.database?.birthSeconds, db.birthNanoseconds == plan.database?.birthNanoseconds else {
                throw MoveIssue.unsafe(storage)
            }
            let manager = FileManager.default
            if try plan.committed(in: repo) {
                for action in plan.actions { try action.verifyCommitted() }
                for action in plan.actions { try action.finish(manager) }
            } else {
                try plan.rollback(manager)
            }
            try manager.removeItem(at: url)
        }
    }
}

extension PhotoFileOpsService {
    /// 启动时在扫描、写回和维护之前调用。返回待人工核对的记录位置。
    public static func recoverMoves(photoRepo: any PhotoRepository) -> String? {
        do { try PhotoMoveJournal.recover(photoRepo) }
        catch {
            GatherLogger.log("file move recovery paused: \(error)", level: .warn)
            return photoRepo.photoStoragePath.map { PhotoMoveJournal.location($0).path }
        }
        return nil
    }
}
