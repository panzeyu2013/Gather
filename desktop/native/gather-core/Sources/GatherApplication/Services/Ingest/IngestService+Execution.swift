import Darwin
import Foundation
import GatherProtocol

extension IngestService {
    public func execute(
        _ plan: IngestPlan,
        options: IngestOptions,
        shouldCancel: () -> Bool = { false },
        onProgress: (_ completed: Int, _ total: Int) -> Void = { _, _ in }
    ) -> IngestResult {
        var result = IngestResult(
            copied: [], skipped: plan.skipped, unreadable: plan.unreadable, secondCopied: [], failed: [],
            libraryDuplicates: plan.libraryDuplicates, librarySkipped: plan.librarySkipped,
            unsupportedFormats: plan.unsupportedFormats)
        let existingByDestination = Dictionary(
            plan.existingItems.map { ($0.destPath, $0) }, uniquingKeysWith: { first, _ in first })
        let existing = plan.alreadyPresent.map { path in
            existingByDestination[path] ?? IngestItem(sourcePath: path, destPath: path, conflict: false, size: 0)
        }
        let items = plan.items + existing
        var photoSources: [MoveCleanup] = []
        var sidecarSources: [String: MoveCleanup] = [:]
        for (index, item) in items.enumerated() {
            if shouldCancel() { break }
            let alreadyPresent = index >= plan.items.count
            if item.conflict {
                result.skipped.append(item.sourcePath)
            } else {
                do {
                    let copies = try executeItem(item, existing: alreadyPresent, options: options)
                    if !copies.photo.published {
                        result.alreadyPresent.append(item.destPath)
                    } else {
                        result.copied.append(item.destPath)
                    }
                    if let second = copies.second {
                        result.secondCopied.append(second)
                    }
                    if item.replaceExisting {
                        result.replaced.append(item.destPath)
                        if options.secondDestinationRoot != nil {
                            result.secondSkipped.append(item.destPath)
                        }
                    }
                    if options.moveInsteadOfCopy {
                        photoSources.append(MoveCleanup(copy: copies.photo, required: copies.all))
                        if let sidecar = copies.sidecar {
                            sidecarSources[sidecar.source] = MoveCleanup(copy: sidecar, required: copies.all)
                        }
                    }
                } catch {
                    result.failed.append(failure(item.sourcePath, error: error))
                }
            }
            onProgress(index + 1, items.count)
        }
        // The move-only low-level path retains originals until their full set of copies exists.
        // Keep shared XMP when an unselected, failed or cancelled sibling still needs it.
        for copy in photoSources {
            removeMovedSource(copy, failures: &result.failed)
        }
        let sidecarsByParent = Dictionary(grouping: sidecarSources.values) {
            TSPath.dirname(TSPath.resolve($0.copy.source))
        }
        for (parent, sidecars) in sidecarsByParent.sorted(by: { $0.key < $1.key }) {
            do {
                let remainingStems = Set(try fileManager.contentsOfDirectory(atPath: parent)
                    .filter { PhotoFileTypes.supportedExtensions.contains("." + ($0 as NSString).pathExtension.lowercased()) }
                    .map { TSPath.stem($0).lowercased() })
                for sidecar in sidecars.sorted(by: { $0.copy.source < $1.copy.source })
                    where !remainingStems.contains(TSPath.stem(sidecar.copy.source).lowercased()) {
                    removeMovedSource(sidecar, failures: &result.failed)
                }
            } catch {
                result.failed.append(failure(parent, error: error, context: "导入已落地，无法检查共享 XMP 源文件"))
            }
        }
        return result
    }

