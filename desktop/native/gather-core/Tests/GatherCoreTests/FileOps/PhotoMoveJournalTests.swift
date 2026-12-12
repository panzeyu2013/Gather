// 真实文件库在搬迁、事务提交及收尾之间中断后的恢复与冲突测试。
import Foundation
import Testing
import GatherTestSupport
import GatherDelivery
import GatherProtocol
@testable import GatherPersistence
@testable import GatherApplication

private struct MoveFixture {
    let root: String
    let storage: String
    let source: String
    let target: String
    let sidecar: String
    let db: DBConnection
    var journal: URL { PhotoMoveJournal.location(storage) }

    init() throws {
        root = try makeTempDir(prefix: "gather-move-restart")
        storage = root + "/library.sqlite"
        db = try DBConnection(path: storage)
        try db.exec(SchemaCurrent.createSQL)
        try insertSession(db, "s")
        source = try writeTempFile(in: root, name: "a.CR3", content: Data("source".utf8))
        target = try writeTempFile(in: root, name: "b.CR3", content: Data("old".utf8))
        sidecar = try writeTempFile(in: root, name: "a.xmp", content: Data("shared".utf8))
        try insertPhoto(db, id: "p", sessionId: "s", filepath: source)
    }

    func plan() throws -> PhotoMoveJournal {
        try PhotoMoveJournal(actions: [
            .displace(target),
            PhotoFileAction(source, target, photoId: "p"),
            PhotoFileAction(sidecar, root + "/b.xmp", kind: .copy),
        ], storage: storage)
    }

    func interrupt(after steps: Int, commit: Bool = false) throws {
        var plan = try plan()
        try plan.persist(to: journal)
        for index in 0..<steps { try plan.apply(index, to: journal, manager: .default) }
        if commit { try PhotoRepo(connection: db).updateFilepath(photoId: "p", filepath: target) }
        db.close()
    }

    func reopen() throws -> String? {
        let reopened = try DBConnection(path: storage)
        defer { reopened.close() }
        return PhotoFileOpsService.recoverMoves(photoRepo: PhotoRepo(connection: reopened))
    }

    func cleanup() {
        db.close()
        try? FileManager.default.removeItem(atPath: root)
    }
}

