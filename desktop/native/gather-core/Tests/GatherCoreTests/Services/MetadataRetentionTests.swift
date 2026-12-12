// desktop/native/gather-core/Tests/GatherCoreTests/Services/MetadataRetentionTests.swift
// 验证后台保留期和会话内立即清理的边界。确认、写回和维护共用真实数据库与临时目录。

import Foundation
import Testing
@testable import GatherProtocol
@testable import GatherPersistence
@testable import GatherDelivery
@testable import GatherApplication
import GatherTestSupport

// MARK: - fixtures

private func ageRetentionDelivery(_ fixture: MetadataDeliveryFixture, id: Int64, days: Double) throws {
    let stamp = isoString(Date().addingTimeInterval(-days * 86_400))
    _ = try fixture.db.prepare("UPDATE deliveries SET updated_at = ? WHERE id = ?")
        .run([.text(stamp), .int(id)])
}

private let retentionPolicy = MetadataRetentionPolicy(includeOrphanBackups: false)

// MARK: - 1/2. 已确认回收 vs 未确认保留

@Test func retentionReclaimsConfirmedExpiredRowsAndBackups() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    var seeded: [MetadataDeliveryFixture.SeededDelivery] = []
    for index in 0..<3 {
        let delivery = try fixture.seedDelivery(photoId: "p\(index)", confirm: true)
        try ageRetentionDelivery(fixture, id: delivery.row.id, days: 30)
        seeded.append(delivery)
    }

    let result = await fixture.retention.run(policy: retentionPolicy)
    #expect(result.scanned == 3)
    #expect(result.deletedDeliveries == 3)
    #expect(result.errors.isEmpty)
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM deliveries") == 0)
    for delivery in seeded {
        #expect(!FileManager.default.fileExists(atPath: delivery.backupPath))
        #expect(FileManager.default.fileExists(atPath: delivery.xmpPath), "XMP 仍保留")
    }
}

@Test func retentionKeepsWrittenRows() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let delivery = try fixture.seedDelivery(photoId: "p1")
    try ageRetentionDelivery(fixture, id: delivery.row.id, days: 30)

    let result = await fixture.retention.run(policy: retentionPolicy)
    #expect(result.scanned == 0, "written 不是保留期候选")
    #expect(result.deletedDeliveries == 0)
    #expect(try fixture.repo.get(delivery.xmpPath)?.typedStatus == .written)
    #expect(FileManager.default.fileExists(atPath: delivery.backupPath))
}

// MARK: - 3. C1 门禁

@Test func retentionSkipsUnackedCaptureOneSessionUntilReload() async throws {
    let fixture = try MetadataDeliveryFixture(gate: .c1)
    defer { fixture.cleanup() }
    let delivery = try fixture.seedDelivery(photoId: "p1", confirm: true)
    try ageRetentionDelivery(fixture, id: delivery.row.id, days: 30)

    let first = await fixture.retention.run(policy: retentionPolicy)
    #expect(first.deletedDeliveries == 0)
    #expect(first.skipped == 1)
    #expect(try fixture.repo.get(delivery.xmpPath) != nil)
    #expect(FileManager.default.fileExists(atPath: delivery.backupPath))

    // C1 reload 之后（或用户手动"立即清理"）才回收。
    try fixture.markReloadAcked()
    let second = await fixture.retention.run(policy: retentionPolicy)
    #expect(second.deletedDeliveries == 1)
    #expect(try fixture.repo.get(delivery.xmpPath) == nil)
    #expect(!FileManager.default.fileExists(atPath: delivery.backupPath))
}

