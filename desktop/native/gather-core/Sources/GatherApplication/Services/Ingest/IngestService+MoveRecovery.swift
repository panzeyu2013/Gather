import Darwin
import Foundation
import GatherProtocol

extension IngestService {
    /// Persist the exact mapping before publishing anything. Use the same journal URL
    /// to resume the same operation. A fresh import needs a fresh URL.
    public func executeRecoverableMove(
        sourcePaths: [String], options: IngestOptions, journalURL: URL,
        makePlan: () async throws -> IngestPlan,
        register: ([String], [String]) throws -> Set<String> = { paths, _ in Set(paths) },
        shouldCancel: () -> Bool = { false },
        onProgress: (Int, Int) -> Void = { _, _ in }
    ) async throws -> IngestResult {
        try await executeRecoverableMove(
            sourcePaths: sourcePaths, options: options, journalURL: journalURL,
            makePlan: makePlan, register: register, shouldCancel: shouldCancel,
            onProgress: onProgress, onTransition: { _, _ in })
    }

    func executeRecoverableMove(
        sourcePaths: [String], options: IngestOptions, journalURL: URL,
        makePlan: () async throws -> IngestPlan,
        register: ([String], [String]) throws -> Set<String> = { paths, _ in Set(paths) },
        shouldCancel: () -> Bool = { false },
        onProgress: (Int, Int) -> Void = { _, _ in },
        journalMustExist: Bool = false,
        expectedOperation: UUID? = nil,
        onPlanReady: (UUID) throws -> Void = { _ in },
        onTransition: @escaping (MoveIngestTransition, String) -> Void
    ) async throws -> IngestResult {
        guard options.moveInsteadOfCopy, !options.previewOnly, journalURL.isFileURL else {
            throw MoveRecoveryError("A move requires a durable local journal and move options.")
        }
        let parent = try MoveJournal.canonicalPath(journalURL.deletingLastPathComponent().path)
        let url = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent(journalURL.lastPathComponent)
        let lock = try MoveJournal.acquire(at: url, files: fileManager)
        defer { _ = close(lock) }
        let runner = MoveImport(ingest: self, event: onTransition)
        let manifest: MoveManifest
        if let saved = try MoveJournal.load(at: url) {
            guard saved.sourcePaths == sourcePaths, saved.options == options,
                  expectedOperation.map({ $0 == saved.operation }) ?? true else {
                throw MoveRecoveryError("The move journal belongs to a different request.")
            }
            manifest = saved
        } else {
            guard !journalMustExist, expectedOperation == nil else {
                throw MoveRecoveryError("Restore the original move journal before retrying: \(url.path)")
            }
            if shouldCancel() { throw CancellationError() }
            let plan = try await makePlan()
            if shouldCancel() { throw CancellationError() }
            manifest = try runner.freeze(plan, sourcePaths: sourcePaths, options: options)
            try MoveJournal.save(manifest, at: url)
            onTransition(.planSaved, url.path)
        }
        // Publish the journal identity to the job only after the journal is
        // durable, and before any photo can be published or removed.
        try onPlanReady(manifest.operation)
        return try runner.run(
            manifest, journalURL: url, register: register,
            shouldCancel: shouldCancel, onProgress: onProgress)
    }

    /// Prevent a directory scan from treating previously imported photos as new sources.
    func validateMoveSelection(_ sourcePaths: [String], options: IngestOptions) throws {
        guard options.moveInsteadOfCopy else { return }
        let destinations = try [options.destinationRoot, options.secondDestinationRoot]
            .compactMap { $0 }.map(MoveJournal.canonicalPath)
        for path in sourcePaths {
            var directory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &directory) else { continue }
            let source = try MoveJournal.canonicalPath(path)
            guard !destinations.contains(where: {
                MoveJournal.contains(source, in: $0) || (directory.boolValue && MoveJournal.contains($0, in: source))
            }) else {
                throw GatherError.invalidParameter(
                    field: "sourcePaths", reason: "move sources must not overlap either destination")
            }
        }
    }
}

