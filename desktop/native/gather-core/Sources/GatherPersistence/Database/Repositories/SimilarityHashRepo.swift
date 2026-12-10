// desktop/native/gather-core/Sources/GatherPersistence/Database/Repositories/SimilarityHashRepo.swift
// 版本化哈希与旧快照分开保存。现行分析只复用同一提取配置和源文件的产物。
import Foundation

/// Identity of the pixel extraction and dHash algorithm used by the persisted hash.
public enum SimilarityHashProfile {
    public static let canonicalDimension = 256
    public static let canonical = value(maxDimension: canonicalDimension)

    public static func value(maxDimension: Int) -> String {
        "dhash64.imageio-gray9x8-v1.\(maxDimension)"
    }
}

/// similarity_hashes 行（analyze 的 size/mtime 复用判定）。
public struct SimilarityHashRecord: Equatable, Sendable {
    public let photoId: String
    public let hashHex: String
    public let fileSize: Int
    public let fileMtimeMs: Double

    public init(photoId: String, hashHex: String, fileSize: Int, fileMtimeMs: Double) {
        self.photoId = photoId
        self.hashHex = hashHex
        self.fileSize = fileSize
        self.fileMtimeMs = fileMtimeMs
    }
}

/// analyze 解码写入行（批量 UPSERT 的输入）。
public struct SimilarityHashWrite: Equatable, Sendable {
    public let sessionId: String
    public let photoId: String
    public let hashHex: String
    public let fileSize: Int
    public let fileMtimeMs: Double
    public let profile: String?
    public let assetFileId: String?

    public init(
        sessionId: String,
        photoId: String,
        hashHex: String,
        fileSize: Int,
        fileMtimeMs: Double,
        profile: String? = nil,
        assetFileId: String? = nil
    ) {
        self.sessionId = sessionId
        self.photoId = photoId
        self.hashHex = hashHex
        self.fileSize = fileSize
        self.fileMtimeMs = fileMtimeMs
        self.profile = profile
        self.assetFileId = assetFileId
    }
}

/// reuse 候选：similarity_hashes JOIN photos 的 asset_file_id。
public struct SimilarityHashCandidate: Equatable, Sendable {
    public let id: Int64
    public let photoId: String
    public let hashHex: String
    public let fileSize: Int
    public let fileMtimeMs: Double
    public let assetFileId: String

    public init(
        id: Int64,
        photoId: String,
        hashHex: String,
        fileSize: Int,
        fileMtimeMs: Double,
        assetFileId: String
    ) {
        self.id = id
        self.photoId = photoId
        self.hashHex = hashHex
        self.fileSize = fileSize
        self.fileMtimeMs = fileMtimeMs
        self.assetFileId = assetFileId
    }
}

/// photos 的 (id, asset_file_id) 投影。
public struct PhotoAssetFileRef: Equatable, Sendable {
    public let photoId: String
    public let assetFileId: String

    public init(photoId: String, assetFileId: String) {
        self.photoId = photoId
        self.assetFileId = assetFileId
    }
}

public final class SimilarityHashRepo {
    private let connection: DBConnection

    public init(connection: DBConnection) {
        self.connection = connection
    }

    /// 当前照片的同一提取配置下的全部已知哈希。nil 专用于旧结果的阈值重聚类。
    public func getRecords(sessionId: String, profile: String? = nil) throws -> [SimilarityHashRecord] {
        let rows: [DBRow]
        if let profile {
            rows = try connection.prepare("""
                SELECT h.photo_id, h.hash_hex, h.file_size, h.file_mtime_ms
                FROM photos p
                JOIN similarity_hash_artifacts h
                  ON h.photo_id = p.id AND h.profile = ? AND h.asset_file_id IS p.asset_file_id
                WHERE p.session_id = ?
                """).query([.text(profile), .text(sessionId)])
        } else {
            rows = try connection.prepare("""
                SELECT photo_id, hash_hex, file_size, file_mtime_ms FROM similarity_hashes WHERE session_id = ?
                """).query([.text(sessionId)])
        }
        return rows.map { row in
            SimilarityHashRecord(
                photoId: row[0].textValue ?? "",
                hashHex: row[1].textValue ?? "",
                fileSize: Int(row[2].intValue ?? 0),
                fileMtimeMs: row[3].doubleValue ?? 0
            )
        }
    }

    /// 会话的 photo_id → hash_hex（recluster 用的窄投影）。
    public func getHashMap(sessionId: String, profile: String? = nil) throws -> [String: String] {
        let rows: [DBRow]
        if let profile {
            rows = try connection.prepare("""
                SELECT h.photo_id, h.hash_hex
                FROM photos p
                JOIN similarity_hash_artifacts h ON \(Self.currentPhotoMatch)
                WHERE p.session_id = ? AND p.status <> 'missing'
                """).query([.text(profile), .text(sessionId)])
        } else {
            rows = try connection.prepare(
                "SELECT photo_id, hash_hex FROM similarity_hashes WHERE session_id = ?"
            ).query([.text(sessionId)])
        }
        var map: [String: String] = [:]
        map.reserveCapacity(rows.count)
        for row in rows {
            guard let photoId = row[0].textValue, let hash = row[1].textValue else { continue }
            map[photoId] = hash
        }
        return map
    }

    /// Used by queries joining current stored artifacts to photos with these aliases.
    static let currentPhotoMatch = """
        h.photo_id = p.id AND h.profile = ? AND h.asset_file_id IS p.asset_file_id
        AND (p.checksum_file_size = 0 OR (
            h.file_size = p.checksum_file_size AND h.file_mtime_ms = p.checksum_file_mtime_ms
        ))
        """