@Test func retentionLimitCountsOnlyReachableAckedCandidates() async throws {
    let fixture = try MetadataDeliveryFixture(gate: .c1)
    defer { fixture.cleanup() }
    try fixture.addSession("s2", sourcePath: fixture.dir)
    let missing = try fixture.seedDelivery(photoId: "missing", confirm: true)
    try FileManager.default.removeItem(atPath: missing.xmpPath)
    let unacked = try fixture.seedDelivery(photoId: "unacked", confirm: true, sessionId: "s2")
    let next = try fixture.seedDelivery(photoId: "next", confirm: true)
    let remaining = try fixture.seedDelivery(photoId: "remaining", confirm: true)
    try fixture.markReloadAcked()
    // 同毫秒确认的批次按 id 续查。离线、未收到回执的记录不得长期挤占额度。
    _ = try fixture.db.prepare("UPDATE deliveries SET updated_at = ?")
        .run([.text("2025-01-01T00:00:00.000Z")])
    let result = await fixture.retention.run(
        policy: MetadataRetentionPolicy(batchLimit: 1, includeOrphanBackups: false))
    #expect(result.skipped == 2)
    #expect(result.deletedDeliveries == 1)
    #expect(try fixture.repo.get(next.xmpPath) == nil)
    for delivery in [missing, unacked, remaining] {
        #expect(try fixture.repo.get(delivery.xmpPath) != nil)
        #expect(FileManager.default.fileExists(atPath: delivery.backupPath))
    }
}

@Test func retentionImmediatePolicyIgnoresReloadAckGate() async throws {
    let fixture = try MetadataDeliveryFixture(gate: .c1)
    defer { fixture.cleanup() }
    let delivery = try fixture.seedDelivery(photoId: "p1", confirm: true)
    try ageRetentionDelivery(fixture, id: delivery.row.id, days: 30)

    let result = await fixture.retention.run(policy: .immediate)
    #expect(result.deletedDeliveries == 1)
    #expect(!FileManager.default.fileExists(atPath: delivery.backupPath))
}

// MARK: - 4. 备份删除失败的崩溃点

@Test func retentionBackupFailureKeepsIntentForReplay() async throws {
    let fixture = try MetadataDeliveryFixture(files: FailingRemoveFilePort(inner: FileSystemDeliveryFilePort(), failures: 1))
    defer { fixture.cleanup() }
    let delivery = try fixture.seedDelivery(photoId: "p1", confirm: true)
    try ageRetentionDelivery(fixture, id: delivery.row.id, days: 30)

    let result = await fixture.retention.run(policy: retentionPolicy)
    #expect(result.deletedDeliveries == 1, "行删除已提交")
    #expect(FileManager.default.fileExists(atPath: delivery.backupPath), "备份删除失败要保留")
    #expect(result.errors.contains { $0.hasPrefix("XMP_FINALIZE_BACKUP_CLEANUP_FAILED") })
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM delivery_intents") == 1)

    _ = try await fixture.coordinator.replay()
    #expect(!FileManager.default.fileExists(atPath: delivery.backupPath))
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM delivery_intents") == 0)
}

// MARK: - 5. 零 item 行

@Test func retentionDeletesOnlyAbandonedPlaceholders() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let pending = try fixture.repo.createOrGet(xmpPath: fixture.dir + "/empty.xmp", photoPath: "")
    try ageRetentionDelivery(fixture, id: pending.id, days: 1)
    let fresh = try fixture.repo.createOrGet(xmpPath: fixture.dir + "/fresh.xmp", photoPath: "")
    // 删除照片可能级联清空交付项。只剩备份时仍不能替用户确认或删除。
    let written = try fixture.seedDelivery(photoId: "p1")
    _ = try fixture.db.prepare("DELETE FROM delivery_items WHERE delivery_id = ?").run([.int(written.row.id)])
    try ageRetentionDelivery(fixture, id: written.row.id, days: 30)

    let result = await fixture.retention.run(policy: retentionPolicy)
    #expect(result.errors.isEmpty)
    #expect(result.emptyRowsDeleted == 1)
    #expect(try fixture.repo.get(pending.xmpPath) == nil)
    #expect(try fixture.repo.get(fresh.xmpPath) != nil)
    #expect(try fixture.repo.get(written.xmpPath)?.typedStatus == .written)
    #expect(FileManager.default.fileExists(atPath: written.backupPath))
}

