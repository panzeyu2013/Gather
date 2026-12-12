// desktop/native/gather-core/Tests/GatherCoreTests/Services/MetadataDeliveryLifecycleTests.swift
// P1 下一波 §3.1 验收：metadata 写回的"确认 → 结束 → 备份回收"生命周期。
//
// 覆盖：
// 1. 100 张写→自动确认→finalize：0 行 / 0 备份，XMP 内容不变（只 drop 不 restore）；
// 2. 自动确认三态：无 C1 写完即 synced；C1 待重载保持 written、reload 后自动 synced；
//    metadata_sync_auto_confirm=0 保持 written（手动确认）；
// 3. 共享文件：只删本模块 item，行/备份留给最后一个模块；最后一个模块结束才删行+备份；
// 4. "先确认再结束"：未确认时 finalize 不动它，notice 带 XMP_CONFIRM_INCOMPLETE；
// 5. 崩溃点：DB 已删、备份删除失败 → 行不回来、备份保留、replay 补删后闭环；
// 6. reload-ack 门禁：C1 在用时拦 confirm，未装 C1（c1Required=false）不拦。
//
// 建库口径与 DeliveryCoordinatorTests 一致（内存 SchemaCurrent + 真实文件的文件端口）。

import Foundation
import Testing
@testable import GatherProtocol
@testable import GatherPersistence
@testable import GatherDelivery
@testable import GatherApplication
import GatherTestSupport

private func lifecycleContents(_ path: String) -> String? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return String(decoding: data, as: UTF8.self)
}

// MARK: - 1. 100 张写→自动确认→finalize

@Test func metadataLifecycleHundredFilesEndToEnd() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }

    let seeded = try (0..<100).map { try fixture.seedDelivery(photoId: "p\($0)") }

    var state = try fixture.service.state(sessionId: "s1")
    #expect(state.written == 100, "写盘后应停在待确认")
    #expect(state.synced == 0)
    #expect(state.backupCount == 100)
    #expect(state.backupBytes > 0)
    #expect(state.rows.count == 100)

    // 自动确认（无 C1：写完即确认）。
    let confirmOutcome = fixture.service.autoConfirmAfterWrite(sessionId: "s1")
    guard case .confirmed(let links, let deliveries, let items) = confirmOutcome else {
        Issue.record("自动确认应成功，实际 \(confirmOutcome)")
        return
    }
    #expect(links == 100)
    #expect(deliveries == 100)
    #expect(items == 100)

    state = try fixture.service.state(sessionId: "s1")
    #expect(state.synced == 100)
    #expect(state.written == 0)

    // 结束：100 行 + 100 备份都消失，XMP 内容一字不改。
    let finalized = try await fixture.service.finalizeSync(sessionId: "s1")
    #expect(finalized.deleted == 100)
    #expect(finalized.retained == 0)
    #expect(finalized.errors.isEmpty)
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM deliveries") == 0)
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM delivery_items") == 0)
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM delivery_sessions") == 0)
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM delivery_intents") == 0)
    for (index, delivery) in seeded.enumerated() {
        #expect(!FileManager.default.fileExists(atPath: delivery.backupPath), "备份应被删除")
        // finalize 绝不 restore：XMP 仍是写盘后的内容（不是备份里的 original-*）。
        #expect(lifecycleContents(delivery.xmpPath) == "gather-written-p\(index)")
    }
    let remaining = try fixture.service.state(sessionId: "s1")
    #expect(remaining.rows.isEmpty)
    #expect(remaining.backupCount == 0)
}

// MARK: - 2. 自动确认三态

@Test func autoConfirmWithoutCaptureOneConfirmsImmediately() throws {
    let fixture = try MetadataDeliveryFixture(gate: .noC1)
    defer { fixture.cleanup() }
    try fixture.seedDelivery(photoId: "p1")

    #expect(fixture.coordinator.reloadAckGateEnabled == false, "未装 C1 时门禁应关闭")
    let outcome = fixture.service.autoConfirmAfterWrite(sessionId: "s1")
    guard case .confirmed = outcome else {
        Issue.record("无 C1 时应直接确认，实际 \(outcome)")
        return
    }
    #expect(try fixture.service.state(sessionId: "s1").synced == 1)
}

