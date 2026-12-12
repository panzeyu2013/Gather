// desktop/native/gather-core/Sources/GatherPersistence/Database/Repositories/SessionReloadAckRepo.swift
// P2：sessions.reload_acked_at 的读/清下沉，Delivery 不再内联 sessions SQL。

import Foundation
import GatherProtocol

public struct SessionReloadAckRepo: Sendable {
    public struct Batch: Sendable {
        fileprivate let sessionId: String
        fileprivate let targets: [Target]

        public var photos: [CaptureOneReloadTarget] { targets.map(\.photo) }
    }

    fileprivate struct Target: Equatable, Sendable {
        let id: Int64
        let revision: Int64
        let photo: CaptureOneReloadTarget
        let writePath: String
        let updatedAt: String
    }

    private let connection: DBConnection

    public init(connection: DBConnection) {
        self.connection = connection
    }

    public func reloadAck(sessionId: String) throws -> String? {
        try connection.prepare("SELECT reload_acked_at FROM sessions WHERE id = ?")
            .get([.text(sessionId)])?[0].textValue
    }

    /// 旧版回执可能未覆盖全部照片，或未核对 C1 的实际值。待确认交付重新取证。
    public func upgradeLegacyReceipts() throws {
        let marker = "migration.c1_verified_reload_metadata_fields"
        let settings = SettingsRepo(connection: connection)
        try connection.transaction(.immediate) {
            guard try settings.get(key: marker) == nil else { return }
            _ = try connection.prepare("""
                UPDATE sessions SET reload_acked_at = NULL
                WHERE reload_acked_at IS NOT NULL AND id IN (
                    SELECT ds.session_id FROM delivery_sessions ds
                    JOIN deliveries d ON d.id = ds.delivery_id
                    WHERE d.status IN ('written', 'synced') AND ds.confirmed_at = ''
                )
                """).run([])
            try settings.upsert(key: marker, value: "1")
        }
    }

    public func prepare(sessionId: String) throws -> Batch {
        try connection.transaction(.deferred) {
            guard try connection.prepare("SELECT id FROM sessions WHERE id = ?")
                .get([.text(sessionId)]) != nil else { throw GatherError(code: .SESSION_NOT_FOUND) }
            return Batch(sessionId: sessionId, targets: try targets(sessionId: sessionId))
        }
    }

    /// 写入会话回执时重新比较快照，保证重载期间的新写回也需要自己的回执。
    public func acknowledge(_ batch: Batch) throws -> Bool {
        try connection.transaction(.immediate) {
            guard batch.photos.allSatisfy(\.canVerify),
                  try targets(sessionId: batch.sessionId) == batch.targets else { return false }
            return try SessionRepo(connection: connection)
                .setReloadAckedAt(sessionId: batch.sessionId, iso: nowISOString())
        }
    }

    private func targets(sessionId: String) throws -> [Target] {
        let rows = try connection.prepare("""
            SELECT d.id, d.revision, d.photo_path, d.xmp_path, d.updated_at, d.base_values_json,
                   di.attributes_json, di.keywords
            FROM delivery_sessions ds JOIN deliveries d ON d.id = ds.delivery_id
            LEFT JOIN delivery_items di ON di.delivery_id = d.id AND di.status IN ('written', 'synced')
            WHERE ds.session_id = ? AND ds.confirmed_at = '' AND d.status IN ('written', 'synced')
            ORDER BY d.photo_path, d.id
            """).query([.text(sessionId)])
        let byDelivery = Dictionary(grouping: rows, by: { $0[0].intValue ?? 0 })
        var seen = Set<Int64>()
        return try rows.compactMap { row in
            let id = row[0].intValue ?? 0
            guard seen.insert(id).inserted else { return nil }
            let writes = try (byDelivery[id] ?? []).compactMap { item -> ReloadWrite? in
                guard let attributesJSON = item[6].textValue else { return nil }
                return ReloadWrite(
                    attributes: try JSONValue.parse(attributesJSON).objectValue ?? [:],
                    addedKeywords: try JSONValue.parse(item[7].textValue ?? "[]").arrayValue ?? [])
            }
            return Target(
                id: id, revision: row[1].intValue ?? 0,
                photo: Self.reloadTarget(
                    path: row[2].textValue ?? "",
                    values: try JSONValue.parse(row[5].textValue ?? "{}").objectValue ?? [:],
                    writes: writes),
                writePath: row[3].textValue ?? "",
                updatedAt: row[4].textValue ?? "")
        }
    }