private struct MoveImport {
    let ingest: IngestService
    let event: (MoveIngestTransition, String) -> Void

    private var files: FileManager { ingest.fileManager }

    func freeze(
        _ plan: IngestPlan, sourcePaths: [String], options: IngestOptions
    ) throws -> MoveManifest {
        let primaryRoot = try MoveJournal.canonicalPath(options.destinationRoot)
        let secondaryRoot = try options.secondDestinationRoot.map(MoveJournal.canonicalPath)
        let replacementRoot = try MoveJournal.canonicalPath(options.sessionSourceRoot)
        let selected = try sourcePaths.map(MoveJournal.canonicalPath)
        if let secondaryRoot,
           MoveJournal.contains(secondaryRoot, in: primaryRoot) || MoveJournal.contains(primaryRoot, in: secondaryRoot) {
            throw MoveRecoveryError("The primary and secondary move destinations overlap.")
        }
        var result = IngestResult(
            copied: [], skipped: plan.skipped, unreadable: plan.unreadable, secondCopied: [], failed: [],
            libraryDuplicates: plan.libraryDuplicates, librarySkipped: plan.librarySkipped,
            unsupportedFormats: plan.unsupportedFormats)
        var records: [MoveRecord] = []
        var proofs: [String: MoveFileProof] = [:]

        func proof(_ path: String, expected: String?) throws -> MoveFileProof {
            let snapshot: MoveFileProof
            if let cached = proofs[path] {
                snapshot = cached
                try snapshot.version.requireUnchanged(at: path)
            } else {
                snapshot = try capture(path)
                proofs[path] = snapshot
            }
            guard expected == nil || expected == snapshot.checksum else {
                throw IngestService.IngestError.fileChanged(path)
            }
            return snapshot
        }

        func record(_ item: IngestItem, wasPresent: Bool) throws -> MoveRecord {
            let selectedPhoto = try FileVersion(item.sourcePath)
            let source = try MoveJournal.canonicalPath(item.sourcePath)
            try selectedPhoto.requireUnchanged(at: source)
            guard selected.contains(where: { MoveJournal.contains(source, in: $0) }) else {
                throw MoveRecoveryError("A move source is outside the original selection: \(source)")
            }
            guard !MoveJournal.contains(source, in: primaryRoot),
                  secondaryRoot.map({ !MoveJournal.contains(source, in: $0) }) ?? true else {
                throw MoveRecoveryError("The move source is already inside a destination: \(source)")
            }
            if item.replaceExisting, options.sessionSourceRoot.isEmpty {
                throw IngestService.IngestError.outsideDestinationRoot(item.destPath)
            }
            let targetRoot = item.replaceExisting ? replacementRoot : primaryRoot

            func outputs(_ primary: String) throws -> [String] {
                // lstat rejects a final symlink even if its target is inside the root.
                _ = try FileVersion.existing(at: primary)
                let path = try MoveJournal.canonicalPath(primary)
                guard MoveJournal.contains(path, in: targetRoot), path != targetRoot else {
                    throw IngestService.IngestError.outsideDestinationRoot(primary)
                }
                guard let secondaryRoot, !item.replaceExisting else { return [path] }
                let suffix = path.dropFirst(primaryRoot.count + 1)
                let secondary = (secondaryRoot as NSString).appendingPathComponent(String(suffix))
                _ = try FileVersion.existing(at: secondary)
                let resolved = try MoveJournal.canonicalPath(secondary)
                guard MoveJournal.contains(resolved, in: secondaryRoot), resolved != secondaryRoot else {
                    throw IngestService.IngestError.outsideDestinationRoot(secondary)
                }
                return [path, resolved]
            }

            let photo = MoveArtifact(
                source: source, proof: try proof(source, expected: item.moveProof?.photoChecksum),
                destinations: try outputs(item.destPath))
            let sidecar: MoveArtifact?
            if let sidecarPath = item.sidecarPath {
                let selectedSidecar = try FileVersion(sidecarPath)
                let path = try MoveJournal.canonicalPath(sidecarPath)
                try selectedSidecar.requireUnchanged(at: path)
                guard TSPath.dirname(path) == TSPath.dirname(source),
                      TSPath.stem(path).lowercased() == TSPath.stem(source).lowercased(),
                      TSPath.extname(path).lowercased() == ".xmp" else {
                    throw MoveRecoveryError("The move sidecar does not belong to its source photo: \(path)")
                }
                sidecar = MoveArtifact(
                    source: path, proof: try proof(path, expected: item.moveProof?.sidecarChecksum),
                    destinations: try outputs(item.destSidecarPath))
            } else if wasPresent, secondaryRoot != nil,
                      let existing = try FileVersion.existing(at: item.destSidecarPath) {
                let destinations = try outputs(item.destSidecarPath)
                let path = destinations[0]
                let snapshot = try proof(path, expected: nil)
                guard snapshot.version == existing else { throw IngestService.IngestError.fileChanged(path) }
                sidecar = MoveArtifact(source: path, proof: snapshot, destinations: destinations)
            } else {
                sidecar = nil
            }
            let old = item.replaceExisting ? try capture(photo.destinations[0]) : nil
            return MoveRecord(photo: photo, sidecar: sidecar, oldDestination: old, wasPresent: wasPresent)
        }

        let existing = Dictionary(plan.existingItems.map { ($0.destPath, $0) }, uniquingKeysWith: { left, _ in left })
        let planned = plan.items.map { ($0, false) } + plan.alreadyPresent.map {
            (existing[$0] ?? IngestItem(sourcePath: $0, destPath: $0, conflict: false, size: 0), true)
        }
        for (item, wasPresent) in planned {
            if item.conflict {
                result.skipped.append(item.sourcePath)
                continue
            }
            records.append(try record(item, wasPresent: wasPresent))
        }
        var locations = records.flatMap(\.artifacts).map { TSPath.dirname($0.source) }
        locations += [primaryRoot] + (secondaryRoot.map { [$0] } ?? [])
        if records.contains(where: { $0.oldDestination != nil }) { locations.append(replacementRoot) }
        // A missing output subdirectory can be recreated on its original volume.
        // Refuse to recreate a missing external mount point on the system drive.
        let anchors = try Set(locations.map { location in
            let (ancestor, _) = try MoveJournal.existingAncestor(of: location)
            if location.hasPrefix("/Volumes/"), ancestor == "/Volumes" {
                throw MoveRecoveryError("Connect the move volume before starting: \(location)")
            }
            return ancestor
        })
        let manifest = MoveManifest(
            version: MoveManifest.format, operation: UUID(), sourcePaths: sourcePaths,
            options: options, records: records,
            directories: try anchors.sorted().map(MoveDirectoryProof.init),
            initialResult: result)
        try validate(manifest)
        return manifest
    }

