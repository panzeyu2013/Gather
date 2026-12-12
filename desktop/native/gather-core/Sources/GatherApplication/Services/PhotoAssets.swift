// desktop/native/gather-core/Sources/GatherApplication/Services/PhotoAssets.swift
// TS 源: desktop/src/main/services/assets/logical-photo-assets.ts（Phase 3.2 移植）
// 逻辑照片资产：分析与浏览操作的是逻辑资产而非每个物理 RAW/JPEG 变体。
// 保持导入顺序，组内优先 RAW 成员。
import Foundation
import GatherPersistence
import GatherProtocol

/// 逻辑资产折叠（TS: collapsePhotoAssets）。
public enum PhotoAssets {
    /// TS: RAW_EXTENSIONS（logical-photo-assets.ts）—— 唯一真相源是
    /// PhotoFileTypes.rawExtensions（Protocol，零 Persistence 依赖）。
    public static let rawExtensions: Set<String> = PhotoFileTypes.rawExtensions

    /// TS: extension(filename) —— 最后一段点号起的子串转小写；无点号返回空串。
    public static func extensionName(of filename: String) -> String {
        guard let index = filename.lastIndex(of: ".") else { return "" }
        return String(filename[index...]).lowercased()
    }

    /// 每组合并：key = asset_id ?? "photo:<id>"，组内优先 RAW 变体，否则首项。
    /// 保留 photos 的导入顺序（各组按首次出现顺序）。
    public static func collapse<T: PhotoAssetCandidate>(_ photos: [T]) -> [T] {
        var positions: [String: Int] = [:]
        var representatives: [T] = []
        for photo in photos {
            let key = photo.assetId ?? "photo:\(photo.id)"
            if let position = positions[key] {
                if rawExtensions.contains(extensionName(of: photo.filename)),
                   !rawExtensions.contains(extensionName(of: representatives[position].filename)) {
                    representatives[position] = photo
                }
            } else {
                positions[key] = representatives.count
                representatives.append(photo)
            }
        }
        return representatives
    }
}

/// TS: PhotoAssetCandidate —— 只需 id/asset_id/filename 的轻投影结构。
public protocol PhotoAssetCandidate {
    var id: String { get }
    var assetId: String? { get }
    var filename: String { get }
}

extension PhotoProjectionRow: PhotoAssetCandidate {}