@Test func autoConfirmDefersUntilReloadWhenCaptureOneIsActive() throws {
    let fixture = try MetadataDeliveryFixture(gate: .c1)
    defer { fixture.cleanup() }
    try fixture.seedDelivery(photoId: "p1")

    #expect(fixture.coordinator.reloadAckGateEnabled == true)
    #expect(fixture.service.autoConfirmAfterWrite(sessionId: "s1") == .deferredToReloadAck)
    #expect(try fixture.service.state(sessionId: "s1").written == 1)

    // C1 reload 成功（宿主写 reload_acked_at）后再确认。
    try fixture.markReloadAcked()
    let outcome = fixture.service.autoConfirmAfterWrite(sessionId: "s1")
    guard case .confirmed = outcome else {
        Issue.record("reload 后应自动确认，实际 \(outcome)")
        return
    }
    #expect(try fixture.service.state(sessionId: "s1").synced == 1)
}

@Test("重载回执读取失败时不开放确认，修复后按实际回执刷新")
func unreadableReloadAckDoesNotPermitConfirmation() throws {
    let fixture = try MetadataDeliveryFixture(gate: .c1)
    defer { fixture.cleanup() }
    try fixture.seedDelivery(photoId: "p1")
    #expect(try fixture.service.state(sessionId: "s1").requiresReloadAck)

    _ = try fixture.db.exec("ALTER TABLE sessions RENAME COLUMN reload_acked_at TO unavailable_ack")
    #expect(throws: DBError.self) { try fixture.service.state(sessionId: "s1") }
    _ = try fixture.db.exec("ALTER TABLE sessions RENAME COLUMN unavailable_ack TO reload_acked_at")

    try fixture.markReloadAcked()
    let refreshed = try fixture.service.state(sessionId: "s1")
    #expect(!refreshed.requiresReloadAck && refreshed.written == 1)
    #expect(try fixture.service.confirmSync(sessionId: "s1").synced == 1)
}

@Test func autoConfirmCanBeDisabledBySetting() throws {
    let fixture = try MetadataDeliveryFixture(
        gate: .noC1, settings: [MetadataDeliveryService.autoConfirmKey: "0"])
    defer { fixture.cleanup() }
    try fixture.seedDelivery(photoId: "p1")

    #expect(fixture.service.autoConfirmAfterWrite(sessionId: "s1") == .disabled)
    #expect(try fixture.service.state(sessionId: "s1").written == 1)
    // 手动确认仍然可用。
    let state = try fixture.service.confirmSync(sessionId: "s1")
    #expect(state.synced == 1)
}

@Test func legacyWiringStillRequiresReloadAck() throws {
    // 旧行为（组合根未接线）：门禁常开，无 ack 时 confirm 被挡。
    let fixture = try MetadataDeliveryFixture(gate: .legacyOn)
    defer { fixture.cleanup() }
    try fixture.seedDelivery(photoId: "p1")

    #expect(fixture.coordinator.reloadAckGateEnabled == true)
    do {
        _ = try fixture.service.confirmSync(sessionId: "s1")
        Issue.record("未 ack 且门禁开启时必须拒绝 confirm")
    } catch let error as MetadataDeliveryError {
        #expect(error == .reloadNotAcknowledged)
        #expect(error.code == "XMP_CONFIRM_REQUIRES_SYNC")
    }
    #expect(try fixture.service.state(sessionId: "s1").written == 1)
}

// MARK: - 3. 共享文件的模块作用域收尾