    private func validate(_ manifest: MoveManifest) throws {
        let options = manifest.options
        let primary = try MoveJournal.canonicalPath(options.destinationRoot)
        let secondary = try options.secondDestinationRoot.map(MoveJournal.canonicalPath)
        let replacement = try MoveJournal.canonicalPath(options.sessionSourceRoot)
        let all = manifest.records.flatMap(\.artifacts)
        let selections: [String]?
        if let completed = manifest.completedDestinationDirectories {
            let outputDirectories = Set(all.flatMap(\.destinations).map(TSPath.dirname))
            guard completed.count == outputDirectories.count,
                  Set(completed.map(\.path)) == outputDirectories else {
                throw MoveRecoveryError("Invalid completion proof in move journal.")
            }
            try requireOriginalDestinationAnchors(manifest, parents: outputDirectories)
            for directory in completed { try directory.requireUnchanged() }
            selections = nil
        } else {
            selections = try manifest.sourcePaths.map(MoveJournal.canonicalPath)
            for directory in manifest.directories { try directory.requireUnchanged() }
        }
        let sources = Set(all.map(\.source))
        var checksums: [String: String] = [:]
        for record in manifest.records {
            if let selections, !selections.contains(where: { MoveJournal.contains(record.photo.source, in: $0) }) {
                throw MoveRecoveryError("The saved photo is outside the original selection.")
            }
            if let sidecar = record.sidecar {
                let sibling = TSPath.dirname(sidecar.source) == TSPath.dirname(record.photo.source)
                    && TSPath.stem(sidecar.source).lowercased() == TSPath.stem(record.photo.source).lowercased()
                let primarySidecar = record.wasPresent && sidecar.destinations.first == sidecar.source
                guard TSPath.extname(sidecar.source).lowercased() == ".xmp", sibling || primarySidecar else {
                    throw MoveRecoveryError("The saved sidecar is outside its planned locations.")
                }
            }
            for artifact in record.artifacts {
                let roots = record.oldDestination != nil ? [replacement] : [primary] + (secondary.map { [$0] } ?? [])
                guard artifact.destinations.count == roots.count else {
                    throw MoveRecoveryError("Invalid destinations in move journal.")
                }
                for (path, root) in zip(artifact.destinations, roots) {
                    // Path identities are rechecked before file operations below, so one
                    // conflicted item does not prevent the rest of a saved move from resuming.
                    guard path.hasPrefix(root + "/"),
                          !sources.contains(path) || artifact.source == path,
                          checksums[path] == nil || checksums[path] == artifact.proof.checksum else {
                        throw IngestService.IngestError.destinationExists(path)
                    }
                    checksums[path] = artifact.proof.checksum
                }
            }
        }
    }

