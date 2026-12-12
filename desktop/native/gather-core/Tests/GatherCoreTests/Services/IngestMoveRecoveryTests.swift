// desktop/native/gather-core/Tests/GatherCoreTests/Services/IngestMoveRecoveryTests.swift
// Recovery across independent service instances. Crash regression also exercises
// this same API in separate processes using real SIGKILL.
import Darwin
import Foundation
import GatherProtocol
import GatherTestSupport
import Testing
@testable import GatherApplication

@Suite("Recoverable move ingest")
struct IngestMoveRecoveryTests {
    @Test("A fresh move rejects both destination trees, including an alias of the source")
    func overlappingMoveSelectionIsRejected() async throws {
        let root = URL(fileURLWithPath: try makeTempDir(prefix: "gather-move-overlap"))
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        let source = root.appendingPathComponent("card")
        let destination = source.appendingPathComponent("import")
        let external = root.appendingPathComponent("external")
        let alias = root.appendingPathComponent("alias")
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: source)
        let cardPhoto = source.appendingPathComponent("IMG.CR3")
        let existingPhoto = destination.appendingPathComponent("IMG-001.CR3")
        try Data("card photo".utf8).write(to: cardPhoto)
        try Data("existing import".utf8).write(to: existingPhoto)

        let primaryOverlap = IngestOptions(
            destinationRoot: destination.path, moveInsteadOfCopy: true, previewOnly: true)
        let mirrorOverlap = IngestOptions(destinationRoot: external.path,
            secondDestinationRoot: destination.path, moveInsteadOfCopy: true)
        let service = IngestService()
        await #expect(throws: GatherError.self) {
            try await service.plan(sourcePaths: [alias.path], options: primaryOverlap)
        }
        await #expect(throws: GatherError.self) {
            try await service.plan(sourcePaths: [source.path], options: mirrorOverlap)
        }
        await #expect(throws: GatherError.self) {
            try await service.plan(sourcePaths: [existingPhoto.path], options: primaryOverlap)
        }
        #expect(try Data(contentsOf: cardPhoto) == Data("card photo".utf8))
        #expect(try Data(contentsOf: existingPhoto) == Data("existing import".utf8))
    }

    @Test("Move preview skips recovery proofs while still detecting duplicate and conflicting content")
    func movePreviewLeavesFileProofsToExecution() async throws {
        let root = URL(fileURLWithPath: try makeTempDir(prefix: "gather-move-preview"))
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        let source = root.appendingPathComponent("card")
        let destination = root.appendingPathComponent("import")
        for directory in [source, destination] {
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let names = ["conflict.CR3", "different.CR3", "duplicate.CR3"]
        let paths = names.map { source.appendingPathComponent($0) }
        for path in paths { try Data(path.lastPathComponent.utf8).write(to: path) }
        try Data("sidecar".utf8).write(to: source.appendingPathComponent("different.xmp"))
        try Data("other content".utf8).write(to: destination.appendingPathComponent(names[0]))

        let service = IngestService()
        let duplicate = try service.checksum(paths[2].path)
        var options = IngestOptions(destinationRoot: destination.path,
            renameTemplate: "{orig}.{ext}", moveInsteadOfCopy: true, previewOnly: true)
        let preview = try await service.plan(sourcePaths: paths.map(\.path), options: options,
            existingChecksums: [duplicate: "known-photo"])
        #expect(preview.conflictCount == 1)
        #expect(preview.skipped == [paths[2].path])
        #expect(preview.items.allSatisfy { $0.moveProof == nil })

        options.previewOnly = false
        let plan = try await service.plan(sourcePaths: paths.map(\.path), options: options,
            existingChecksums: [duplicate: "known-photo"])
        #expect(plan.items.map(\.destPath) == preview.items.map(\.destPath))
        #expect(plan.conflictCount == preview.conflictCount)
        #expect(plan.skipped == preview.skipped)
        #expect(plan.items.first(where: { !$0.conflict })?.moveProof?.sidecarChecksum != nil)
    }

    @Test("A move waits for its plan identity to be recorded by the job")
    func moveWaitsForPlanCheckpoint() async throws {
        let root = URL(fileURLWithPath: try makeTempDir(prefix: "gather-move-checkpoint"))
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.CR3")
        let destination = root.appendingPathComponent("import")
        let output = destination.appendingPathComponent("original-001.CR3")
        let journal = root.appendingPathComponent("move.json")
        let bytes = Data("original".utf8)
        try bytes.write(to: source)
        let options = IngestOptions(destinationRoot: destination.path,
            renameTemplate: "{orig}-{seq:3}.{ext}", moveInsteadOfCopy: true)
        let service = IngestService()
        var operationIdentity: UUID?
        await #expect(throws: CocoaError.self) {
            try await service.executeRecoverableMove(
                sourcePaths: [source.path], options: options, journalURL: journal,
                makePlan: { try await service.plan(sourcePaths: [source.path], options: options) },
                onPlanReady: { identity in
                    operationIdentity = identity
                    throw CocoaError(.fileWriteNoPermission)
                },
                onTransition: { _, _ in })
        }
        let identity = try #require(operationIdentity)
        #expect(FileManager.default.fileExists(atPath: journal.path))
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: source) == bytes)
        await #expect(throws: MoveRecoveryError.self) {
            try await service.executeRecoverableMove(
                sourcePaths: [source.path], options: options, journalURL: journal,
                makePlan: { throw CocoaError(.userCancelled) },
                journalMustExist: true, expectedOperation: UUID(), onTransition: { _, _ in })
        }
        let result = try await service.executeRecoverableMove(
            sourcePaths: [source.path], options: options, journalURL: journal,
            makePlan: { throw CocoaError(.userCancelled) },
            journalMustExist: true, expectedOperation: identity, onTransition: { _, _ in })
        #expect(result.failed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: output) == bytes)
    }

    @Test("A new service resumes the persisted names after only one original was removed")
    func resumeFrozenMappingAfterPartialRegistration() async throws {
        let root = URL(fileURLWithPath: try makeTempDir(prefix: "gather-recoverable-move"))
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        let primary = root.appendingPathComponent("primary", isDirectory: true)
        let mirror = root.appendingPathComponent("mirror", isDirectory: true)
        let journal = root.appendingPathComponent("move-plan.json")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let photos = ["IMG_200.CR3", "IMG_900.CR3"]
        let sidecars = ["IMG_200.xmp", "IMG_900.xmp"]
        let sourceNames = photos + sidecars
        for name in sourceNames {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }
        let options = IngestOptions(
            destinationRoot: primary.path,
            renameTemplate: "{orig}-{seq:3}.{ext}",
            secondDestinationRoot: mirror.path,
            moveInsteadOfCopy: true)
        let service = IngestService()
        var planned: [IngestItem] = []
        _ = try await service.executeRecoverableMove(
            sourcePaths: [source.path],
            options: options,
            journalURL: journal,
            makePlan: {
                let pending = try await service.plan(sourcePaths: [source.path], options: options)
                planned = pending.items
                return pending
            },
            register: { published, _ in Set(published.prefix(1)) }
        )
        #expect(planned.map { URL(fileURLWithPath: $0.destPath).deletingPathExtension().lastPathComponent }
            == ["IMG_200-001", "IMG_900-002"])
        let firstSource = source.appendingPathComponent(photos[0])
        let secondSource = source.appendingPathComponent(photos[1])
        #expect(!FileManager.default.fileExists(atPath: firstSource.path))
        #expect(FileManager.default.fileExists(atPath: secondSource.path))
        let detachedSource = root.appendingPathComponent("card-offline")
        try FileManager.default.moveItem(at: source, to: detachedSource)
        await #expect(throws: (any Error).self) {
            try await IngestService().executeRecoverableMove(
                sourcePaths: [source.path], options: options, journalURL: journal,
                makePlan: {
                    Issue.record("An incomplete move must keep its original plan")
                    throw CocoaError(.userCancelled)
                },
                register: { _, _ in
                    Issue.record("An incomplete move with a detached card must stop before registration")
                    return []
                })
        }
        #expect(FileManager.default.fileExists(atPath: detachedSource.appendingPathComponent(photos[1]).path))
        try FileManager.default.moveItem(at: detachedSource, to: source)

        // Re-enumerating this directory would allocate different sequence numbers.
        let laterSource = source.appendingPathComponent("AAA_LATER.CR3")
        try Data("later".utf8).write(to: laterSource)
        let resumed = try await IngestService().executeRecoverableMove(
            sourcePaths: [source.path],
            options: options,
            journalURL: journal,
            makePlan: {
                Issue.record("The persisted move must resume without enumerating the current source directory")
                throw CocoaError(.userCancelled)
            })
        #expect(resumed.failed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: secondSource.path))
        #expect(FileManager.default.fileExists(atPath: laterSource.path))
        for item in planned {
            let target = URL(fileURLWithPath: item.destPath)
            let sidecar = URL(fileURLWithPath: item.destSidecarPath)
            let originalName = URL(fileURLWithPath: item.sourcePath).lastPathComponent
            let originalSidecarName = try #require(item.sidecarPath.map {
                URL(fileURLWithPath: $0).lastPathComponent
            })
            for file in [target, mirror.appendingPathComponent(target.lastPathComponent)] {
                let bytes = try Data(contentsOf: file)
                #expect(bytes == Data(originalName.utf8))
            }
            for file in [sidecar, mirror.appendingPathComponent(sidecar.lastPathComponent)] {
                let bytes = try Data(contentsOf: file)
                #expect(bytes == Data(originalSidecarName.utf8))
            }
        }

        // A new card may supply the same source name and bytes after completion.
        let copiedBack = Data(photos[0].utf8)
        try copiedBack.write(to: firstSource)
        let repeated = try await IngestService().executeRecoverableMove(
            sourcePaths: [source.path],
            options: options,
            journalURL: journal,
            makePlan: {
                Issue.record("A completed journal must remain replayable without another plan")
                throw CocoaError(.userCancelled)
            })
        let untouched = try Data(contentsOf: firstSource)
        #expect(untouched == copiedBack)
        #expect(repeated.failed.isEmpty)
    }

    @Test("Completed move replays with its source disconnected, but verifies the actual destinations")
    func completedMoveReplaysAfterSourceDisconnection() async throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: try makeTempDir(prefix: "gather-move-complete"))
        defer { try? files.removeItem(at: root) }
        let card = root.appendingPathComponent("card", isDirectory: true)
        let disconnected = root.appendingPathComponent("disconnected", isDirectory: true)
        let primary = root.appendingPathComponent("primary", isDirectory: true)
        let mirror = root.appendingPathComponent("mirror", isDirectory: true)
        let journal = root.appendingPathComponent("move.json")
        let photo = "IMG_900.CR3"
        let sidecar = "IMG_900.xmp"
        let original = Data("photo".utf8)
        let metadata = Data("sidecar".utf8)
        try files.createDirectory(at: card, withIntermediateDirectories: false)
        try files.createDirectory(at: primary, withIntermediateDirectories: false)
        try original.write(to: card.appendingPathComponent(photo))
        try metadata.write(to: card.appendingPathComponent(sidecar))
        let options = IngestOptions(
            destinationRoot: primary.path, renameTemplate: "nested/{orig}-{seq:3}.{ext}",
            secondDestinationRoot: mirror.path, moveInsteadOfCopy: true)
        let service = IngestService()
        var operation: UUID?
        let first = try await service.executeRecoverableMove(
            sourcePaths: [card.path], options: options, journalURL: journal,
            makePlan: { try await service.plan(sourcePaths: [card.path], options: options) },
            onPlanReady: { operation = $0 },
            onTransition: { transition, path in
                if case .sourceRemoved = transition, path.hasSuffix(sidecar) {
                    do { try files.moveItem(at: card, to: disconnected) }
                    catch { Issue.record("Could not simulate card disconnection: \(error)") }
                }
            })
        #expect(first.failed.isEmpty)
        #expect(!files.fileExists(atPath: card.path))
        #expect(try files.contentsOfDirectory(atPath: disconnected.path).isEmpty)
        let target = try #require(first.copied.first)
        let targetVersion = try FileVersion(target)
        let identity = try #require(operation)
        func replay(register: ([String], [String]) throws -> Set<String>) async throws -> IngestResult {
            try await IngestService().executeRecoverableMove(
                sourcePaths: [card.path], options: options, journalURL: journal,
                makePlan: {
                    Issue.record("Completed results must not be replanned")
                    throw CocoaError(.userCancelled)
                },
                register: register, journalMustExist: true, expectedOperation: identity,
                onTransition: { _, _ in Issue.record("Completed recovery must not perform file transitions") })
        }

        let result = try await replay { paths, replacements in
            #expect(paths == first.copied)
            #expect(replacements.isEmpty)
            return Set(paths)
        }
        #expect(result == first)
        #expect(try FileVersion(target) == targetVersion)
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == original)

        await #expect(throws: MoveRecoveryError.self) {
            try await replay { _, _ in [] }
        }
        let mirrorSidecar = mirror.appendingPathComponent("nested/IMG_900-001.xmp")
        try Data("tamper!".utf8).write(to: mirrorSidecar)
        await #expect(throws: IngestService.IngestError.self) {
            try await replay { _, _ in
                Issue.record("A changed sidecar must stop recovery before registration")
                return []
            }
        }
        #expect(try Data(contentsOf: mirrorSidecar) == Data("tamper!".utf8))
        #expect(!files.fileExists(atPath: card.path))
        try metadata.write(to: mirrorSidecar)

        // Even the original child directory and files cannot stand in for a replaced
        // destination root. The receipt must still honor the original destination pin.
        let oldDestination = root.appendingPathComponent("old-primary", isDirectory: true)
        try files.moveItem(at: primary, to: oldDestination)
        try files.createDirectory(at: primary, withIntermediateDirectories: false)
        try files.moveItem(at: oldDestination.appendingPathComponent("nested"),
                           to: primary.appendingPathComponent("nested"))
        #expect(try FileVersion(target) == targetVersion)
        await #expect(throws: MoveRecoveryError.self) {
            try await replay { _, _ in
                Issue.record("A replaced destination anchor must stop recovery before registration")
                return []
            }
        }
    }

    @Test("Changing output bytes without changing mtime keeps the source")
    func registrationTamperDoesNotReleaseOriginal() async throws {
        let root = URL(fileURLWithPath: try makeTempDir(prefix: "gather-move-tamper"))
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.jpg")
        let dest = root.appendingPathComponent("dest")
        let journal = root.appendingPathComponent("move.json")
        let bytes = Data("original".utf8)
        try bytes.write(to: source)
        let options = IngestOptions(
            destinationRoot: dest.path, renameTemplate: "{orig}-{seq:2}.{ext}", moveInsteadOfCopy: true)
        let service = IngestService()
        let result = try await service.executeRecoverableMove(
            sourcePaths: [source.path], options: options, journalURL: journal,
            makePlan: { try await service.plan(sourcePaths: [source.path], options: options) },
            register: { paths, _ in
                let path = try #require(paths.first)
                let before = try FileVersion(path)
                let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                try writer.write(contentsOf: Data("changed!".utf8))
                try writer.close()
                let stamp = timespec(tv_sec: before.modifiedSeconds, tv_nsec: before.modifiedNanoseconds)
                let status = [stamp, stamp].withUnsafeBufferPointer {
                    utimensat(AT_FDCWD, path, $0.baseAddress, AT_SYMLINK_NOFOLLOW)
                }
                #expect(status == 0)
                let after = try FileVersion(path)
                #expect(after == before)
                return Set(paths)
            })
        #expect(result.failed.count == 1)
        #expect(try Data(contentsOf: source) == bytes)
        let target = dest.appendingPathComponent("original-01.jpg")
        #expect(try Data(contentsOf: target) == Data("changed!".utf8))

        try bytes.write(to: target)
        let resumed = try await IngestService().executeRecoverableMove(
            sourcePaths: [source.path], options: options, journalURL: journal,
            makePlan: { throw CocoaError(.userCancelled) })
        #expect(resumed.failed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: target) == bytes)
    }

    @Test("A missing output under a symlink cannot escape the move root")
    func absentTargetUnderSymlinkIsRejected() async throws {
        let root = URL(fileURLWithPath: try makeTempDir(prefix: "gather-move-link"))
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.jpg")
        let dest = root.appendingPathComponent("dest")
        let outside = root.appendingPathComponent("outside")
        let alias = dest.appendingPathComponent("alias")
        let journal = root.appendingPathComponent("move.json")
        let files = FileManager.default
        try files.createDirectory(at: dest, withIntermediateDirectories: false)
        try files.createDirectory(at: outside, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: alias, withDestinationURL: outside)
        let bytes = Data("original".utf8)
        try bytes.write(to: source)
        let target = alias.appendingPathComponent("missing.jpg")
        let options = IngestOptions(destinationRoot: dest.path, moveInsteadOfCopy: true)

        await #expect(throws: IngestService.IngestError.self) {
            try await IngestService().executeRecoverableMove(
                sourcePaths: [source.path], options: options, journalURL: journal,
                makePlan: {
                    IngestPlan(items: [IngestItem(sourcePath: source.path, destPath: target.path,
                                                  conflict: false, size: bytes.count)],
                               skipped: [], unreadable: [])
                })
        }
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try files.contentsOfDirectory(atPath: outside.path).isEmpty)
        #expect(!files.fileExists(atPath: journal.path))
    }

    @Test("Recovery cannot redirect a move to a replaced destination directory")
    func replacedDestinationDirectoryStopsRecovery() async throws {
        let root = URL(fileURLWithPath: try makeTempDir(prefix: "gather-move-volume"))
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.jpg")
        let dest = root.appendingPathComponent("dest")
        let originalDest = root.appendingPathComponent("detached")
        let journal = root.appendingPathComponent("move.json")
        let files = FileManager.default
        try files.createDirectory(at: dest, withIntermediateDirectories: false)
        let bytes = Data("original".utf8)
        try bytes.write(to: source)
        let options = IngestOptions(
            destinationRoot: dest.path, renameTemplate: "{orig}.{ext}", moveInsteadOfCopy: true)
        let service = IngestService()
        let result = try await service.executeRecoverableMove(
            sourcePaths: [source.path], options: options, journalURL: journal,
            makePlan: { try await service.plan(sourcePaths: [source.path], options: options) },
            register: { _, _ in [] })
        #expect(result.failed.isEmpty)
        try files.moveItem(at: dest, to: originalDest)
        try files.createDirectory(at: dest, withIntermediateDirectories: false)
        await #expect(throws: MoveRecoveryError.self) {
            try await IngestService().executeRecoverableMove(
                sourcePaths: [source.path], options: options, journalURL: journal,
                makePlan: { throw CocoaError(.userCancelled) })
        }
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try Data(contentsOf: originalDest.appendingPathComponent("original.jpg")) == bytes)
        #expect(try files.contentsOfDirectory(atPath: dest.path).isEmpty)
    }

}