@Test func retentionKeepsEmptyRowsWithActiveWritesOrBackups() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let writing = try fixture.repo.createOrGet(xmpPath: fixture.dir + "/writing.xmp", photoPath: "")
    _ = try fixture.repo.claimWriting(xmpPath: writing.xmpPath, revision: 0, leaseOwner: "writer")
    try ageRetentionDelivery(fixture, id: writing.id, days: 1)
    let pending = try fixture.repo.createOrGet(xmpPath: fixture.dir + "/pending.xmp", photoPath: "")
    _ = try fixture.db.prepare("UPDATE deliveries SET backup_path = ? WHERE id = ?")
        .run([.text(pending.xmpPath + ".gather-backup-a"), .int(pending.id)])
    try ageRetentionDelivery(fixture, id: pending.id, days: 1)
    let result = await fixture.retention.run(policy: retentionPolicy)
    #expect(result.errors.isEmpty)
    #expect(result.emptyRowsDeleted == 0)
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM deliveries") == 2)
}

// MARK: - 6. 目标消失或离线

@Test("原路径缺失无法证明用户放弃了备份", arguments: [false, true])
func retentionPreservesMissingTargets(confirmed: Bool) async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let delivery = try fixture.seedDelivery(photoId: "p1", confirm: confirmed)
    try ageRetentionDelivery(fixture, id: delivery.row.id, days: 30)
    try FileManager.default.removeItem(atPath: delivery.xmpPath)

    let result = await fixture.retention.run(policy: retentionPolicy)
    #expect(result.errors.isEmpty)
    #expect(result.deletedDeliveries == 0)
    #expect(try fixture.repo.get(delivery.xmpPath)?.id == delivery.row.id)
    #expect(FileManager.default.fileExists(atPath: delivery.backupPath))
}

@Test func retentionKeepsRowsWhenVolumeLooksOffline() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let delivery = try fixture.seedDelivery(photoId: "p1", confirm: true)
    let movedXmp = fixture.dir + "/offline-volume/" + TSPath.basename(delivery.xmpPath)
    _ = try fixture.db.prepare("UPDATE deliveries SET xmp_path = ? WHERE id = ?")
        .run([.text(movedXmp), .int(delivery.row.id)])
    try ageRetentionDelivery(fixture, id: delivery.row.id, days: 30)
    let result = await fixture.retention.run(policy: retentionPolicy)
    #expect(result.skipped == 1)
    #expect(try fixture.repo.get(movedXmp)?.id == delivery.row.id)
    #expect(FileManager.default.fileExists(atPath: delivery.backupPath))
}

// MARK: - 7. 孤儿备份

@Test func retentionDeletesOnlyUnreferencedAgedControlledBackups() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let fileManager = FileManager.default
    let aged = Date().addingTimeInterval(-2 * 86_400)

    // 1) 孤儿（受控命名 + 48h）：应删。
    let orphan = fixture.dir + "/p9.xmp.gather-backup-" + UUID().uuidString.lowercased()
    try Data("orphan".utf8).write(to: URL(fileURLWithPath: orphan))
    try fileManager.setAttributes([.modificationDate: aged], ofItemAtPath: orphan)

    // 2) 普通文件和名称相似的原片即使过期也保留。
    let protected = ["notes.txt", "p9.xmp.gather-backup-final", "trip.jpg.gather-header-team.nef"]
        .map { fixture.dir + "/" + $0 }
    for path in protected {
        try Data("note".utf8).write(to: URL(fileURLWithPath: path))
        try fileManager.setAttributes([.modificationDate: aged], ofItemAtPath: path)
    }

    // 3) 新备份（受控命名但只有 1 分钟）：不删。
    let fresh = fixture.dir + "/p8.jpg.gather-header-" + UUID().uuidString.lowercased()
    try Data("fresh".utf8).write(to: URL(fileURLWithPath: fresh))

    // 4) 被引用的备份：不删。
    let referenced = try fixture.seedDelivery(photoId: "p1", confirm: true)
    try fileManager.setAttributes(
        [.modificationDate: aged], ofItemAtPath: referenced.backupPath)

    let unknown = try fixture.seedDelivery(photoId: "p2", confirm: true)
    // A legacy crash left an actual backup that was never referenced by the delivery record.
    _ = try fixture.db.prepare("UPDATE deliveries SET backup_path = '' WHERE xmp_path = ?")
        .run([.text(unknown.xmpPath)])
    try fileManager.setAttributes([.modificationDate: aged], ofItemAtPath: unknown.backupPath)

    // P1-3 之后：孤儿清理受 isEnabled 约束（保留期=0 不得偷偷删），所以这里必须是 true。
    let result = await fixture.retention.run(policy: MetadataRetentionPolicy(
        retentionDays: 7,
        isEnabled: true,
        includeOrphanBackups: true))
    #expect(result.orphanBackupsDeleted == 1)
    #expect(!fileManager.fileExists(atPath: orphan))
    for path in protected { #expect(fileManager.fileExists(atPath: path)) }
    #expect(fileManager.fileExists(atPath: fresh))
    #expect(fileManager.fileExists(atPath: referenced.backupPath))
    #expect(fileManager.fileExists(atPath: unknown.backupPath))
}

