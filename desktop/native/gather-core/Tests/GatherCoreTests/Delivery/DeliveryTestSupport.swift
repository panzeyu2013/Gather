// desktop/native/gather-core/Tests/GatherCoreTests/Delivery/DeliveryTestSupport.swift
// 交付存储、协调器和文件阶段测试共用的夹具。

import Foundation
import Testing
import GatherTestSupport
@testable import GatherDelivery
@testable import GatherPersistence
@testable import GatherProtocol

enum DeliveryTestSupport {
    static let sessionId = "s1"
    static let otherSessionId = "s2"
    static let photoId = "p1"
    static let xmpPath = "/v/IMG_1.xmp"
    static let photoPath = "/v/IMG_1.jpg"
    static let backupPath = "/v/IMG_1.xmp.gather-backup-test"

    static func makeDB() throws -> DBConnection {
        let db = try makeVersionedTestDB()
        try insertAckedSession(db, sessionId)
        try insertAckedSession(db, otherSessionId)
        try insertPhoto(db, id: photoId, sessionId: sessionId)
        return db
    }

    static func insertAckedSession(_ db: DBConnection, _ id: String) throws {
        _ = try db.prepare("""
            INSERT INTO sessions (id, name, status, reload_acked_at, created_at, updated_at)
            VALUES (?, '', 'draft', '2026-01-01T00:00:00.000Z',
                    '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')
            """).run([.text(id)])
    }

    static func insertPhoto(_ db: DBConnection, id: String, sessionId: String) throws {
        try GatherTestSupport.insertPhoto(db, id: id, sessionId: sessionId, filepath: "/photos/\(id).jpg")
    }

    static func tableSQL(_ db: DBConnection, _ table: String) throws -> String? {
        try db.prepare("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?")
            .get([.text(table)])?[0].textValue
    }

    /// 提取 CHECK (column IN ('a','b',...)) 的允许值，用于校验 Swift 枚举。
    static func checkValues(_ sql: String, column: String) throws -> Set<String> {
        let marker = column + " IN ("
        let range = try #require(sql.range(of: marker), "缺少 CHECK 约束 \(column)")
        let rest = sql[range.upperBound...]
        let end = try #require(rest.firstIndex(of: ")"), "CHECK 约束未闭合 \(column)")
        return Set(rest[..<end].split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        })
    }

    /// 建一条 synced 交付（可选关联本会话与 culling item）。
    @discardableResult
    static func makeSyncedDelivery(
        repo: DeliveryRepo,
        xmpPath: String = xmpPath,
        photoPath: String = photoPath,
        revision: Int64 = 1,
        backupPath: String = backupPath,
        baseFingerprint: String = "fp-base",
        sessionId: String? = sessionId,
        itemModule: DeliveryModule? = nil,
        itemStatus: DeliveryItemStatus = .written
    ) throws -> DeliveryRow {
        _ = try repo.createOrGet(
            xmpPath: xmpPath, photoPath: photoPath, revision: revision)
        if let sessionId {
            _ = try repo.linkSession(xmpPath: xmpPath, sessionId: sessionId)
        }
        if let itemModule {
            _ = try repo.upsertItem(
                xmpPath: xmpPath,
                photoId: photoId,
                module: itemModule,
                status: itemStatus
            )
        }
        let owner = "fixture"
        _ = try repo.markWriting(xmpPath: xmpPath, revision: revision, leaseOwner: owner)
        _ = try repo.prepareBackup(
            xmpPath: xmpPath, revision: revision, leaseOwner: owner, backupPath: backupPath)
        _ = try repo.markWritten(
            xmpPath: xmpPath,
            revision: revision,
            leaseOwner: owner,
            baseFingerprint: baseFingerprint,
            baseValues: .object([:]),
            backupPath: backupPath
        )
        _ = try repo.markSynced(xmpPath: xmpPath, revision: revision)
        guard let row = try repo.get(xmpPath) else {
            throw DeliveryTestSupportError.rowMissing
        }
        return row
    }

    static func cleanupPayload(
        for row: DeliveryRow,
        action: DeliveryIntentAction = .cleanup,
        module: DeliveryModule? = .culling
    ) -> DeliveryCleanupPayload {
        DeliveryCleanupPayload(
            delivery: row,
            photoPath: row.photoPath,
            action: action,
            module: module
        )
    }
}

enum DeliveryTestSupportError: Error {
    case rowMissing
}

enum DeliveryTestFileError: Error, Equatable {
    case missingBackup(String)
}