@Suite("磁盘搬迁日志与重启恢复")
struct PhotoMoveJournalTests {
    @Test("库目录别名可恢复，但不能跟随日志文件自身的符号链接")
    func acceptsParentAliasOnly() throws {
        let fixture = try MoveFixture()
        defer { fixture.cleanup() }
        try fixture.interrupt(after: 2)
        let fm = FileManager.default
        let alias = fixture.root + "/via"
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: ".")
        let db = try DBConnection(path: alias + "/library.sqlite")
        defer { db.close() }
        let repo = PhotoRepo(connection: db)
        let saved = fixture.journal.appendingPathExtension("saved")
        try fm.moveItem(at: fixture.journal, to: saved)
        try fm.createSymbolicLink(at: fixture.journal, withDestinationURL: saved)
        #expect(PhotoFileOpsService.recoverMoves(photoRepo: repo) != nil)
        #expect(!fm.fileExists(atPath: fixture.source))
        #expect(fm.fileExists(atPath: saved.path))
        try fm.removeItem(at: fixture.journal)
        try fm.moveItem(at: saved, to: fixture.journal)
        #expect(PhotoFileOpsService.recoverMoves(photoRepo: repo) == nil)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.source)) == Data("source".utf8))
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.target)) == Data("old".utf8))
    }

    @Test("每个步骤中断后按库内提交状态恢复，反复启动结果不变", arguments: 0...4)
    func restarts(step: Int) throws {
        let fixture = try MoveFixture()
        defer { fixture.cleanup() }
        let committed = step == 4
        try fixture.interrupt(after: min(step, 3), commit: committed)
        for _ in 0..<2 {
            #expect(try fixture.reopen() == nil)
            #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
            #expect(FileManager.default.fileExists(atPath: fixture.source) != committed)
            #expect(FileManager.default.fileExists(atPath: fixture.root + "/b.xmp") == committed)
            #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.sidecar)) == Data("shared".utf8))
            let bytes = try Data(contentsOf: URL(fileURLWithPath: fixture.target))
            #expect(bytes == Data((committed ? "source" : "old").utf8))
            let names = try FileManager.default.contentsOfDirectory(atPath: fixture.root)
            #expect(!names.contains { $0.contains(".gather-replaced-") })
        }
    }

    @Test("重启发现外部修改时保留外部内容和被替换的原片", arguments: [false, true])
    func refusesChangedFile(committed: Bool) throws {
        let fixture = try MoveFixture()
        defer { fixture.cleanup() }
        try fixture.interrupt(after: 3, commit: committed)
        let external = URL(fileURLWithPath: fixture.root + "/b.xmp")
        try Data("external".utf8).write(to: external, options: .atomic)
        #expect(try fixture.reopen() == fixture.journal.path)
        #expect(try Data(contentsOf: external) == Data("external".utf8))
        #expect(FileManager.default.fileExists(atPath: fixture.journal.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.root)
        if committed {
            let name = try #require(names.first { $0.contains(".gather-replaced-") })
            #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.root + "/" + name)) == Data("old".utf8))
        } else {
            // 独立可逆的步骤仍应完成。旧目标应回到原位，同时留下有歧义的侧车和日志。
            #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.target)) == Data("old".utf8))
            #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.source)) == Data("source".utf8))
        }
    }

    @Test("未解决的日志阻止下一次搬迁，不覆盖原记录")
    func pendingBlocksAnotherMove() async throws {
        let fixture = try MoveFixture()
        defer { fixture.cleanup() }
        let repo = PhotoRepo(connection: fixture.db)
        let service = PhotoFileOpsService(photoRepo: repo, transactions: fixture.db, fileLock: XMPFileLock())
        let invalid = Data("incomplete".utf8)
        try invalid.write(to: fixture.journal)
        #expect(PhotoFileOpsService.recoverMoves(photoRepo: repo) == fixture.journal.path)
        let result = try await service.renamePhotos(.init(sessionId: "s", photoIds: ["p"], template: "c.{ext}"))
        #expect(result.failed.count == 1)
        #expect(try Data(contentsOf: fixture.journal) == invalid)
        #expect(FileManager.default.fileExists(atPath: fixture.source))
    }

    @Test("回滚中断后维护不能回收只有搬迁日志认领的备份")
    func pendingProtectsBackups() async throws {
        let fx = try MoveFixture()
        defer { fx.cleanup() }
        _ = try fx.db.prepare("UPDATE sessions SET source_path = ?").run([.text(fx.root)])
        let backup = fx.sidecar + ".gather-backup-" + UUID().uuidString
        let moved = fx.root + "/b.xmp.gather-backup-" + String(backup.suffix(36))
        try Data("before".utf8).write(to: URL(fileURLWithPath: backup))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-172_800)], ofItemAtPath: backup)
        var plan = try PhotoMoveJournal(actions: [
            .displace(fx.target), PhotoFileAction(fx.source, fx.target, photoId: "p"),
            PhotoFileAction(fx.sidecar, fx.root + "/b.xmp"), PhotoFileAction(backup, moved)
        ], storage: fx.storage)
        try plan.persist(to: fx.journal)
        for step in plan.actions.indices { try plan.apply(step, to: fx.journal, manager: .default) }
        let service = MetadataRetentionService(
            lifecycle: MetadataLifecycleRepo(connection: fx.db),
            coordinator: DeliveryCoordinator(
                connection: fx.db, files: FileSystemDeliveryFilePort(), fileLock: XMPFileLock()))
        let gc = await service.run(policy: .init())
        #expect(gc.errors.isEmpty)
        #expect(gc.orphanBackupsDeleted == 0)
        #expect(FileManager.default.fileExists(atPath: moved))
        fx.db.close()
        #expect(try fx.reopen() == nil)
        #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == Data("before".utf8))
    }

    @Test("淘汰移出在数据库改动之前记录，失败后逆序撤回")
    func archiveUsesJournal() throws {
        let fixture = try MoveFixture()
        defer { fixture.cleanup() }
        let mover = RejectedMover(photoRepo: PhotoRepo(connection: fixture.db)) { _, _, path, _ in
            #expect(FileManager.default.fileExists(atPath: fixture.journal.path))
            #expect(FileManager.default.fileExists(atPath: path))
            throw CocoaError(.fileWriteUnknown)
        }
        let result = mover.move(
            items: [.init(photoId: "p", filepath: fixture.source, sharesSidecar: false)],
            destinationRoot: fixture.root + "/_rejects")
        #expect(result.failed.count == 1)
        #expect(FileManager.default.fileExists(atPath: fixture.source))
        #expect(FileManager.default.fileExists(atPath: fixture.sidecar))
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test("替换目标与源实际为同一文件，写日志及移动前拒绝")
    func rejectsAlias() async throws {
        let fx = try MoveFixture()
        defer { fx.cleanup() }
        let alias = fx.root + "/alias.CR3"
        try FileManager.default.linkItem(atPath: fx.source, toPath: alias)
        let service = PhotoFileOpsService(
            photoRepo: PhotoRepo(connection: fx.db), transactions: fx.db, fileLock: XMPFileLock())
        let result = try await service.renamePhotos(.init(
            sessionId: "s", photoIds: ["p"], template: "alias.{ext}", conflictPolicy: .replace))
        #expect(result.failed.count == 1)
        #expect(FileManager.default.fileExists(atPath: fx.source))
        #expect(FileManager.default.fileExists(atPath: alias))
        #expect(!FileManager.default.fileExists(atPath: fx.journal.path))
    }

    @Test("同路径数据库被替换后不执行旧搬迁")
    func replacedLibrary() throws {
        let fx = try MoveFixture()
        defer { fx.cleanup() }
        try fx.interrupt(after: 2)
        try FileManager.default.moveItem(atPath: fx.storage, toPath: fx.storage + ".old")
        let other = try DBConnection(path: fx.storage)
        try other.exec(SchemaCurrent.createSQL)
        try insertSession(other, "s")
        try insertPhoto(other, id: "p", sessionId: "s", filepath: fx.source)
        other.close()
        #expect(try fx.reopen() == fx.journal.path)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fx.target)) == Data("source".utf8))
        #expect(!FileManager.default.fileExists(atPath: fx.source))
    }

    @Test("替换备份同长且修改时间相同也要核对内容")
    func protectsEditedReplacement() throws {
        let fx = try MoveFixture()
        defer { fx.cleanup() }
        try fx.interrupt(after: 3, commit: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: fx.root)
        let name = try #require(names.first { $0.contains(".gather-replaced-") })
        let file = URL(fileURLWithPath: fx.root + "/" + name)
        let originalTime = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate])
        try Data("new".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: originalTime], ofItemAtPath: file.path)
        #expect(try fx.reopen() == fx.journal.path)
        #expect(try Data(contentsOf: file) == Data("new".utf8))
    }

    @Test("淘汰移出期间目标侧车有并发写入，不能绕过目标锁或接管文件")
    func waitsForArchiveDestination() async throws {
        let fx = try MoveFixture()
        defer { fx.cleanup() }
        let directory = fx.root + "/_rejects"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let blocker = directory + "/a.xmp"
        let lock = XMPFileLock()
        let service = CullingRejectMoveService(refreshPhotoCount: { _ in }, fileLock: lock)
        let mover = RejectedMover(photoRepo: PhotoRepo(connection: fx.db))
        let input = RejectedMovePlanner.Plan(
            items: [.init(photoId: "p", filepath: fx.source, sharesSidecar: false)],
            skipped: [], destination: directory)
        let work = try await lock.run(path: blocker) {
            let task = Task { try await service.move(input, mover: mover, sessionId: "s") }
            let queued = await waitUntilConditionAsync { await lock.waiterCount(path: blocker) == 1 }
            #expect(queued)
            try Data("external".utf8).write(to: URL(fileURLWithPath: blocker))
            return task
        }
        let result = try await work.value
        #expect(result.failed.count == 1)
        #expect(FileManager.default.fileExists(atPath: fx.source))
        #expect(try Data(contentsOf: URL(fileURLWithPath: blocker)) == Data("external".utf8))
        #expect(!FileManager.default.fileExists(atPath: fx.journal.path))
    }

    @Test("原挂载目录被同名新目录取代时不能把照片搬回新目录")
    func replacedDirectory() throws {
        let fx = try MoveFixture()
        defer { fx.cleanup() }
        let folder = fx.root + "/card"
        let fm = FileManager.default
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let source = folder + "/source.CR3"
        try fm.moveItem(atPath: fx.source, toPath: source)
        try PhotoRepo(connection: fx.db).updateFilepath(photoId: "p", filepath: source)
        var plan = try PhotoMoveJournal(actions: [
            PhotoFileAction(source, fx.source, photoId: "p")
        ], storage: fx.storage)
        try plan.persist(to: fx.journal)
        try plan.apply(0, to: fx.journal, manager: fm)
        fx.db.close()
        try fm.moveItem(atPath: folder, toPath: folder + "-offline")
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        #expect(try fx.reopen() == fx.journal.path)
        #expect(fm.fileExists(atPath: fx.source))
        #expect(!fm.fileExists(atPath: source))
        try fm.removeItem(atPath: folder)
        try fm.moveItem(atPath: folder + "-offline", toPath: folder)
        #expect(try fx.reopen() == nil)
        #expect(try Data(contentsOf: URL(fileURLWithPath: source)) == Data("source".utf8))
    }
}