@Test func retentionRechecksBackupClaimAfterWaitingForRename() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let photo = fixture.dir + "/moved.jpg"
    let target = TSPath.xmpSidecarPath(photo)
    let backup = XMPBackupNaming.make(xmpPath: target, suffix: UUID().uuidString)
    try Data("original".utf8).write(to: URL(fileURLWithPath: backup))
    try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: backup)

    // 模拟搬完备份、库内路径尚未提交的窗口。回收必须在同一目标的锁后复核。
    let lock = fixture.coordinator.fileLock
    let retention = fixture.retention
    let repo = fixture.repo
    let work = try await lock.run(path: target) {
        let task = Task { await retention.run(policy: MetadataRetentionPolicy()) }
        let queued = await waitUntilConditionAsync {
            await lock.waiterCount(path: target) > 0
        }
        #expect(queued)
        _ = try repo.createOrGet(xmpPath: target, photoPath: photo)
        _ = try repo.claimWriting(xmpPath: target, revision: 0, leaseOwner: "writer")
        _ = try repo.prepareBackup(
            xmpPath: target, revision: 0, leaseOwner: "writer", backupPath: backup)
        return task
    }

    let result = await work.value
    #expect(result.errors.isEmpty)
    #expect(result.orphanBackupsDeleted == 0)
    #expect(FileManager.default.fileExists(atPath: backup))
}

@Test func retentionImmediateOnlyCleansConfirmedRowsInValidScope() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let confirmed = try fixture.seedDelivery(photoId: "confirmed", confirm: true)
    try ageRetentionDelivery(fixture, id: confirmed.row.id, days: 1)
    let pending = try fixture.seedDelivery(photoId: "written")
    let orphan = XMPBackupNaming.make(xmpPath: fixture.dir + "/unused.xmp", suffix: UUID().uuidString)
    try Data("orphan".utf8).write(to: URL(fileURLWithPath: orphan))
    try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: orphan)
    let invalid = await fixture.retention.run(policy: .immediate, sessionId: " ")
    #expect(!invalid.errors.isEmpty)
    #expect(FileManager.default.fileExists(atPath: confirmed.backupPath))
    let result = await fixture.retention.run(policy: .immediate, sessionId: "s1")
    #expect(result.deletedDeliveries == 1)
    #expect(result.errors.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: confirmed.backupPath))
    #expect(FileManager.default.fileExists(atPath: pending.backupPath))
    #expect(try fixture.repo.get(pending.xmpPath)?.typedStatus == .written)
    #expect(FileManager.default.fileExists(atPath: orphan))
}

// MARK: - 8. 维护不能改变确认态，也不能沿用已过时的清理计划