    private func executeItem(
        _ item: IngestItem, existing: Bool, options: IngestOptions
    ) throws -> (photo: VerifiedCopy, sidecar: VerifiedCopy?, second: String?, all: [VerifiedCopy]) {
        let root = item.replaceExisting ? options.sessionSourceRoot : options.destinationRoot
        try requireDestination(item.destPath, inside: root)
        let moveProof = options.moveInsteadOfCopy ? item.moveProof : nil
        let recoveringMove = moveProof != nil && !pathExists(item.sourcePath)
        let photoSource = recoveringMove ? item.destPath : item.sourcePath
        var copies: [VerifiedCopy] = []
        var replaceBackup: (path: String, version: FileVersion)?

        // Mutations are tracked by their published file identity so a concurrent writer's
        // file can never be mistaken for the one this item should roll back.
        func copy(
            _ source: String, to destination: String, reuse: Bool = true, checksum: String? = nil
        ) throws -> VerifiedCopy {
            let output = try transfer(source, to: destination,
                verify: options.verifyChecksum || options.moveInsteadOfCopy, reuse: reuse, expectedChecksum: checksum)
            copies.append(output)
            return output
        }

        do {
            if item.replaceExisting {
                try rejectLegacyStage(for: item.destPath)
                if let leftover = try firstLeftoverReplaceBackup(for: item.destPath) {
                    throw IngestError.leftoverReplaceBackup(leftover)
                }
                if !recoveringMove {
                    let original = try FileVersion(item.destPath)
                    guard try FileVersion(item.sourcePath) != original else {
                        throw IngestError.destinationExists(item.destPath)
                    }
                    let backup = item.destPath + ".gather-prev-" + UUID().uuidString.lowercased()
                    try renameExclusively(item.destPath, to: backup)
                    let backedUp = try FileVersion(backup)
                    replaceBackup = (backup, backedUp)
                    guard original == backedUp else { throw IngestError.fileChanged(item.destPath) }
                }
            }
            let reusePublishedCopies = existing || recoveringMove || (options.moveInsteadOfCopy && !item.replaceExisting)
            let photo = try copy(
                photoSource, to: item.destPath, reuse: reusePublishedCopies, checksum: moveProof?.photoChecksum)
            var sidecar: VerifiedCopy?
            let primarySidecar = item.destSidecarPath
            if let sourceSidecar = item.sidecarPath, pathExists(sourceSidecar) {
                try requireDestination(primarySidecar, inside: root)
                sidecar = try copy(sourceSidecar, to: primarySidecar, checksum: moveProof?.sidecarChecksum)
            } else if let sidecarChecksum = moveProof?.sidecarChecksum {
                try requireDestination(primarySidecar, inside: root)
                _ = try copy(primarySidecar, to: primarySidecar, checksum: sidecarChecksum)
            } else if options.moveInsteadOfCopy, let missingSidecar = item.sidecarPath {
                throw IngestError.fileChanged(missingSidecar)
            }
            var second: String?
            if let secondRoot = options.secondDestinationRoot, !item.replaceExisting {
                let target = try secondDestinationPath(
                    for: item.destPath, destinationRoot: options.destinationRoot, secondRoot: secondRoot)
                try requireDestination(target, inside: secondRoot)
                let secondPhoto = try copy(item.destPath, to: target, reuse: reusePublishedCopies)
                if secondPhoto.published { second = target }
                if (item.sidecarPath != nil || existing), pathExists(primarySidecar) {
                    try requireDestination(primarySidecar, inside: root)
                    let targetSidecar = (target as NSString).deletingPathExtension + ".xmp"
                    try requireDestination(targetSidecar, inside: secondRoot)
                    _ = try copy(primarySidecar, to: targetSidecar)
                }
            }
            if let backup = replaceBackup {
                // Another writer may have replaced the new path while it was copied.
                try photo.destinationVersion.requireUnchanged(at: item.destPath)
                try removeUnchanged(backup.path, version: backup.version)
            }
            return (photo, sidecar, second, copies)
        } catch {
            var errors: [String] = []
            for output in copies.reversed() where output.published && pathExists(output.destination) {
                do {
                    try removeUnchanged(output.destination, version: output.destinationVersion)
                } catch {
                    errors.append("\(output.destination): \(error)")
                }
            }
            if let backup = replaceBackup {
                do {
                    // A stale/concurrent destination must never be removed to restore the old one.
                    try backup.version.requireUnchanged(at: backup.path)
                    try renameExclusively(backup.path, to: item.destPath)
                } catch {
                    errors.append("\(backup.path) -> \(item.destPath): \(error)")
                }
            }
            if errors.isEmpty { throw error }
            throw RollbackFailure(cause: error, details: errors)
        }
    }

