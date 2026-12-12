import Foundation
import GatherProtocol

/// 外部编辑器可能原子换入同大小文件，或在修改后恢复原 mtime。
/// 指纹格式仍用毫秒，写入前另比对文件身份与纳秒级修改、状态变更时间。
struct MetadataFileRevision: Equatable {
    let size: Int64
    private let device: UInt64
    private let inode: UInt64
    private let modifiedSeconds: Int64
    private let modifiedNanos: Int64
    private let changedSeconds: Int64
    private let changedNanos: Int64

    var mtimeMs: Double { Double(modifiedSeconds) * 1000 + Double(modifiedNanos) / 1_000_000 }

    init?(handle: FileHandle) {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
        self.init(info)
    }

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        self.init(info)
    }

    private init?(_ info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        size = Int64(info.st_size)
        device = UInt64(truncatingIfNeeded: info.st_dev)
        inode = UInt64(info.st_ino)
        #if canImport(Glibc)
        let (mtime, ctime) = (info.st_mtim, info.st_ctim)
        #else
        let (mtime, ctime) = (info.st_mtimespec, info.st_ctimespec)
        #endif
        modifiedSeconds = Int64(mtime.tv_sec)
        modifiedNanos = Int64(mtime.tv_nsec)
        changedSeconds = Int64(ctime.tv_sec)
        changedNanos = Int64(ctime.tv_nsec)
    }

    func requireUnchanged(at path: String) throws {
        guard Self(path: path) == self else {
            throw EmbeddedSessionError.externalConflict("source changed before replace")
        }
    }
}

/// 记录本次操作产生的备份和临时文件。替换或清理前再确认文件身份。
struct MetadataFileSnapshot: Sendable {
    let path: String
    let revision: MetadataFileRevision

    init(_ path: String) throws {
        guard let revision = MetadataFileRevision(path: path) else { throw CocoaError(.fileReadUnknown) }
        self.path = path
        self.revision = revision
    }

    init(temporary: String, synchronize: Bool = true, write: (FileHandle) throws -> Void) throws {
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL, 0o666)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var written: MetadataFileRevision?
        do {
            try write(handle)
            if synchronize { try handle.synchronize() }
            guard let revision = MetadataFileRevision(handle: handle) else { throw CocoaError(.fileWriteUnknown) }
            written = revision
            try handle.close()
            self.path = temporary
            self.revision = revision
        } catch {
            let owned = written ?? MetadataFileRevision(handle: handle)
            if let owned, owned == MetadataFileRevision(path: temporary) { unlink(temporary) }
            closeQuietly(handle)
            throw error
        }
    }

    func requireUnchanged() throws { try revision.requireUnchanged(at: path) }

    func discard() {
        guard MetadataFileRevision(path: path) == revision else { return }
        if unlink(path) != 0 && errno != ENOENT {
            GatherLogger.log("metadata temporary file cleanup failed (errno=\(errno))", level: .warn)
        }
    }

    /// 已存在的目标沿用原权限、ACL 和扩展属性。新建目标拒绝覆盖中途出现的文件。
    func install(at path: String, replacing revision: MetadataFileRevision?) throws {
        try requireUnchanged()
        let temporary = self.path
        if let revision {
            try revision.requireUnchanged(at: path)
            _ = try FileManager.default.replaceItemAt(
                URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: temporary))
        } else {
            var info = stat()
            guard lstat(path, &info) != 0 && errno == ENOENT else {
                throw EmbeddedSessionError.externalConflict("target appeared before install")
            }
            try FileManager.default.moveItem(atPath: temporary, toPath: path)
        }
    }
}