    /// 批量 UPSERT（调用方事务内；语句只准备一次）。
    /// 冲突目标与唯一索引一致：ON CONFLICT(session_id, photo_id) DO UPDATE。
    public func upsert(_ rows: [SimilarityHashWrite]) throws {
        let legacy = rows.filter { $0.profile == nil }
        let versioned = rows.filter { $0.profile != nil }
        try upsertLegacy(legacy)
        try upsertArtifacts(versioned)
    }

    private func upsertLegacy(_ rows: [SimilarityHashWrite]) throws {
        guard !rows.isEmpty else { return }
        let statement = try connection.prepare("""
            INSERT INTO similarity_hashes
              (session_id, photo_id, hash_hex, file_size, file_mtime_ms)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(session_id, photo_id) DO UPDATE SET
              hash_hex = excluded.hash_hex,
              file_size = excluded.file_size,
              file_mtime_ms = excluded.file_mtime_ms
          """)
        for row in rows {
            _ = try statement.run([
                .text(row.sessionId), .text(row.photoId), .text(row.hashHex),
                .int(Int64(row.fileSize)), .real(row.fileMtimeMs),
            ])
        }
    }

    private func upsertArtifacts(_ rows: [SimilarityHashWrite]) throws {
        guard !rows.isEmpty else { return }
        let statement = try connection.prepare("""
            INSERT INTO similarity_hash_artifacts
              (photo_id, profile, asset_file_id, hash_hex, file_size, file_mtime_ms)
            SELECT p.id, ?, p.asset_file_id, ?, ?, ?
            FROM photos p
            WHERE p.id = ? AND p.session_id = ? AND p.asset_file_id IS ?
              AND (p.checksum_file_size = 0 OR (
                  p.checksum_file_size = ? AND p.checksum_file_mtime_ms = ?
              ))
            ON CONFLICT(photo_id, profile) DO UPDATE SET
              asset_file_id = excluded.asset_file_id,
              hash_hex = excluded.hash_hex,
              file_size = excluded.file_size,
              file_mtime_ms = excluded.file_mtime_ms
            """)
        for row in rows {
            guard let profile = row.profile else { continue }
            let size = DBValue.int(Int64(row.fileSize))
            let mtime = DBValue.real(row.fileMtimeMs)
            _ = try statement.run([
                .text(profile), .text(row.hashHex), size, mtime,
                .text(row.photoId), .text(row.sessionId),
                row.assetFileId.map(DBValue.text) ?? .null, size, mtime,
            ])
        }
    }

    /// 会话内有 asset_file_id 的照片（reuse 的 JOIN 左侧）。
    public func getPhotoAssetFileIds(sessionId: String) throws -> [PhotoAssetFileRef] {
        try connection.prepare(
            "SELECT id, asset_file_id FROM photos WHERE session_id = ? AND asset_file_id IS NOT NULL"
        ).query([.text(sessionId)]).compactMap { row in
            guard let id = row[0].textValue, let assetFileId = row[1].textValue else { return nil }
            return PhotoAssetFileRef(photoId: id, assetFileId: assetFileId)
        }
    }

    /// 按 asset 文件分块批量读 reuse 候选（分块由调用方控制，与旧实现同口径）。
    public func getReuseCandidates(
        assetFileIds: [String], profile: String? = nil
    ) throws -> [SimilarityHashCandidate] {
        guard !assetFileIds.isEmpty else { return [] }
        let placeholders = assetFileIds.map { _ in "?" }.joined(separator: ", ")
        let rows: [DBRow]
        if let profile {
            rows = try connection.prepare("""
                SELECT p.rowid, h.photo_id, h.hash_hex, h.file_size, h.file_mtime_ms, p.asset_file_id
                FROM photos p
                JOIN similarity_hash_artifacts h
                  ON h.photo_id = p.id AND h.profile = ? AND h.asset_file_id IS p.asset_file_id
                WHERE p.asset_file_id IN (\(placeholders))
                """).query([.text(profile)] + assetFileIds.map(DBValue.text))
        } else {
            rows = try connection.prepare("""
                SELECT h.id, h.photo_id, h.hash_hex, h.file_size, h.file_mtime_ms, p.asset_file_id
                FROM similarity_hashes h
                JOIN photos p ON h.photo_id = p.id
                WHERE p.asset_file_id IN (\(placeholders))
                """).query(assetFileIds.map(DBValue.text))
        }
        return rows.compactMap { row in
            guard let assetFileId = row[5].textValue else { return nil }
            return SimilarityHashCandidate(
                id: row[0].intValue ?? 0,
                photoId: row[1].textValue ?? "",
                hashHex: row[2].textValue ?? "",
                fileSize: Int(row[3].intValue ?? 0),
                fileMtimeMs: row[4].doubleValue ?? 0,
                assetFileId: assetFileId
            )
        }
    }

    /// 按 photo_id 批量删除（IndexerService 的内容变更失效；调用方事务内）。
    public func deleteByPhotoIds(_ photoIds: [String]) throws {
        for chunk in photoIds.chunked(by: 400) {
            let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
            let params = chunk.map(DBValue.text)
            _ = try connection.prepare(
                "DELETE FROM similarity_hashes WHERE photo_id IN (\(placeholders))"
            ).run(params)
            _ = try connection.prepare(
                "DELETE FROM similarity_hash_artifacts WHERE photo_id IN (\(placeholders))"
            ).run(params)
        }
    }
}