@Test func sharedFileFinalizeOnlyDropsOwnModuleItems() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let seeded = try fixture.seedDelivery(photoId: "p1", modules: [.culling, .metadata], confirm: true)
    #expect(seeded.row.typedStatus == .synced)

    // metadata 先结束：只删自己的 item，行与备份保留。
    let first = try await fixture.coordinator.finalize(sessionId: "s1", module: .metadata)
    #expect(first.deletedCount == 0)
    #expect(first.retainedCount == 1)
    #expect(first.errors.isEmpty)
    #expect(try fixture.repo.get(seeded.xmpPath)?.typedStatus == .synced)
    #expect(FileManager.default.fileExists(atPath: seeded.backupPath), "共享文件的备份必须留到最后")
    let itemsAfterMetadata = try fixture.repo.items(deliveryId: seeded.row.id)
    #expect(itemsAfterMetadata.map(\.module) == ["culling"])

    // culling 最后结束：删行 + 删备份。
    let second = try await fixture.coordinator.finalize(sessionId: "s1", module: .culling)
    #expect(second.deletedCount == 1)
    #expect(second.retainedCount == 0)
    #expect(try fixture.repo.get(seeded.xmpPath) == nil)
    #expect(!FileManager.default.fileExists(atPath: seeded.backupPath))
    #expect(lifecycleContents(seeded.xmpPath) == "gather-written-p1", "只 drop，绝不 restore")
}

// MARK: - 4. 先确认再结束

@Test func finalizeBeforeConfirmKeepsRowAndReportsConfirmIncomplete() async throws {
    let fixture = try MetadataDeliveryFixture()
    defer { fixture.cleanup() }
    let seeded = try fixture.seedDelivery(photoId: "p1")

    let outcome = try await fixture.service.finalizeSync(sessionId: "s1")
    #expect(outcome.deleted == 0)
    #expect(outcome.state.written == 1)
    #expect(FileManager.default.fileExists(atPath: seeded.backupPath), "未确认的备份是唯一撤销点")
    #expect(try fixture.repo.get(seeded.xmpPath)?.typedStatus == .written)
    #expect(outcome.errors.contains { $0.hasPrefix("XMP_CONFIRM_INCOMPLETE") })
    #expect(outcome.state.notices.contains { $0.hasPrefix("XMP_CONFIRM_INCOMPLETE") })
}

// MARK: - 5. 崩溃点：DB 成功 / 备份删除失败 → replay 补删

@Test func finalizeBackupFailureKeepsAppliedIntentAndReplayFinishes() async throws {
    let port = FailingRemoveFilePort(inner: FileSystemDeliveryFilePort(), failures: 1)
    let fixture = try MetadataDeliveryFixture(files: port)
    defer { fixture.cleanup() }
    let seeded = try fixture.seedDelivery(photoId: "p1", confirm: true)

    let first = try await fixture.service.finalizeSync(sessionId: "s1")
    #expect(first.deleted == 1, "行删除已提交")
    #expect(FileManager.default.fileExists(atPath: seeded.backupPath), "备份删除失败必须保留")
    #expect(first.errors.contains { $0.hasPrefix("XMP_FINALIZE_BACKUP_CLEANUP_FAILED") })
    #expect(try fixture.repo.get(seeded.xmpPath) == nil)
    // 行已删、备份未删 → applied intent 保留，等 replay 补删。
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM delivery_intents WHERE phase = 'applied'") == 1)

    let replay = try await fixture.coordinator.replay()
    #expect(replay.failedCount == 0)
    #expect(!FileManager.default.fileExists(atPath: seeded.backupPath), "startup replay 补删孤儿备份")
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM delivery_intents") == 0)
    #expect(lifecycleContents(seeded.xmpPath) == "gather-written-p1")
}

