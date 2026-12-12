// desktop/native/gather-core/Sources/GatherPersistence/Database/Repositories/ModelReviewRepo.swift
// model_review 结果的读写（asset_analysis，analysis_type = 'model_review'）。
//
// 与 QualityRepo 同一张表、同一套 UNIQUE 约束：换模型/换指纹自然并存，取最新一条。
import Foundation
import GatherProtocol

public struct ModelReviewInsert: Equatable, Sendable {
    public let photoId: String
    public let assetFileId: String
    public let resultJson: String
    public let warningsJson: String
    public let fingerprint: String
    public let updatedAt: String
    public let source: PhotoAnalysisSource?

    public init(
        photoId: String,
        assetFileId: String,
        resultJson: String,
        warningsJson: String,
        fingerprint: String,
        updatedAt: String,
        source: PhotoAnalysisSource? = nil
    ) {
        self.photoId = photoId
        self.assetFileId = assetFileId
        self.resultJson = resultJson
        self.warningsJson = warningsJson
        self.fingerprint = fingerprint
        self.updatedAt = updatedAt
        self.source = source
    }
}

public final class ModelReviewRepo {
    public static let analysisType = "model_review"
    private let connection: DBConnection

    public init(connection: DBConnection) {
        self.connection = connection
    }

    /// Publish current inputs together. Return false if the catalog superseded any input.
    @discardableResult
    public func insertResults(
        _ inserts: [ModelReviewInsert],
        modelId: String,
        modelVersion: String
    ) throws -> Bool {
        guard !inserts.isEmpty else { return true }
        return try connection.transaction {
            let statement = try connection.prepare("""
                INSERT OR REPLACE INTO asset_analysis (
                  photo_id, asset_file_id, analysis_type, result_json, warnings_json,
                  model_id, model_version, input_fingerprint, created_at, updated_at
                )
                SELECT p.id, p.asset_file_id, ?, ?, ?, ?, ?, ?, ?, ?
                FROM photos p WHERE p.id = ? AND p.asset_file_id = ?
                  AND \(PhotoAnalysisSource.currentPredicate)
                """)
            let now = nowISOString()
            var accepted = 0
            for insert in inserts {
                accepted += try statement.run([
                    .text(Self.analysisType),
                    .text(insert.resultJson), .text(insert.warningsJson),
                    .text(modelId), .text(modelVersion), .text(insert.fingerprint),
                    .text(now), .text(insert.updatedAt),
                    .text(insert.photoId), .text(insert.assetFileId),
                ] + PhotoAnalysisSource.bindings(insert.source))
            }
            return accepted == inserts.count
        }
    }

    /// 每照片最新一条（updated_at DESC 首行），用于增量判断与页面富化。
    public func latest(photoIds: [String]) throws -> [String: (json: String, fingerprint: String)] {
        guard !photoIds.isEmpty else { return [:] }
        var result: [String: (json: String, fingerprint: String)] = [:]
        for chunk in chunks(photoIds, size: 400) {
            let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
            let rows = try connection.prepare("""
                SELECT p.id AS photo_id, aa.result_json, aa.input_fingerprint
                FROM photos p
                JOIN asset_analysis aa ON aa.asset_file_id = p.asset_file_id
                WHERE aa.analysis_type = 'model_review' AND p.id IN (\(placeholders))
                  AND (aa.photo_id = p.id OR aa.photo_id IS NULL)
                ORDER BY aa.updated_at DESC, aa.id DESC
                """).query(chunk.map { .text($0) })
            for row in rows {
                let photoId = row[0].textValue ?? ""
                if result[photoId] != nil { continue }
                result[photoId] = (row[1].textValue ?? "", row[2].textValue ?? "")
            }
        }
        return result
    }

    private func chunks(_ ids: [String], size: Int) -> [[String]] {
        guard ids.count > size else { return [ids] }
        return stride(from: 0, to: ids.count, by: size).map {
            Array(ids[$0..<min($0 + size, ids.count)])
        }
    }
}