    /// Copies into an exclusively owned staging directory on the destination volume.
    /// A process interruption can leave a staged copy, but the original is still available.
    private func transfer(
        _ source: String, to destination: String, verify: Bool, reuse: Bool, expectedChecksum: String?
    ) throws -> VerifiedCopy {
        try rejectLegacyStage(for: destination)
        let sourceVersion = try FileVersion(source)
        if pathExists(destination) {
            guard reuse else { throw IngestError.destinationExists(destination) }
            let destinationVersion = try FileVersion(destination)
            if sourceVersion != destinationVersion || expectedChecksum != nil {
                let sourceChecksum = try checksum(source)
                if let expectedChecksum, sourceChecksum != expectedChecksum {
                    throw IngestError.checksumMismatch(source)
                }
                if sourceVersion != destinationVersion {
                    guard sourceVersion.size == destinationVersion.size,
                          try sourceChecksum == checksum(destination) else {
                        throw IngestError.destinationExists(destination)
                    }
                }
                try sourceVersion.requireUnchanged(at: source)
                try destinationVersion.requireUnchanged(at: destination)
            }
            return VerifiedCopy(source: source, sourceVersion: sourceVersion,
                destination: destination, destinationVersion: destinationVersion, published: false)
        }
        let parent = TSPath.dirname(destination)
        try fileManager.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let stage = try makeStagingDirectory(in: parent)
        defer {
            do {
                try fileManager.removeItem(atPath: stage)
            } catch {
                GatherLogger.log("Failed to clean up an ingest copy stage: \(error)", level: .warn)
            }
        }
        let stagedFile = (stage as NSString).appendingPathComponent("payload.gather-part")
        try fileManager.copyItem(atPath: source, toPath: stagedFile)
        let stagedVersion = try FileVersion(stagedFile)
        guard sourceVersion.size == stagedVersion.size else {
            throw IngestError.checksumMismatch(source)
        }
        if verify {
            let sourceChecksum = try expectedChecksum ?? checksum(source)
            guard try sourceChecksum == checksum(stagedFile) else {
                throw IngestError.checksumMismatch(source)
            }
        }
        try sourceVersion.requireUnchanged(at: source)
        try renameExclusively(stagedFile, to: destination)
        return VerifiedCopy(source: source, sourceVersion: sourceVersion,
            destination: destination, destinationVersion: stagedVersion, published: true)
    }

    private func removeMovedSource(_ cleanup: MoveCleanup, failures: inout [IngestFailure]) {
        let copy = cleanup.copy
        // The same path (or filesystem object on a case-insensitive volume) may have
        // been explicitly selected as both source and destination. It must not be removed.
        guard copy.sourceVersion != copy.destinationVersion else { return }
        do {
            try removeUnchanged(copy.source, version: copy.sourceVersion) {
                for prerequisite in cleanup.required {
                    try prerequisite.destinationVersion.requireUnchanged(at: prerequisite.destination)
                }
            }
        } catch {
            failures.append(failure(copy.source, error: error, context: "导入已落地，清理源文件失败"))
        }
    }

    private func removeUnchanged(
        _ path: String, version: FileVersion, beforeRemoving: () throws -> Void = {}
    ) throws {
        try version.requireUnchanged(at: path)
        let stage = try makeStagingDirectory(in: TSPath.dirname(TSPath.resolve(path)))
        // An occupied stage is kept if restoration fails.
        defer { _ = rmdir(stage) }
        let held = (stage as NSString).appendingPathComponent("payload.gather-part")
        do {
            // Validate the claimed object before unlinking it. If another writer
            // replaced it, restore it or retain its recovery path.
            try renameExclusively(path, to: held)
            try version.requireUnchanged(at: held)
            try beforeRemoving()
            try fileManager.removeItem(atPath: held)
        } catch {
            if pathExists(held) {
                do {
                    try renameExclusively(held, to: path)
                } catch let restoreError {
                    throw RollbackFailure(cause: error, details: ["\(held) -> \(path): \(restoreError)"])
                }
            }
            throw error
        }
    }