@Test("手动确认模式下，后台维护和立即清理都必须保留未确认的交付及备份", arguments: [false, true])
func manualConfirmationSurvivesMaintenance(immediate: Bool) async throws {
    let settings = [MetadataDeliveryService.autoConfirmKey: "0", "metadata_backup_retention_days": "7"]
    let fixture = try MetadataDeliveryFixture(gate: .noC1, settings: settings)
    defer { fixture.cleanup() }
    let delivery = try fixture.seedDelivery(photoId: "new")
    try #require(fixture.service.autoConfirmAfterWrite(sessionId: "s1") == .disabled)
    try #require(try fixture.service.state(sessionId: "s1").written == 1)
    let policy = immediate ? MetadataRetentionPolicy.immediate :
        MetadataRetentionPolicy.fromSettings(ClosureSettingsReader { settings[$0.rawValue] })
    let result = await fixture.retention.run(policy: policy, sessionId: immediate ? "s1" : nil)
    let state = try fixture.service.state(sessionId: "s1")
    #expect(result.errors.isEmpty)
    #expect(result.deletedDeliveries == 0)
    #expect(state.written == 1)
    #expect(state.synced == 0)
    #expect(FileManager.default.fileExists(atPath: delivery.backupPath))
    #expect(try rowCount(fixture.db, "SELECT COUNT(*) FROM delivery_sessions WHERE confirmed_at <> ''") == 0)
}

@Suite("交付批次与工作区目标")
struct DeliveryBatchTests {
    @Test("显式工作区目标覆盖主机检测，切换清除历史回执，删除释放配置")
    func targetOverridesHostPerWorkspace() throws {
        let fx = try MetadataDeliveryFixture(gate: .c1)
        defer { fx.cleanup() }
        try fx.addSession("s2", sourcePath: fx.dir)
        let sessions = SessionRepo(connection: fx.db)
        let reloads = sessions.reloads
        try fx.seedDelivery(photoId: "m")
        try fx.markReloadAcked()
        let auto = try #require(fx.service.state(sessionId: "s1").batch)
        #expect(auto.target == .automatic && auto.requiresReload)
        try reloads.setTarget(.folder, sessionId: "s1")
        #expect(try reloads.reloadAck(sessionId: "s1") == nil)
        let folder = try #require(fx.service.state(sessionId: "s1").batch)
        #expect(folder.target == .folder && !folder.requiresReload)
        #expect(try fx.service.state(sessionId: "s2").batch?.target == .automatic)
        #expect(throws: GatherError.self) { try reloads.prepare(sessionId: "s1", batch: folder) }
        #expect(throws: GatherError.self) { try fx.service.confirmSync(sessionId: "s1", batch: auto) }
        #expect(try fx.service.confirmSync(sessionId: "s1", batch: folder).synced == 1)
        #expect(try reloads.reloadAck(sessionId: "s1") == nil)
        #expect(try sessions.delete(id: "s1"))
        try fx.addSession("s1", sourcePath: fx.dir)
        #expect(try fx.service.state(sessionId: "s1").batch?.target == .automatic)
    }

