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