@Test func retentionDisabledLeavesAllDeliveriesUntouched() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let expired = try fixture.seedDelivery(photoId: "p2", confirm: true)
    let written = try fixture.seedDelivery(photoId: "p1")
    try ageRetentionDelivery(fixture, id: expired.row.id, days: 30)
    let policy = MetadataRetentionPolicy.fromSettings(ClosureSettingsReader { _ in "0" })
    let result = await fixture.retention.run(policy: policy)
    #expect(result == MetadataRetentionResult())
    #expect(try fixture.repo.get(written.xmpPath)?.typedStatus == .written)
    #expect(try fixture.repo.get(expired.xmpPath)?.typedStatus == .synced)
    #expect(FileManager.default.fileExists(atPath: expired.backupPath))
}

@Test func retentionRejectsStaleCandidateAfterRevisionChange() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let delivery = try fixture.seedDelivery(photoId: "p1", confirm: true)
    try ageRetentionDelivery(fixture, id: delivery.row.id, days: 30)
    let candidates = try MetadataLifecycleRepo(connection: fixture.db)
        .expiredCandidates(cutoff: nowISOString(), limit: 1, sessionId: "s1")
    let candidate = try #require(candidates.first?.row)
    _ = try fixture.db.prepare("UPDATE deliveries SET revision = revision + 1 WHERE id = ?")
        .run([.int(candidate.id)])
    let result = await fixture.coordinator.finalizeForRetention(candidate, sessionId: "s1")
    #expect(result.skippedCount == 1)
    #expect(try fixture.repo.get(delivery.xmpPath)?.revision == delivery.row.revision + 1)
    #expect(FileManager.default.fileExists(atPath: delivery.backupPath))
}

@Test func retentionScopedCleanupSkipsForeignItemsAndUnconfirmedLinks() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    try fixture.addSession("s2", sourcePath: fixture.dir)
    let foreign = try fixture.seedDelivery(photoId: "p1", confirm: true, sessionId: "s2")
    _ = try fixture.repo.linkSession(xmpPath: foreign.xmpPath, sessionId: "s1")
    _ = try fixture.repo.confirm(scope: .session, sessionId: "s1", requireReloadAck: false)
    let mixed = try fixture.seedDelivery(photoId: "p2", modules: [.metadata, .culling], confirm: true)
    let linked = try fixture.seedDelivery(photoId: "p3", confirm: true)
    _ = try fixture.repo.linkSession(xmpPath: linked.xmpPath, sessionId: "s2")
    for delivery in [foreign, mixed, linked] {
        try ageRetentionDelivery(fixture, id: delivery.row.id, days: 30)
    }

    let result = await fixture.retention.run(policy: .immediate, sessionId: "s1")
    #expect(result.errors.isEmpty)
    #expect(result.scanned == 0)
    for delivery in [foreign, mixed, linked] {
        #expect(try fixture.repo.get(delivery.xmpPath) != nil)
        #expect(FileManager.default.fileExists(atPath: delivery.backupPath))
    }
}

// MARK: - 9. 会话作用域（P1-2）

