// 摄取、图库迁移和导出共用的文件版本、目录身份和搬迁日志原语。
import Darwin
import Foundation
import GatherProtocol

struct FileVersion: Codable, Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let birthSeconds: Int
    let birthNanoseconds: Int

    static func existing(at path: String) throws -> FileVersion? {
        do {
            return try FileVersion(path)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
    }

    init(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw fileError(errno, path: path) }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw fileError(EINVAL, path: path)
        }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

func fileError(_ error: Int32, path: String) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(error), userInfo: [NSFilePathErrorKey: path])
}

struct MoveRecoveryError: Error, LocalizedError, CustomStringConvertible, CodedError {
    let detail: String

    init(_ detail: String) { self.detail = detail }

    var code: GatherErrorCode { .INGEST_TRANSFER_FAILED }
    var description: String { detail }
    var errorDescription: String? { detail }
}

struct MoveDirectoryProof: Codable, Equatable {
    let path: String
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init(path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw fileError(errno, path: path) }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw fileError(ENOTDIR, path: path) }
        self.path = path
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }

    func requireUnchanged() throws {
        guard try MoveJournal.canonicalPath(path) == path, try MoveDirectoryProof(path: path) == self else {
            throw MoveRecoveryError("Reconnect the original move volume or restore its directory: \(path)")
        }
    }
}

enum MoveJournal {
    static func contains(_ path: String, in root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? root : root + "/")
    }

    /// macOS 上 Foundation 可把 /private/var 简写为 /var。父目录统一用 realpath，
    /// 日志本身仍须拒绝符号链接。锁文件不能删除，其他进程可能已经打开它。
    static func acquire(at requested: URL, files: FileManager) throws -> (url: URL, fd: Int32) {
        let parent = try canonicalPath(requested.deletingLastPathComponent().path)
        let url = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent(requested.lastPathComponent, isDirectory: false)
        let lock = url.appendingPathExtension("lock").path
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        guard try canonicalPath(url.path) == url.path else {
            throw MoveRecoveryError("The move journal path resolves to a different location.")
        }
        let fd = open(lock, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw fileError(errno, path: lock) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            _ = close(fd)
            throw MoveRecoveryError("This move is already running in another process.")
        }
        return (url, fd)
    }

    static func save(_ manifest: some Encodable, at url: URL) throws {
        try JSONValueCoding.encoder.encode(manifest).write(to: url, options: .atomic)
        try synchronize(url)
    }

    static func synchronize(_ url: URL) throws {
        try syncDescriptor(at: url.path)
        try syncDescriptor(at: url.deletingLastPathComponent().path)
    }

    private static func syncDescriptor(at path: String) throws {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw fileError(errno, path: path) }
        defer { _ = close(fd) }
        guard fsync(fd) == 0 else { throw fileError(errno, path: path) }
    }

    /// Resolve the deepest existing ancestor before appending any missing suffix.
    /// Foundation's URL resolver alone can leave an absent leaf under a symlink.
    static func canonicalPath(_ path: String) throws -> String {
        let (ancestor, missing) = try existingAncestor(of: path)
        return missing.reversed().reduce(ancestor) {
            ($0 as NSString).appendingPathComponent($1)
        }
    }

    static func existingAncestor(of path: String) throws -> (String, [String]) {
        var ancestor = path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
        while ancestor.count > 1, ancestor.hasSuffix("/") { ancestor.removeLast() }
        var missing: [String] = []
        var info = stat()
        while lstat(ancestor, &info) != 0 {
            let code = errno
            guard code == ENOENT, ancestor != "/" else { throw fileError(code, path: ancestor) }
            let name = (ancestor as NSString).lastPathComponent
            guard name != ".", name != ".." else { throw fileError(ENOENT, path: path) }
            missing.append(name)
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        guard let resolved = realpath(ancestor, nil) else { throw fileError(errno, path: ancestor) }
        defer { free(resolved) }
        return (String(cString: resolved), missing)
    }
}