    func run(
        _ manifest: MoveManifest, journalURL: URL,
        register: ([String], [String]) throws -> Set<String>,
        shouldCancel: () -> Bool, onProgress: (Int, Int) -> Void
    ) throws -> IngestResult {
        try validate(manifest)
        if let completed = manifest.completedDestinationDirectories {
            return try replayCompleted(
                manifest, directories: completed, register: register,
                shouldCancel: shouldCancel, onProgress: onProgress)
        }
        var result = manifest.initialResult
        var verified: [String: MoveFileProof] = [:]
        var published: [MoveRecord] = []
        for (index, record) in manifest.records.enumerated() {
            if shouldCancel() { return result }
            do {
                if let old = record.oldDestination {
                    if let sidecar = record.sidecar {
                        for target in sidecar.destinations {
                            try requireCanonical(target)
                            if let version = try FileVersion.existing(at: target),
                               try !matches(target, checksum: sidecar.proof.checksum, version: version) {
                                throw IngestService.IngestError.destinationExists(target)
                            }
                        }
                    }
                    try holdReplacement(record.target, old: old, new: record.photo.proof, manifest: manifest)
                }
                for artifact in record.artifacts {
                    try publish(artifact, manifest: manifest, verified: &verified)
                }
                published.append(record)
                recordPublished(record, in: &result, options: manifest.options)
            } catch {
                let originalError = error
                do {
                    if let old = record.oldDestination {
                        try restoreUnpublishedReplacement(record.target, old: old, manifest: manifest)
                    }
                    result.failed.append(ingest.failure(record.photo.source, error: originalError))
                } catch {
                    result.failed.append(ingest.failure(
                        record.photo.source, error: error, context: "无法恢复导入前的文件"))
                }
            }
            onProgress(index + 1, manifest.records.count)
        }

        if shouldCancel() { return result }
        let targets = published.map(\.target)
        let registered: Set<String>
        if targets.isEmpty {
            registered = []
        } else {
            registered = try register(targets, result.replaced)
            event(.registered, journalURL.path)
        }
        for directory in manifest.directories { try directory.requireUnchanged() }
        var finished = Set<[String]>()
        for record in published where registered.contains(record.target) {
            if shouldCancel() { return result }
            do {
                try cleanup(
                    record.photo, dependencies: record.artifacts.flatMap(\.destinations),
                    manifest: manifest, verified: verified)
                if let old = record.oldDestination {
                    try removeBackup(record.target, proof: old, manifest: manifest, verified: verified)
                }
                finished.insert([record.photo.source, record.target])
            } catch {
                result.failed.append(ingest.failure(record.photo.source, error: error, context: "清理移动源失败"))
            }
        }

        // A shared XMP is released only after all of its planned photos have been
        // registered and all sibling originals are gone, including unselected photos.
        let sidecarOwners = Dictionary(grouping: manifest.records.compactMap { record in
            record.sidecar.map { (record: record, sidecar: $0) }
        }) { $0.sidecar.source }
        for (path, owners) in sidecarOwners.sorted(by: { $0.key < $1.key }) {
            if shouldCancel() { return result }
            guard owners.allSatisfy({ finished.contains([$0.record.photo.source, $0.record.target]) }),
                  let sidecar = owners.first?.sidecar else { continue }
            do {
                let hasSibling = try files.contentsOfDirectory(atPath: TSPath.dirname(path)).contains { filename in
                    PhotoFileTypes.isSupported("." + (filename as NSString).pathExtension.lowercased())
                        && TSPath.stem(filename).lowercased() == TSPath.stem(path).lowercased()
                }
                let held = manifest.ownedPath(for: path, kind: "source")
                if try !hasSibling || exists(held) {
                    try cleanup(sidecar, dependencies: owners.flatMap { $0.record.artifacts.flatMap(\.destinations) },
                                manifest: manifest, verified: verified)
                }
            } catch {
                result.failed.append(ingest.failure(path, error: error, context: "清理共享 XMP 失败"))
            }
        }
        if result.failed.isEmpty, finished.count == manifest.records.count, !shouldCancel() {
            // Recheck the published identities before sealing. On completed replay only
            // the destination-side proofs are required, so the card may be disconnected.
            let paths = Array(verified.keys)
            try requireOutputs(paths, verified: verified)
            let outputDirectories = Set(paths.map(TSPath.dirname))
            try requireOriginalDestinationAnchors(manifest, parents: outputDirectories)
            var completed = manifest
            completed.completedDestinationDirectories = try outputDirectories
                .sorted().map(MoveDirectoryProof.init)
            try MoveJournal.save(completed, at: journalURL)
        }
        return result
    }