/// "立即清理"传了 sessionId，就必须只动本会话。旧实现忽略该参数 → 在一个会话点
/// 清理会确认并删除**所有会话**的行与备份（备份是唯一撤销点）。
@Test func retentionScopeOnlyTouchesOwnSession() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    // 第二个会话（作用域外）。只影响 source_path 扫描，不需要照片。
    try fixture.addSession("s2", sourcePath: fixture.dir)

    // 只属于 s1 的已确认交付（seedDelivery 默认关联 s1）。
    let seeded = try fixture.seedDelivery(photoId: "p1", confirm: true)
    // 保留期 0 的 cutoff 就是"现在"；confirmed_at 带毫秒（.000Z）与 cutoff 的秒级
    // 文本比较会排到后面，所以显式回填一个旧确认时间（真实场景也是几天前）。
    _ = try fixture.db.prepare(
        "UPDATE delivery_sessions SET confirmed_at = ? WHERE session_id = ?")
        .run([.text("2026-01-01T00:00:00.000Z"), .text("s1")])
    // updated_at 是 expiredCandidates 的比较列（cutoff 取"现在"）：一起回填，
    // 避免"刚确认完的同毫秒"让候选集变成空集（否则用例会偶发假绿/假红）。
    _ = try fixture.db.prepare("UPDATE deliveries SET updated_at = ?")
        .run([.text("2026-01-01T00:00:00.000Z")])
    let scoped = MetadataRetentionPolicy(
        retentionDays: 0, isEnabled: true, includeOrphanBackups: false)

    // 作用域 = s2：一条都不能删（行与备份都在）。
    let otherScope = await fixture.retention.run(policy: scoped, sessionId: "s2")
    #expect(otherScope.deletedDeliveries == 0)
    #expect(try fixture.repo.get(seeded.xmpPath) != nil)
    #expect(FileManager.default.fileExists(atPath: seeded.backupPath))

    // 作用域 = s1：本会话的这条被回收，备份随行删除。
    let ownScope = await fixture.retention.run(policy: scoped, sessionId: "s1")
    #expect(ownScope.deletedDeliveries == 1)
    #expect(try fixture.repo.get(seeded.xmpPath) == nil)
    #expect(!FileManager.default.fileExists(atPath: seeded.backupPath))
}

// MARK: - 10. 会话作用域下推（候选查询）

/// 作用域过滤必须在 LIMIT 之前生效。更早的 s2 候选不能挤占 s1 的名额。
private func checkScopedLimit(foreignCount: Int, foreignAge: Double, ownAge: Double) async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    try fixture.addSession("s2", sourcePath: fixture.dir)
    let foreign = try (0..<foreignCount).map { index in
        let delivery = try fixture.seedDelivery(photoId: "s2p\(index)", confirm: true, sessionId: "s2")
        try ageRetentionDelivery(fixture, id: delivery.row.id, days: foreignAge - Double(index))
        return delivery
    }
    let own = try fixture.seedDelivery(photoId: "p1", confirm: true)
    try ageRetentionDelivery(fixture, id: own.row.id, days: ownAge)

    let result = await fixture.retention.run(
        policy: MetadataRetentionPolicy(
            retentionDays: 7, isEnabled: true, batchLimit: 1,
            includeOrphanBackups: false),
        sessionId: "s1")

    #expect(result.scanned == 1)
    #expect(result.deletedDeliveries == 1)
    #expect(try fixture.repo.get(own.xmpPath) == nil)
    #expect(!FileManager.default.fileExists(atPath: own.backupPath))
    for delivery in foreign {
        #expect(try fixture.repo.get(delivery.xmpPath) != nil, "作用域外的行必须原样保留")
        #expect(FileManager.default.fileExists(atPath: delivery.backupPath))
    }
}

@Test func retentionScopePushesSessionFilterIntoQuery() async throws {
    try await checkScopedLimit(foreignCount: 2, foreignAge: 30, ownAge: 20)
}

/// 9 条更早的 s2 候选超过旧实现将 LIMIT 放大 8 倍再过滤的上限。
@Test func retentionScopeLimitIsNotStarvedByForeignCandidates() async throws {
    try await checkScopedLimit(foreignCount: 9, foreignAge: 40, ownAge: 10)
}

// MARK: - 11. 会话内孤儿回收

