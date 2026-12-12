// desktop/native/gather-core/Tests/GatherTestSupport/TempHygiene.swift
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 每个用例独享空目录。可用 defer 提前删除，进程正常退出时兜底清理本进程的根目录。
public func makeTempDir(prefix: String = "gather-repo-tests") throws -> String {
    try processTempRoot.get().makeDirectory(prefix: prefix).path
}

/// 创建或截断临时夹具文件。只要求关闭后立即可读，无需逐文件同步到持久存储。
public func writeTempFile(in dir: String, name: String, content: Data = Data("fake-image-bytes".utf8)) throws -> String {
    guard !dir.isEmpty, !dir.contains("\0"), !name.isEmpty, !name.contains("/"), !name.contains("\0") else {
        throw CocoaError(.fileWriteInvalidFileName)
    }
    let path = dir + "/" + name
    // 新文件只需一次 open。重写时先验证已打开的文件，再截断同一描述符，
    // 避免改写另一个夹具的硬链接，或在无读端的 FIFO 上一直等待。
    let flags = O_WRONLY | O_CLOEXEC | O_NOFOLLOW
    var descriptor = open(path, flags | O_CREAT | O_EXCL, 0o600)
    let rewriting = descriptor < 0 && errno == EEXIST
    if rewriting { descriptor = open(path, flags | O_NONBLOCK) }
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    if rewriting {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw POSIXError(.EINVAL)
        }
        try file.truncate(atOffset: 0)
    }
    try file.write(contentsOf: content)
    try file.close()
    return path
}

// Swift 只初始化一次。退出时无需锁、逐条登记或扫描其他进程共享的 TMPDIR。
private let processTempRoot: Result<TempHygiene, Error> = Result {
    let owner = try TempHygiene(parent: FileManager.default.temporaryDirectory)
    atexit { try? processTempRoot.get().sweep(environment: ProcessInfo.processInfo.environment) }
    return owner
}

package struct TempHygiene: Sendable {
    private let root: URL
    private let device: dev_t
    private let inode: ino_t
    private let pid = getpid()
    private var marker: URL { root.appendingPathComponent(".gather-temp-owner") }
    private var markerContents: Data { Data("\(pid)\n".utf8) }

    package init(parent: URL) throws {
        root = parent.appendingPathComponent("gather-repo-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileWriteUnknown)
        }
        device = info.st_dev
        inode = info.st_ino
        // 异常退出跳过 atexit。scripts/test.sh --clean-temp 可据此识别已退出的测试进程。
        try markerContents.write(to: marker, options: .withoutOverwriting)
    }

    package func makeDirectory(prefix: String) throws -> URL {
        guard !prefix.contains("/"), !prefix.contains("\0") else { throw CocoaError(.fileWriteInvalidFileName) }
        guard ownsRoot else { throw CocoaError(.fileWriteNoPermission) }
        let dir = root.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    package func sweep(environment: [String: String]) {
        for key in ["TEST_LOG", "TEST_EVENT_STREAM"] {
            if let path = environment[key], !path.isEmpty, traversesRoot(path) { return }
        }
        var info = stat()
        guard ownsRoot,
              lstat(marker.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == markerContents.count, (try? Data(contentsOf: marker)) == markerContents
        else { return }
        try? FileManager.default.removeItem(at: root)
    }

    private var ownsRoot: Bool {
        var info = stat()
        return getpid() == pid && lstat(root.path, &info) == 0 && isRoot(info)
    }

    private func isRoot(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_dev == device && info.st_ino == inode
    }

    // 逐层检查显式输出路径，既保护链接本身，也保护中间链接和最终目标的祖先。
    // 单独比较 resolvingSymlinksInPath() 会漏掉从目录内再次指向外面的链接。
    private func traversesRoot(_ path: String) -> Bool {
        var parent = path.hasPrefix("/") ? "/" : FileManager.default.currentDirectoryPath
        var remaining = Array(path.split(separator: "/").reversed())
        var links = 0
        while let component = remaining.popLast() {
            let item = (parent as NSString).appendingPathComponent(String(component))
            var info = stat()
            guard lstat(item, &info) == 0 else { return errno != ENOENT }
            if isRoot(info) { return true }
            if info.st_mode & S_IFMT == S_IFLNK {
                links += 1
                guard links <= 40, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: item)
                else { return true }
                if target.hasPrefix("/") { parent = "/" }
                remaining.append(contentsOf: target.split(separator: "/").reversed())
            } else {
                parent = item
            }
        }
        return false
    }
}