    private func replayCompleted(
        _ manifest: MoveManifest, directories: [MoveDirectoryProof],
        register: ([String], [String]) throws -> Set<String>,
        shouldCancel: () -> Bool, onProgress: (Int, Int) -> Void
    ) throws -> IngestResult {
        var result = manifest.initialResult
        var verified: [String: MoveFileProof] = [:]
        for (index, record) in manifest.records.enumerated() {
            if shouldCancel() { return manifest.initialResult }
            for artifact in record.artifacts {
                for path in artifact.destinations where verified[path] == nil {
                    try requireCanonical(path)
                    let proof = try capture(path)
                    guard proof.checksum == artifact.proof.checksum else {
                        throw IngestService.IngestError.checksumMismatch(path)
                    }
                    verified[path] = proof
                }
            }
            recordPublished(record, in: &result, options: manifest.options)
            onProgress(index + 1, manifest.records.count)
        }
        if shouldCancel() { return manifest.initialResult }
        // The catalog may have been restored from a backup taken before registration.
        // Even with completed filesystem evidence, do not report success until accepted.
        let targets = manifest.records.map(\.target)
        if !targets.isEmpty {
            let registered = try register(targets, result.replaced)
            guard registered.isSuperset(of: targets) else {
                throw MoveRecoveryError("Destination registration is incomplete.")
            }
        }
        try requireOriginalDestinationAnchors(manifest, parents: Set(directories.map(\.path)))
        for directory in directories { try directory.requireUnchanged() }
        try requireOutputs(Array(verified.keys), verified: verified)
        return result
    }

    private func requireOriginalDestinationAnchors(_ manifest: MoveManifest, parents: Set<String>) throws {
        var ancestors = parents
        for parent in parents {
            var path = TSPath.dirname(parent)
            while ancestors.insert(path).inserted && path != "/" {
                path = TSPath.dirname(path)
            }
        }
        for directory in manifest.directories where ancestors.contains(directory.path) {
            try directory.requireUnchanged()
        }
    }