    @Test("手动与脚本回执必须匹配整个会话，拒绝同数换批和修订变化", arguments: [true, false])
    func rejectsChangedReloadBatch(replace: Bool) throws {
        let fx = try MetadataDeliveryFixture(gate: .noC1)
        defer { fx.cleanup() }
        let reloads = SessionReloadAckRepo(connection: fx.db)
        try reloads.setTarget(.captureOne, sessionId: "s1")
        let old = try fx.seedDelivery(photoId: "old", modules: [.culling])
        _ = try fx.db.exec("UPDATE deliveries SET base_values_json = '{\"rating\":3}'")
        let snapshot = try #require(fx.service.state(sessionId: "s1").batch)
        #expect(snapshot.requiresReload && snapshot.reloadable)
        #expect(snapshot.revisions == [old.row.id: 1])
        let script = try reloads.prepare(sessionId: "s1", batch: snapshot)
        try #require(script.photos.first?.canVerify == true)
        if replace {
            _ = try fx.db.exec("DELETE FROM deliveries")
            try fx.seedDelivery(photoId: "new", modules: [.culling])
        } else {
            _ = try fx.db.exec("UPDATE deliveries SET revision = revision + 1")
        }
        let current = try #require(fx.service.state(sessionId: "s1").batch)
        #expect(current.revisions.count == snapshot.revisions.count)
        #expect(throws: GatherError.self) { try reloads.prepare(sessionId: "s1", batch: snapshot) }
        #expect(try !reloads.acknowledge(script))
        #expect(throws: GatherError.self) {
            try reloads.acknowledgeManual(sessionId: "s1", batch: snapshot, automatic: false)
        }
        #expect(throws: GatherError.self) {
            try reloads.acknowledgeManual(sessionId: "s1", batch: nil, automatic: false)
        }
        #expect(try reloads.reloadAck(sessionId: "s1") == nil)
        #expect(try reloads.acknowledgeManual(sessionId: "s1", batch: current, automatic: false))
        let adapter = fx.coordinator.adapter(for: .culling)
        #expect(throws: GatherError.self) { try adapter.confirm(sessionId: "s1", batch: snapshot) }
        #expect(try adapter.confirm(sessionId: "s1", batch: current).deliveriesSynced == 1)
    }

    @Test("旧快照不能确认、恢复或清理新版本，当前快照仍可清理")
    func staleCleanupNeverRestoresOrDeletes() async throws {
        let fx = try MetadataDeliveryFixture(gate: .noC1)
        defer { fx.cleanup() }
        let original = try fx.seedDelivery(photoId: "old", confirm: true)
        let snapshot = try #require(fx.service.state(sessionId: "s1").batch)
        _ = try fx.db.exec("UPDATE deliveries SET revision = revision + 1")
        #expect(throws: GatherError.self) { try fx.service.confirmSync(sessionId: "s1", batch: snapshot) }
        await #expect(throws: GatherError.self) {
            try await fx.service.finalizeSync(sessionId: "s1", batch: snapshot)
        }
        await #expect(throws: GatherError.self) {
            try await fx.coordinator.cleanup(sessionId: "s1", module: .metadata, batch: snapshot)
        }
        let stale = await fx.retention.run(policy: .immediate, sessionId: "s1", batch: snapshot)
        #expect(!stale.errors.isEmpty && stale.deletedDeliveries == 0)
        #expect(lifecycleContents(original.xmpPath) == "gather-written-old")
        #expect(lifecycleContents(original.backupPath) == "original-old")
        let current = try #require(fx.service.state(sessionId: "s1").batch)
        let result = await fx.retention.run(policy: .immediate, sessionId: "s1", batch: current)
        #expect(result.deletedDeliveries == 1 && result.errors.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: original.backupPath))
    }

    @Test("人脸和相似度不能用旧批次确认，也不能借清理提前回放文件操作",
          arguments: [DeliveryModule.faceKeyword, .similarity])
    func checksBeforeReplay(module: DeliveryModule) async throws {
        let fx = try MetadataDeliveryFixture()
        defer { fx.cleanup() }
        let stale = try #require(fx.service.state(sessionId: "s1").batch)
        let file = try fx.seedDelivery(photoId: "retry", modules: [module])
        let batch = try #require(fx.service.state(sessionId: "s1").batch)
        let adapter = fx.coordinator.adapter(for: module)
        #expect(throws: GatherError.self) { try adapter.confirmSync(sessionId: "s1", batch: stale) }
        try adapter.confirmSync(sessionId: "s1", batch: batch)
        let row = try #require(try fx.repo.get(file.xmpPath))
        let intents = DeliveryIntentRepo(connection: fx.db)
        _ = try intents.prepare(
            kind: .cleanup, xmpPath: file.xmpPath,
            payload: DeliveryCleanupPayload(delivery: row, photoPath: row.photoPath, module: module).json)
        await #expect(throws: GatherError.self) { try await adapter.cleanupSync(sessionId: "s1", batch: stale) }
        #expect(try intents.pending().prepared.count == 1)
        #expect(lifecycleContents(file.xmpPath) == "gather-written-retry")
        let result = try await adapter.cleanupSync(sessionId: "s1", batch: batch)
        #expect(result.errors.isEmpty)
        #expect(try fx.repo.get(file.xmpPath) == nil)
        #expect(lifecycleContents(file.xmpPath) == "original-retry")
    }

    @Test("模板含阻断项时，同批元数据的确认也回滚")
    func rollsBackPartialConfirmation() throws {
        let fx = try MetadataDeliveryFixture()
        defer { fx.cleanup() }
        let meta = try fx.seedDelivery(photoId: "m")
        try fx.seedDelivery(photoId: "t", modules: [.template])
        _ = try fx.db.exec("UPDATE delivery_items SET status = 'pending' WHERE photo_id = 't'")
        let batch = try #require(fx.service.state(sessionId: "s1").batch)
        #expect(throws: MetadataDeliveryError.self) { try fx.service.confirmSync(sessionId: "s1", batch: batch) }
        #expect(try fx.repo.get(meta.xmpPath) == meta.row)
        #expect(try rowCount(fx.db, "SELECT COUNT(*) FROM delivery_sessions WHERE confirmed_at <> ''") == 0)
    }

    @Test("共享交付的条目在检查后被改写时，不按旧版本删除")
    func retainsRewrittenSharedItems() throws {
        let fx = try MetadataDeliveryFixture()
        defer { fx.cleanup() }
        let file = try fx.seedDelivery(photoId: "shared", modules: [.metadata, .culling], confirm: true)
        _ = try fx.db.exec("UPDATE deliveries SET revision = revision + 1")
        #expect(throws: DeliveryRepoError.self) {
            try fx.repo.deleteItems(xmpPath: file.xmpPath, module: .metadata, statuses: [.synced], expected: file.row)
        }
        #expect(try fx.repo.items(deliveryId: file.row.id).count == 2)
    }

    @Test("多模块交付结束时保持一次读取的授权范围")
    func finalizesBothModulesWithOneSnapshot() async throws {
        let fx = try MetadataDeliveryFixture()
        defer { fx.cleanup() }
        try fx.seedDelivery(photoId: "m", confirm: true)
        try fx.seedDelivery(photoId: "t", modules: [.template], confirm: true)
        try fx.seedDelivery(photoId: "both", modules: [.metadata, .template], confirm: true)
        let snapshot = try #require(fx.service.state(sessionId: "s1").batch)
        let outcome = try await fx.service.finalizeSync(sessionId: "s1", batch: snapshot)
        #expect(outcome.deleted == 3)
        #expect(outcome.state.synced == 0)
        #expect(outcome.errors.isEmpty)
    }

    @Test("过期回收按全部关联工作区的目标检查重载")
    func retentionUsesWorkspaceTarget() async throws {
        let fx = try MetadataDeliveryFixture(gate: .noC1)
        defer { fx.cleanup() }
        let delivery = try fx.seedDelivery(photoId: "shared", confirm: true)
        try fx.addSession("s2", sourcePath: fx.dir)
        let reloads = SessionReloadAckRepo(connection: fx.db)
        try reloads.setTarget(.folder, sessionId: "s1")
        try reloads.setTarget(.captureOne, sessionId: "s2")
        _ = try fx.db.prepare("""
            INSERT INTO delivery_sessions(delivery_id, session_id, confirmed_at, created_at)
            VALUES (?, 's2', 'confirmed', 'now')
            """).run([.int(delivery.row.id)])
        let policy = MetadataRetentionPolicy(retentionDays: 0, includeOrphanBackups: false)
        let pending = await fx.retention.run(policy: policy, sessionId: "s1")
        #expect(pending.skipped == 1 && pending.deletedDeliveries == 0)
        try fx.markReloadAcked(sessionId: "s2")
        let released = await fx.retention.run(policy: policy, sessionId: "s1")
        #expect(released.deletedDeliveries == 1)
    }
}