    private func makeStagingDirectory(in parent: String) throws -> String {
        let path = (parent as NSString).appendingPathComponent(".gather-part-" + UUID().uuidString.lowercased())
        try fileManager.createDirectory(atPath: path, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        return path
    }

    private func requireDestination(_ path: String, inside root: String) throws {
        guard !root.isEmpty, Self.isWithin(path, root: root) else {
            throw IngestError.outsideDestinationRoot(path)
        }
    }

    private func rejectLegacyStage(for destination: String) throws {
        let legacy = destination + ".gather-part"
        if pathExists(legacy) { throw IngestError.leftoverTransfer(legacy) }
    }

    private func firstLeftoverReplaceBackup(for destination: String) throws -> String? {
        let directory = TSPath.dirname(destination)
        let prefix = (destination as NSString).lastPathComponent + ".gather-prev"
        guard pathExists(directory) else { return nil }
        let entry = try fileManager.contentsOfDirectory(atPath: directory).sorted().first {
            $0 == prefix || $0.hasPrefix(prefix + "-")
        }
        return entry.map { (directory as NSString).appendingPathComponent($0) }
    }

    private func secondDestinationPath(for dest: String, destinationRoot: String, secondRoot: String) throws -> String {
        let root = (destinationRoot as NSString).standardizingPath
        let target = (dest as NSString).standardizingPath
        guard target.hasPrefix(root + "/") else {
            throw IngestError.outsideDestinationRoot(dest)
        }
        return (secondRoot as NSString).appendingPathComponent(String(target.dropFirst(root.count + 1)))
    }

    func failure(_ path: String, error: any Error, context: String? = nil) -> IngestFailure {
        let message = context.map { "\($0)：\(error)" } ?? String(describing: error)
        let code = (error as? any CodedError)?.code ?? .INGEST_TRANSFER_FAILED
        return IngestFailure(sourcePath: path, message: message, code: code.rawValue,
            retryable: code != .INGEST_DESTINATION_EXISTS && code != .INGEST_PATH_INVALID)
    }
}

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

    func requireUnchanged(at path: String) throws {
        guard self == (try? FileVersion(path)) else { throw IngestService.IngestError.fileChanged(path) }
    }
}

private struct VerifiedCopy {
    let source: String
    let sourceVersion: FileVersion
    let destination: String
    let destinationVersion: FileVersion
    let published: Bool
}

private struct MoveCleanup {
    let copy: VerifiedCopy
    let required: [VerifiedCopy]
}

private struct RollbackFailure: CustomStringConvertible, CodedError {
    let cause: any Error
    let details: [String]

    var code: GatherErrorCode { (cause as? any CodedError)?.code ?? .INGEST_TRANSFER_FAILED }
    var description: String {
        "\(cause)；回滚失败（请人工确认保留的文件）：\(details.joined(separator: " | "))"
    }
}

private func pathExists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

func renameExclusively(_ source: String, to destination: String) throws {
    guard renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 else {
        let failure = errno
        if failure == EEXIST { throw IngestService.IngestError.destinationExists(destination) }
        // Some external filesystems do not implement RENAME_EXCL. Foundation's
        // move operation retains the existing no-overwrite contract on those volumes.
        if failure == ENOTSUP {
            try FileManager.default.moveItem(atPath: source, toPath: destination)
            return
        }
        throw fileError(failure, path: source)
    }
}

func fileError(_ error: Int32, path: String) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(error), userInfo: [NSFilePathErrorKey: path])
}