    private func recordPublished(_ record: MoveRecord, in result: inout IngestResult, options: IngestOptions) {
        if record.wasPresent { result.alreadyPresent.append(record.target) }
        else { result.copied.append(record.target) }
        if record.photo.destinations.count == 2 { result.secondCopied.append(record.photo.destinations[1]) }
        if record.oldDestination != nil {
            result.replaced.append(record.target)
            if options.secondDestinationRoot != nil { result.secondSkipped.append(record.target) }
        }
    }

    private func publish(
        _ artifact: MoveArtifact, manifest: MoveManifest, verified: inout [String: MoveFileProof]
    ) throws {
        let held = manifest.ownedPath(for: artifact.source, kind: "source")
        for path in artifact.destinations {
            try requireCanonical(path)
            let legacy = path + ".gather-part"
            if try exists(legacy) { throw IngestService.IngestError.leftoverTransfer(legacy) }
        }
        let candidates = [artifact.source, held] + artifact.destinations
        let source = try candidates.first { path in
            guard try canonicalFile(path), let version = try FileVersion.existing(at: path) else { return false }
            if path == held || path == artifact.source && !artifact.destinations.contains(path) {
                guard version == artifact.proof.version else { return false }
            }
            return try matches(path, checksum: artifact.proof.checksum, version: version)
        }
        guard let source else { throw IngestService.IngestError.fileChanged(artifact.source) }
        let sourceVersion = try FileVersion(source)

        for target in artifact.destinations {
            let stage = manifest.ownedPath(for: target, kind: "stage")
            if let existing = try FileVersion.existing(at: target) {
                guard try matches(target, checksum: artifact.proof.checksum, version: existing) else {
                    throw IngestService.IngestError.destinationExists(target)
                }
                verified[target] = MoveFileProof(version: existing, checksum: artifact.proof.checksum)
                try discardStage(stage)
                continue
            }
            try files.createDirectory(atPath: TSPath.dirname(target), withIntermediateDirectories: true)
            try requireCanonical(target)
            try discardStage(stage)
            try sourceVersion.requireUnchanged(at: source)
            try files.copyItem(atPath: source, toPath: stage)
            let staged = try FileVersion(stage)
            guard try matches(stage, checksum: artifact.proof.checksum, version: staged) else {
                throw IngestService.IngestError.checksumMismatch(source)
            }
            try sourceVersion.requireUnchanged(at: source)
            try requireCanonical(target)
            try renameExclusively(stage, to: target)
            try staged.requireUnchanged(at: target)
            verified[target] = MoveFileProof(version: staged, checksum: artifact.proof.checksum)
            event(.outputPublished, target)
        }
    }

    private func holdReplacement(
        _ target: String, old: MoveFileProof, new: MoveFileProof, manifest: MoveManifest
    ) throws {
        try requireCanonical(target)
        let backup = manifest.ownedPath(for: target, kind: "previous")
        let legacyName = (target as NSString).lastPathComponent + ".gather-prev"
        if let legacy = try files.contentsOfDirectory(atPath: TSPath.dirname(target))
            .first(where: { $0 == legacyName || $0.hasPrefix(legacyName + "-") }) {
            throw IngestService.IngestError.leftoverReplaceBackup(
                (TSPath.dirname(target) as NSString).appendingPathComponent(legacy))
        }
        let held = try FileVersion.existing(at: backup)
        if let held {
            guard held == old.version, try matches(backup, checksum: old.checksum, version: held) else {
                throw IngestService.IngestError.fileChanged(backup)
            }
        }
        guard let current = try FileVersion.existing(at: target) else {
            if held != nil { return }
            throw IngestService.IngestError.fileChanged(target)
        }
        if try matches(target, checksum: new.checksum, version: current) { return }
        guard held == nil, current == old.version,
              try matches(target, checksum: old.checksum, version: current) else {
            throw IngestService.IngestError.destinationExists(target)
        }
        try renameExclusively(target, to: backup)
        try current.requireUnchanged(at: backup)
        event(.replacementHeld, backup)
    }