/// 作用域运行**也要**回收孤儿（上一版直接整段跳过），但两个集合不对称：
/// 扫描根收窄到本会话 source_path，引用集合仍是全库。
@Test func retentionScopedRunReclaimsOrphansUnderOwnRootOnly() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let fileManager = FileManager.default
    let aged = Date().addingTimeInterval(-2 * 86_400)

    // s2 有自己的根目录：作用域 s1 的清理不该去别人的照片目录动手。
    let s2Root = fixture.dir + "/s2-root"
    try fileManager.createDirectory(atPath: s2Root, withIntermediateDirectories: true)
    try fixture.addSession("s2", sourcePath: s2Root)

    // 1) s1 根目录里"无引用且超龄"的受控备份：应删。
    let orphan = fixture.dir + "/p9.xmp.gather-backup-" + UUID().uuidString.lowercased()
    try Data("orphan".utf8).write(to: URL(fileURLWithPath: orphan))
    try fileManager.setAttributes([.modificationDate: aged], ofItemAtPath: orphan)

    // 2) 同目录、同样超龄，但被 s2 的交付引用：必须保留。这是"引用集合不能按会话
    //    缩小"的证伪点——缩小了它就会在本会话的清理里被当孤儿删掉。
    let referenced = try fixture.seedDelivery(photoId: "s2p0", confirm: true, sessionId: "s2")
    try fileManager.setAttributes(
        [.modificationDate: aged], ofItemAtPath: referenced.backupPath)

    // 3) s2 根目录里的超龄孤儿：作用域 s1 不扫它（扫描根是作用域的一部分）。
    let foreignOrphan = s2Root + "/p7.xmp.gather-backup-" + UUID().uuidString.lowercased()
    try Data("foreign".utf8).write(to: URL(fileURLWithPath: foreignOrphan))
    try fileManager.setAttributes([.modificationDate: aged], ofItemAtPath: foreignOrphan)

    let result = await fixture.retention.run(
        policy: MetadataRetentionPolicy(
            retentionDays: 7, isEnabled: true,
            includeOrphanBackups: true),
        sessionId: "s1")

    #expect(result.orphanBackupsDeleted == 1)
    #expect(!fileManager.fileExists(atPath: orphan))
    #expect(
        fileManager.fileExists(atPath: referenced.backupPath),
        "被别的会话引用的备份不能当孤儿删")
    #expect(fileManager.fileExists(atPath: foreignOrphan), "作用域外的目录不扫")
}

/// 退役交付、多个离线卷和相同更新时间叠加。日常用小规模，GATHER_OFFLINE_PERF=1 跑大样本。
@Test func retentionPagesAcrossOfflineVolumes() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let large = ProcessInfo.processInfo.environment["GATHER_OFFLINE_PERF"] == "1"
    let count = large ? 20_000 : 24
    let intents = large ? 4_000 : 6
    let ts = "2025-02-01T01:02:03.000Z"
    // 镜像历史库中大量已完成的意图，保留第一条未完成的意图以验证排除条件。
    try fixture.db.exec("""
        WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n < \(intents))
        INSERT INTO delivery_intents(kind, xmp_path, phase, created_at, updated_at)
        SELECT 'cleanup', 'historical-' || n, 'applied', '\(ts)', '\(ts)' FROM seq;
        """)
    _ = try fixture.db.prepare("""
        WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n < ?)
        INSERT INTO deliveries(xmp_path, status, original_target_absent, created_at, updated_at)
        SELECT ? || '/volume-' || (n % 8) || '/' || n || '.xmp', 'synced', 1, ?, ? FROM seq
        """).run([.int(Int64(count)), .text(fixture.dir), .text(ts), .text(ts)])
    let pending = try fixture.seedDelivery(photoId: "defer", confirm: true)
    let ready = try fixture.seedDelivery(photoId: "available", confirm: true)
    _ = try fixture.db.prepare("UPDATE deliveries SET updated_at = ?").run([.text(ts)])
    _ = try fixture.db.prepare("""
        INSERT INTO delivery_intents(kind, xmp_path, phase, created_at, updated_at)
        VALUES ('cleanup', ?, 'prepared', ?, ?)
        """).run([.text(pending.xmpPath), .text(ts), .text(ts)])
    let start = ContinuousClock.now
    let result = await fixture.retention.run(policy: .init(
        batchLimit: large ? 200 : 4, includeOrphanBackups: false))
    if large { print("GATHER_OFFLINE_PERF rows=\(count) intents=\(intents) elapsed=\(ContinuousClock.now - start)") }
    #expect(result.errors.isEmpty)
    #expect(result.skipped == count)
    #expect(result.deletedDeliveries == 1)
    #expect(try fixture.repo.get(ready.xmpPath) == nil)
    #expect(try fixture.repo.get(pending.xmpPath) != nil)
}
