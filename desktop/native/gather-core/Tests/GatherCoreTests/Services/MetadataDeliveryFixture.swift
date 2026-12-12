// 元数据交付生命周期和保留期共用的测试夹具。每例独立数据库、目录及文件锁。
import Foundation
import Testing
import GatherApplication
import GatherDelivery
import GatherPersistence
import GatherProtocol
import GatherTestSupport

struct MetadataDeliveryFixture {
    enum Gate {
        case noC1, c1, legacyOn
    }

    struct SeededDelivery {
        let row: DeliveryRow
        let xmpPath: String
        let backupPath: String
    }

    let db: DBConnection
    let dir: String
    let repo: DeliveryRepo
    let coordinator: DeliveryCoordinator
    let service: MetadataDeliveryService
    let retention: MetadataRetentionService

    init(
        gate: Gate = .noC1,
        settings: [String: String] = [:],
        files: any DeliveryFilePort = FileSystemDeliveryFilePort()
    ) throws {
        let c1Required: (@Sendable () -> Bool)?
        switch gate {
        case .noC1: c1Required = { false }
        case .c1: c1Required = { true }
        case .legacyOn: c1Required = nil
        }
        db = try makeTestDB()
        dir = try makeTempDir()
        repo = DeliveryRepo(connection: db)
        coordinator = DeliveryCoordinator(
            connection: db,
            deliveryRepo: repo,
            intentRepo: DeliveryIntentRepo(connection: db),
            files: files,
            fileLock: XMPFileLock(),
            fingerprint: { _ in "fixture-fp" },
            resolvePhotoPath: { _, delivery in delivery.photoPath },
            requireReloadAck: true,
            c1Required: c1Required
        )
        let lifecycle = MetadataLifecycleRepo(connection: db)
        service = MetadataDeliveryService(
            lifecycle: lifecycle,
            coordinator: coordinator,
            settings: ClosureSettingsReader { settings[$0.rawValue] }
        )
        retention = MetadataRetentionService(lifecycle: lifecycle, coordinator: coordinator)
        try addSession("s1", sourcePath: dir)
    }

    func cleanup() {
        db.close()
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// source_path 为孤儿备份的扫描根，跨会话测试可让它和照片目录不同。
    func addSession(_ id: String, sourcePath: String) throws {
        _ = try db.prepare("""
            INSERT INTO sessions (id, name, status, source_path, created_at, updated_at)
            VALUES (?, '', 'draft', ?, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')
            """).run([.text(id), .text(sourcePath)])
    }

    func markReloadAcked(sessionId: String = "s1") throws {
        _ = try db.prepare("UPDATE sessions SET reload_acked_at = ? WHERE id = ?")
            .run([.text("2026-02-01T00:00:00.000Z"), .text(sessionId)])
    }

    /// 按需插入照片，创建真实的照片、XMP 和备份文件，并通过交付接口推进到 written 或 synced。
    @discardableResult
    func seedDelivery(
        photoId: String,
        modules: [DeliveryModule] = [.metadata],
        confirm: Bool = false,
        sessionId: String = "s1"
    ) throws -> SeededDelivery {
        let photoPath = try writeTempFile(in: dir, name: photoId + ".jpg", content: Data("photo-".utf8))
        try insertPhoto(db, id: photoId, sessionId: sessionId, filepath: photoPath)
        let xmpName = TSPath.basename(TSPath.xmpSidecarPath(photoPath))
        let xmpPath = try writeTempFile(in: dir, name: xmpName, content: Data("gather-written-\(photoId)".utf8))
        let backupPath = try writeTempFile(
            in: dir, name: xmpName + ".gather-backup-" + UUID().uuidString.lowercased(),
            content: Data("original-\(photoId)".utf8))

        _ = try repo.createOrGet(
            xmpPath: xmpPath, photoPath: photoPath, revision: 1,
            baseFingerprint: "fixture-fp", baseValues: .object([:]))
        for module in modules {
            _ = try repo.upsertItem(
                xmpPath: xmpPath, photoId: photoId, module: module,
                attributes: ["rating": .number(3)], status: .pending)
        }
        _ = try repo.linkSession(xmpPath: xmpPath, sessionId: sessionId)
        let owner = UUID().uuidString
        _ = try repo.claimWriting(xmpPath: xmpPath, revision: 1, leaseOwner: owner)
        let written = try #require(try repo.markWritten(
            xmpPath: xmpPath, revision: 1, leaseOwner: owner,
            baseFingerprint: "fixture-fp", baseValues: .object([:]), backupPath: backupPath))
        for item in try repo.items(deliveryId: written.id) {
            _ = try repo.markItem(itemId: item.id, status: .written)
        }
        if confirm {
            for module in modules {
                _ = try repo.confirm(
                    scope: .module, sessionId: sessionId, module: module, requireReloadAck: false)
            }
        }
        let row = try #require(try repo.get(xmpPath))
        return SeededDelivery(row: row, xmpPath: xmpPath, backupPath: backupPath)
    }
}