    private func restoreUnpublishedReplacement(_ target: String, old: MoveFileProof, manifest: MoveManifest) throws {
        try requireCanonical(target)
        let backup = manifest.ownedPath(for: target, kind: "previous")
        guard try !exists(target), let held = try FileVersion.existing(at: backup) else { return }
        try requireCanonical(backup)
        guard held == old.version, try matches(backup, checksum: old.checksum, version: held) else {
            throw IngestService.IngestError.fileChanged(backup)
        }
        try renameExclusively(backup, to: target)
    }

    private func cleanup(
        _ artifact: MoveArtifact, dependencies: [String],
        manifest: MoveManifest, verified: [String: MoveFileProof]
    ) throws {
        if artifact.destinations.contains(artifact.source)
            || artifact.destinations.contains(where: { verified[$0]?.version == artifact.proof.version }) { return }
        let source = artifact.source
        let held = manifest.ownedPath(for: source, kind: "source")
        try requireCanonical(source)
        try requireCanonical(held)
        try requireOutputs(dependencies, verified: verified)
        var ownsHold = false
        if try FileVersion.existing(at: held) == nil {
            guard let current = try FileVersion.existing(at: source) else { return }
            // A later file at the old name belongs to a new import, even if its bytes match.
            guard current == artifact.proof.version else { return }
            try renameExclusively(source, to: held)
            ownsHold = true
            event(.sourceHeld, held)
        }
        do {
            try artifact.proof.version.requireUnchanged(at: held)
            guard try matches(held, checksum: artifact.proof.checksum, version: artifact.proof.version) else {
                throw IngestService.IngestError.fileChanged(held)
            }
            ownsHold = true
            try requireOutputs(dependencies, verified: verified, verifyBytes: true)
            guard unlink(held) == 0 else { throw fileError(errno, path: held) }
            event(.sourceRemoved, source)
        } catch {
            if ownsHold, try !exists(source) { try renameExclusively(held, to: source) }
            throw error
        }
    }

    private func removeBackup(
        _ target: String, proof: MoveFileProof, manifest: MoveManifest, verified: [String: MoveFileProof]
    ) throws {
        let backup = manifest.ownedPath(for: target, kind: "previous")
        guard let version = try FileVersion.existing(at: backup) else { return }
        guard version == proof.version, try matches(backup, checksum: proof.checksum, version: version) else {
            throw IngestService.IngestError.fileChanged(backup)
        }
        try requireOutputs([target], verified: verified, verifyBytes: true)
        guard unlink(backup) == 0 else { throw fileError(errno, path: backup) }
    }

    private func capture(_ path: String) throws -> MoveFileProof {
        let version = try FileVersion(path)
        let checksum = try ingest.checksum(path)
        try version.requireUnchanged(at: path)
        return MoveFileProof(version: version, checksum: checksum)
    }

    private func matches(_ path: String, checksum: String, version: FileVersion) throws -> Bool {
        let actual = try ingest.checksum(path)
        try version.requireUnchanged(at: path)
        return actual == checksum
    }

    private func requireOutputs(
        _ paths: [String], verified: [String: MoveFileProof], verifyBytes: Bool = false
    ) throws {
        for path in Set(paths) {
            try requireCanonical(path)
            guard let proof = verified[path] else { throw IngestService.IngestError.fileChanged(path) }
            try proof.version.requireUnchanged(at: path)
            if verifyBytes, try !matches(path, checksum: proof.checksum, version: proof.version) {
                throw IngestService.IngestError.checksumMismatch(path)
            }
        }
    }

    private func discardStage(_ path: String) throws {
        try requireCanonical(path)
        if try FileVersion.existing(at: path) != nil, unlink(path) != 0 { throw fileError(errno, path: path) }
    }

    private func exists(_ path: String) throws -> Bool {
        try FileVersion.existing(at: path) != nil
    }

    private func canonicalFile(_ path: String) throws -> Bool {
        try MoveJournal.canonicalPath(path) == path
    }

    private func requireCanonical(_ path: String) throws {
        guard try canonicalFile(path) else { throw IngestService.IngestError.fileChanged(path) }
    }

}
