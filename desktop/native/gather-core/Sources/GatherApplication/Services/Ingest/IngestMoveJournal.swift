import CryptoKit
import Darwin
import Foundation
import GatherProtocol

enum MoveIngestTransition {
    case planSaved, replacementHeld, outputPublished, registered, sourceHeld, sourceRemoved
}

struct MoveRecoveryError: Error, LocalizedError, CustomStringConvertible, CodedError {
    let detail: String

    init(_ detail: String) { self.detail = detail }

    var code: GatherErrorCode { .INGEST_TRANSFER_FAILED }
    var description: String { detail }
    var errorDescription: String? { detail }
}

struct MoveFileProof: Codable, Equatable {
    let version: FileVersion
    let checksum: String
}

struct MoveArtifact: Codable {
    let source: String
    let proof: MoveFileProof
    /// Primary first, optional secondary second. Paths are fixed before publication.
    let destinations: [String]
}

struct MoveRecord: Codable {
    let photo: MoveArtifact
    let sidecar: MoveArtifact?
    let oldDestination: MoveFileProof?
    let wasPresent: Bool

    var artifacts: [MoveArtifact] { [photo] + (sidecar.map { [$0] } ?? []) }
    var target: String { photo.destinations[0] }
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

struct MoveManifest: Codable {
    static let format = 1
    let version: Int
    let operation: UUID
    let sourcePaths: [String]
    let options: IngestOptions
    let records: [MoveRecord]
    let directories: [MoveDirectoryProof]
    let initialResult: IngestResult
    /// Present only after registration and all applicable source cleanup have finished.
    /// These proofs cover the output directories needed to replay a completed operation.
    var completedDestinationDirectories: [MoveDirectoryProof]? = nil

    func ownedPath(for path: String, kind: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
        let name = ".gather-move-\(operation.uuidString.lowercased())-\(kind)-\(digest)"
        return (TSPath.dirname(path) as NSString).appendingPathComponent(name)
    }
}

enum MoveJournal {
    static func contains(_ path: String, in root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? root : root + "/")
    }

    /// Never unlink the lock file. Another process may already have opened it.
    static func acquire(at url: URL, files: FileManager) throws -> Int32 {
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
        return fd
    }

    static func load(at url: URL) throws -> MoveManifest? {
        guard let version = try FileVersion.existing(at: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        try version.requireUnchanged(at: url.path)
        let manifest = try JSONValueCoding.decoder.decode(MoveManifest.self, from: data)
        guard manifest.version == MoveManifest.format else {
            throw MoveRecoveryError("Unsupported move journal version.")
        }
        try synchronize(url)
        return manifest
    }

    static func save(_ manifest: MoveManifest, at url: URL) throws {
        try JSONValueCoding.encoder.encode(manifest).write(to: url, options: .atomic)
        try synchronize(url)
    }

    private static func synchronize(_ url: URL) throws {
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