    private struct ReloadWrite {
        let attributes: [String: JSONValue]
        let addedKeywords: [String]

        var hasKeywordIntent: Bool {
            !addedKeywords.isEmpty || attributes["keywords"] != nil || attributes["keywords_mode"] != nil
        }

        var hasKeywordAddition: Bool {
            !addedKeywords.isEmpty || !(attributes["keywords"]?.arrayValue ?? []).isEmpty
                || !(attributes["keywords_added"]?.arrayValue ?? []).isEmpty
        }
    }

    private static func reloadTarget(
        path: String, values: [String: JSONValue], writes: [ReloadWrite]
    ) -> CaptureOneReloadTarget {
        let keys = Set(writes.flatMap { $0.attributes.keys })
        let rating = (writes.isEmpty || keys.contains("rating") ? values["rating"] : nil)?.numberValue
            .flatMap { Int(exactly: $0) }.flatMap { (0...5).contains($0) ? $0 : nil }
        let colorTag = (writes.isEmpty || keys.contains("label") ? values["label"] : nil)?.stringValue.flatMap { label in
            if label.isEmpty { return C1ColorTagMapping.rawValue(for: .none) }
            return CaptureOneColorLabel.allCases.first {
                $0.rawValue.caseInsensitiveCompare(label) == .orderedSame
            }.map(C1ColorTagMapping.rawValue(for:))
        }
        let keywordIntent = writes.contains(where: \.hasKeywordIntent)
        var keywords: [String]?
        if keywordIntent || writes.isEmpty {
            keywords = values["keywords"]?.arrayValue
            if keywords == nil, keywordIntent, !writes.contains(where: \.hasKeywordAddition) {
                keywords = []
            }
        }

        let description = values["descriptive"]?.objectValue ?? [:]
        var changedText = Set<String>()
        for write in writes {
            if let fields = write.attributes["descriptive"]?.objectValue {
                changedText.formUnion(fields.keys)
            }
        }
        if writes.isEmpty { changedText.formUnion(description.keys) }
        var unsupported = (keys.contains("rating") && rating == nil)
            || (keys.contains("label") && colorTag == nil) || (keywordIntent && keywords == nil)
            || !keys.isDisjoint(with: ["dateTaken", "latitude", "longitude"])
        var textFields: [CaptureOneReloadTextField: String] = [:]
        for key in changedText {
            guard let field = CaptureOneReloadTextField(rawValue: key) else {
                unsupported = true
                continue
            }
            // XMP clears are represented by an absent property in the reread snapshot.
            textFields[field] = description[key]?.stringValue ?? ""
        }
        return CaptureOneReloadTarget(
            photoPath: path, rating: rating, colorTag: colorTag, keywords: keywords,
            textFields: textFields, hasUnverifiedFields: unsupported)
    }

    /// 清掉该交付关联会话的 reload-ack；返回实际清零的会话数。
    @discardableResult
    public func clearReloadAcks(forXmpPath xmpPath: String, timestamp: String) throws -> Int {
        let path = TSPath.normalize(xmpPath)
        return try connection.prepare("""
            UPDATE sessions SET reload_acked_at = NULL, updated_at = ?
            WHERE reload_acked_at IS NOT NULL AND id IN (
                SELECT ds.session_id FROM delivery_sessions ds
                JOIN deliveries d ON d.id = ds.delivery_id WHERE d.xmp_path = ?
            )
            """).run([.text(timestamp), .text(path)])
    }

    func clearReloadAck(sessionId: String, timestamp: String) throws {
        _ = try connection.prepare("""
            UPDATE sessions SET reload_acked_at = NULL, updated_at = ?
            WHERE id = ? AND reload_acked_at IS NOT NULL
            """).run([.text(timestamp), .text(sessionId)])
    }
}
