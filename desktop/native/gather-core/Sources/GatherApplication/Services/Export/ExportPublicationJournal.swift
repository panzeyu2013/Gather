import Darwin
import Foundation
import GatherPersistence

struct ExportCheckpointError: LocalizedError {
    let cause: any Error

    var errorDescription: String? { cause.localizedDescription }
}

/// The prepared image digest is durable before its path becomes visible. A log
/// keeps publication linear in the number of files while the catalog checkpoint
/// continues to batch progress and completed-photo updates.
final class ExportPublicationJournal {
    private struct Entry: Codable {
        let photoId: String
        let name: String
        let digest: String
    }

    private let url: URL
    private let file: FileHandle
    private var entries: [String: Entry] = [:]

    init(destination: URL, runID: String) throws {
        let key = SHA256.hash(Data(runID.utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
        url = destination.appendingPathComponent(".gather-export-\(key).journal")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw posixError(errno, path: url.path) }
        file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0,
              fstat(descriptor, &info) == 0 else { throw posixError(errno, path: url.path) }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw ExportServiceError.exportPathInvalid
        }

        let bytes = try file.readToEnd() ?? Data()
        // A process can die before the final append completes. An entry without
        // its newline never authorized publishing, so discard that suffix.
        let length = bytes.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        if length != bytes.count { try file.truncate(atOffset: UInt64(length)) }
        let decoder = JSONDecoder()
        for line in bytes.prefix(length).split(separator: 0x0A) {
            let entry = try decoder.decode(Entry.self, from: line)
            entries[entry.photoId] = entry
        }
        try file.seek(toOffset: UInt64(length))
    }

    func digest(photoId: String, name: String) -> String? {
        guard let entry = entries[photoId], entry.name == name else { return nil }
        return entry.digest
    }

    func stagingURL(for output: URL, name: String) -> URL {
        let job = url.deletingPathExtension().lastPathComponent
        let pathHash = SHA256.hash(Data(name.utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
        return output.deletingLastPathComponent().appendingPathComponent("\(job)-\(pathHash).part")
    }

    func record(photoId: String, name: String, digest: String) throws {
        let entry = Entry(photoId: photoId, name: name, digest: digest)
        var bytes = try JSONEncoder().encode(entry)
        bytes.append(0x0A)
        let offset = try file.offset()
        do {
            try file.write(contentsOf: bytes)
            try file.synchronize()
        } catch {
            // A failed append cannot authorize publication. Keep the preceding
            // records readable if the caller can still process other inputs.
            try? file.truncate(atOffset: offset)
            try? file.seek(toOffset: offset)
            throw error
        }
        entries[photoId] = entry
    }

    /// Called only after the latest destination/digest map is committed.
    func discard() {
        var current = stat()
        var opened = stat()
        if lstat(url.path, &current) == 0, fstat(file.fileDescriptor, &opened) == 0,
           current.st_dev == opened.st_dev, current.st_ino == opened.st_ino {
            _ = unlink(url.path)
        }
    }
}

private func posixError(_ code: Int32, path: String) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
}
