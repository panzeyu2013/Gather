// desktop/native/gather-core/Sources/GatherPersistence/Database/Repositories/SessionReloadAckRepo.swift
// P2：sessions.reload_acked_at 的读/清下沉，Delivery 不再内联 sessions SQL。

import Foundation
import GatherProtocol

public struct SessionReloadAckRepo: Sendable {
    public struct Batch: Sendable {
        fileprivate let snapshot: DeliveryBatch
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

    static let targetPrefix = "delivery.target."

    private static var stale: GatherError {
        GatherError.invalidParameter(field: "batch", reason: "交付批次或目标已变化，请刷新后重试")
    }

    package func target(sessionId: String) throws -> DeliveryBatch.Target {
        guard let value = try SettingsRepo(connection: connection).get(key: Self.targetPrefix + sessionId)?.value
        else { return .automatic }
        guard let target = DeliveryBatch.Target(rawValue: value) else { throw Self.stale }
        return target
    }

    public func setTarget(_ target: DeliveryBatch.Target, sessionId: String) throws {
        try connection.transaction(.immediate) {
            try requireSession(sessionId)
            guard try self.target(sessionId: sessionId) != target else { return }
            try SettingsRepo(connection: connection).upsert(key: Self.targetPrefix + sessionId, value: target.rawValue)
            try clearReloadAck(sessionId: sessionId, timestamp: nowISOString())
        }
    }

    private func requireSession(_ id: String) throws {
        guard try connection.prepare("SELECT 1 FROM sessions WHERE id = ?").get([.text(id)]) != nil else {
            throw GatherError(code: .SESSION_NOT_FOUND)
        }
    }

    /// 把摘要、门禁、回执与所有模块的交付身份固定在同一次读取中。
    public func read<T>(
        sessionId: String, automatic: Bool, _ body: (DeliveryBatch, String?) throws -> T
    ) throws -> T {
        try connection.transaction(.deferred) {
            let snapshot = try batch(sessionId: sessionId, automatic: automatic)
            return try body(snapshot, reloadAck(sessionId: sessionId))
        }
    }

    package func batch(sessionId: String, automatic: Bool) throws -> DeliveryBatch {
        let target = try target(sessionId: sessionId)
        let rows = try connection.prepare("""
            SELECT d.id, d.revision, ds.confirmed_at = '' AND d.status IN ('written','synced')
            FROM delivery_sessions ds JOIN deliveries d ON d.id = ds.delivery_id WHERE ds.session_id = ?
            """).query([.text(sessionId)])
        var revisions = [Int64: Int64](minimumCapacity: rows.count)
        var reloadable = false
        for row in rows {
            guard let id = row[0].intValue, let revision = row[1].intValue else { throw Self.stale }
            revisions[id] = revision
            reloadable = reloadable || row[2].intValue == 1
        }
        return DeliveryBatch(sessionId: sessionId, target: target, requiresReload: target.requiresReload(automatic),
                             revisions: revisions, reloadable: reloadable)
    }

    /// 手动回执不要求脚本可读全部字段，但必须对应用户看到的文件版本。
    public func acknowledgeManual(sessionId: String, batch expected: DeliveryBatch?, automatic: Bool) throws -> Bool {
        try connection.transaction(.immediate) {
            try requireSession(sessionId)
            let current = try batch(sessionId: sessionId, automatic: automatic)
            guard current.requiresReload, expected == current, try connection.prepare("""
                SELECT 1 FROM delivery_sessions ds JOIN deliveries d ON d.id = ds.delivery_id
                WHERE ds.session_id = ? AND d.status IN ('written','synced') LIMIT 1
                """).get([.text(sessionId)]) != nil else { throw Self.stale }
            return try SessionRepo(connection: connection).setReloadAckedAt(sessionId: sessionId, iso: nowISOString())
        }
    }

    public func prepare(sessionId: String, batch expected: DeliveryBatch? = nil) throws -> Batch {
        try connection.transaction(.deferred) {
            try requireSession(sessionId)
            let current = try batch(sessionId: sessionId, automatic: true)
            guard current.requiresReload, expected == nil || current == expected else { throw Self.stale }
            return Batch(snapshot: current, targets: try targets(sessionId: sessionId))
        }
    }

    public func acknowledge(_ batch: Batch) throws -> Bool {
        try connection.transaction(.immediate) {
            let id = batch.snapshot.sessionId
            guard !batch.targets.isEmpty, batch.photos.allSatisfy(\.canVerify),
                  try self.batch(sessionId: id, automatic: true) == batch.snapshot,
                  try targets(sessionId: id) == batch.targets else { return false }
            return try SessionRepo(connection: connection).setReloadAckedAt(sessionId: id, iso: nowISOString())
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
