// desktop/native/gather-core/Sources/GatherApplication/Services/Semantic/SemanticIndex.swift
// P1 下一波 / §3.11.5：图像语义（Vision 标签 + feature print）的索引与检索。
//
// 能力面（全部本地、零模型资产）：
// - 采集：VNGenerateImageFeaturePrintRequest（维度随系统，~2048）+ VNClassifyImageRequest
//   top-N 标签；ModelReviewService 的 1280 解码上顺手做，边际成本低；
// - 存储：photo_semantics（Float16 压缩 ~4KB/张，默认只在 semantic_index_enabled=1 时建）；
// - 检索：图搜图 = 余弦 top-N；文搜 = **标签文本匹配**（不做 CLIP 文本编码：无模型资产）。
//
// 降级：Vision 不可用 → .unavailable，调用方跳过并记 semantic_unavailable，绝不阻断初审。
import Foundation
import CoreGraphics
import GatherProtocol
import GatherPersistence

#if canImport(Vision)
import Vision
#endif

// MARK: - 标签

/// 一个 Vision 分类标签（英文原串 + 置信度）。UI 自行做本地化映射。
public struct SemanticLabel: Codable, Equatable, Sendable, Comparable {
    public let label: String
    public let confidence: Double

    public init(label: String, confidence: Double) {
        self.label = label
        self.confidence = confidence
    }

    /// 稳定排序：置信度降序、同名升序（同一批标签两次编码结果一致）。
    public static func < (lhs: SemanticLabel, rhs: SemanticLabel) -> Bool {
        if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
        return lhs.label < rhs.label
    }

    /// 归一化标签（小写、下划线换空格）——标签匹配与 Jaccard 都用它。
    public var normalizedKey: String {
        label.lowercased().replacingOccurrences(of: "_", with: " ")
    }
}

/// 一次采集结果（存 photo_semantics 的最小单元）。
public struct SemanticObservation: Equatable, Sendable {
    public let labels: [SemanticLabel]
    public let feature: [Float]

    public init(labels: [SemanticLabel], feature: [Float]) {
        self.labels = labels
        self.feature = feature
    }
}

public enum SemanticFailure: Error, Equatable, CustomStringConvertible, Sendable {
    /// 系统无 Vision（或当前构建禁用）：跳过，不阻断。
    case unsupported
    case requestFailed(String)

    public var description: String {
        switch self {
        case .unsupported: return "semantic_unavailable"
        case .requestFailed(let reason): return "semantic_unavailable: \(reason)"
        }
    }
}

// MARK: - 向量编解码（Float16）

/// feature print 的 Float16 压缩存取。
///
/// 为什么 Float16：~2048 维 × 4B = 8KB/张，20k 张 160MB；Float16 减半（~80MB），
/// 而余弦相似度的判别力几乎不受影响（观测值量级 ±10，Float16 相对误差 ~1e-3）。
public enum SemanticFeatureCodec {
    /// Float32 → IEEE-754 half 位模式（round-to-nearest-even）。
    ///
    /// 为什么手写：x86_64 macOS 没有 `Float16`（`_Float16` 被标为 unavailable），
    /// 但 universal 包的 Intel slice 必须能编译。手写实现与 arm64 原生往返逐位一致
    /// （由 `halfCodecMatchesNative` 在 arm64 上对 65536 个位模式全量校验）。
    static func halfBits(from value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exponent = Int((bits >> 23) & 0xFF)
        let mantissa = bits & 0x007F_FFFF
        if exponent == 0xFF {
            return sign | 0x7C00 | (mantissa == 0 ? 0 : 0x0200)
        }
        let halfExponent = exponent - 127 + 15
        if halfExponent >= 0x1F { return sign | 0x7C00 }
        if halfExponent <= 0 {
            if halfExponent < -10 { return sign }
            let extended = mantissa | 0x0080_0000
            let shift = UInt32(14 - halfExponent)
            var half = UInt16(truncatingIfNeeded: extended >> shift)
            let roundBit = UInt32(1) << (shift - 1)
            if (extended & roundBit) != 0,
               ((extended & (roundBit - 1)) != 0 || (half & 1) == 1) {
                half &+= 1
            }
            return sign | half
        }
        var half = sign | UInt16(halfExponent << 10)
            | UInt16(truncatingIfNeeded: mantissa >> 13)
        let roundBit = UInt32(1) << 12
        if (mantissa & roundBit) != 0,
           ((mantissa & (roundBit - 1)) != 0 || (half & 1) == 1) {
            half &+= 1
        }
        return half
    }

    /// IEEE-754 half 位模式 → Float32（保留符号/指数/尾数；NaN 仍为 NaN）。
    static func float(fromHalf bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exponent = UInt32((bits >> 10) & 0x1F)
        let fraction = UInt32(bits & 0x03FF)
        if exponent == 0 {
            if fraction == 0 { return Float(bitPattern: sign) }
            var unbiased = -14
            var normalized = fraction
            while normalized & 0x0400 == 0 {
                normalized <<= 1
                unbiased -= 1
            }
            normalized &= 0x03FF
            let exponentBits = UInt32(unbiased + 127) << 23
            return Float(bitPattern: sign | exponentBits | (normalized << 13))
        }
        if exponent == 0x1F {
            return Float(bitPattern: sign | 0x7F80_0000 | (fraction << 13))
        }
        // exponent 是 1...30 的 UInt32；减 15 可能下溢，先转 Int 再回 UInt32。
        let exponentBits = UInt32(Int(exponent) - 15 + 127) << 23
        return Float(bitPattern: sign | exponentBits | (fraction << 13))
    }

    /// Float32 向量 → 小端 Float16 BLOB。
    public static func encode(_ values: [Float]) -> Data {
        var data = Data(capacity: values.count * 2)
        for value in values {
            let bits = halfBits(from: value)
            data.append(UInt8(truncatingIfNeeded: bits))
            data.append(UInt8(truncatingIfNeeded: bits >> 8))
        }
        return data
    }

    /// 小端 Float16 BLOB → Float32 向量（长度不符/空数据返回 []）。
    public static func decode(_ data: Data?, dimension: Int) -> [Float] {
        guard let data else { return [] }
        let expected = readableDimension(byteCount: data.count, storedDimension: dimension)
        guard expected > 0 else { return [] }
        var values = [Float]()
        values.reserveCapacity(expected)
        var index = data.startIndex
        while index + 1 < data.endIndex {
            let low = UInt16(data[index])
            let high = UInt16(data[data.index(after: index)])
            let bits = low | (high << 8)
            values.append(float(fromHalf: bits))
            index = data.index(index, offsetBy: 2)
        }
        return values
    }

    /// Count complete elements. Older rows may omit the declared dimension.
    static func readableDimension(byteCount: Int, storedDimension: Int) -> Int {
        let completeElements = byteCount / 2
        if storedDimension > 0, storedDimension != completeElements { return 0 }
        return completeElements
    }
}

// MARK: - 检索结果

public enum SemanticSearchMethod: String, Equatable, Sendable {
    case featurePrint
    case labels
}

public struct SemanticSearchHit: Equatable, Sendable {
    public let photoId: String
    /// 余弦（图搜图）；标签匹配置 nil（不要用 Jaccard 冒充相似度）。
    public let similarity: Double?
    public let labels: [SemanticLabel]
    public let matchedLabels: [String]

    public init(
        photoId: String,
        similarity: Double?,
        labels: [SemanticLabel],
        matchedLabels: [String]
    ) {
        self.photoId = photoId
        self.similarity = similarity
        self.labels = labels
        self.matchedLabels = matchedLabels
    }
}

public struct SemanticSearchOutcome: Equatable, Sendable {
    public let sessionId: String
    public let method: SemanticSearchMethod
    public let hits: [SemanticSearchHit]
    /// 参与比较的行数（诊断/进度用）。
    public let scanned: Int
    /// 维度不符被跳过的行数（模型升级/损坏行；不抛错）。
    public let skipped: Int
    /// 无法检索的原因（"语义索引未建立"等）：hits 为空时给 UI 显示，不抛错。
    public let unavailableReason: String?

    public init(
        sessionId: String,
        method: SemanticSearchMethod,
        hits: [SemanticSearchHit],
        scanned: Int,
        skipped: Int,
        unavailableReason: String? = nil
    ) {
        self.sessionId = sessionId
        self.method = method
        self.hits = hits
        self.scanned = scanned
        self.skipped = skipped
        self.unavailableReason = unavailableReason
    }
}

/// 场景分组结果（NavigationService 的 scene 组扩展；group_type 仍是 'scene'）。
public struct SemanticSceneGroup: Equatable, Sendable {
    public let photoIds: [String]
    /// 组内共享标签（前 3 个，用于 explanation："同场景：婚礼/室内"）。
    public let labels: [String]
    public let basis: Basis

    public enum Basis: String, Equatable, Sendable {
        case labels
        case embedding
    }

    public init(photoIds: [String], labels: [String], basis: Basis) {
        self.photoIds = photoIds
        self.labels = labels
        self.basis = basis
    }
}

/// 解码后的语义行（避免检索时重复解码 BLOB）。
public struct SemanticVector: Equatable, Sendable {
    public let photoId: String
    public let labels: [SemanticLabel]
    public let vector: [Float]
    public let modelVersion: String

    public init(photoId: String, labels: [SemanticLabel], vector: [Float], modelVersion: String) {
        self.photoId = photoId
        self.labels = labels
        self.vector = vector
        self.modelVersion = modelVersion
    }

    public var labelKeys: Set<String> {
        Set(labels.map(\.normalizedKey))
    }
}

// MARK: - 索引

/// 余弦 / 标签匹配的索引与阈值判定。纯计算 + 一次读库，不写任何表。
public final class SemanticIndex {
    /// 场景分组：标签 Jaccard 下限 / embedding 余弦下限（plan §3.11.5）。
    public static let defaultLabelJaccard = 0.5
    public static let defaultCosine = 0.92
    /// 图搜图的默认下限：同图不同尺寸通常 > 0.95，跨图多在 0.6 以下。
    public static let defaultMinSimilarity = 0.92
    /// 场景分组单次参与的最大行数（贪心 O(n²)；20k 全扫会卡主线程）。
    public static let maxClusterRows = 2_000
    /// 单批解码的行数上限（2048 维 × 512 ≈ 4MB 向量 + 2MB BLOB）。
    ///
    /// 检索**没有总行数上限**（P1-5）：旧实现有 `maxScanRows = 20_000`，超过就按
    /// photoId 顺序静默截断比较范围——100k 库返回的是"前 2 万行里最好的"，看起来
    /// 正常但结果错。现在按本常量分块流式比较（内存峰值 = 一批 + top-K），比较范围
    /// 是整个会话；代价是 >20k 的会话每次检索线性变长，用 outcome.scanned 观测。
    public static let scanChunkRows = 512
    /// 会话里的语义行全是旧模型版本时给 UI 的显式原因（不假装"没有相似照片"）。
    static let staleModelVersionReason =
        "semantic_unavailable: 语义索引为旧模型版本（当前 "
            + ImageSemanticsExtractor.modelVersion + "），需重新分析照片以重建"

    private let store: any PhotoSemanticsStore

    public init(store: any PhotoSemanticsStore) {
        self.store = store
    }

    // MARK: 读

    /// 会话内当前模型版本的向量。限量查询优先筛选模型版本，再取前 limit 行。
    /// 不限量时也统计因为版本不匹配而跳过的历史行。
    public func vectors(sessionId: String, limit: Int = 0) throws -> (vectors: [SemanticVector], skipped: Int) {
        try decode(store.loadRows(
            sessionId: sessionId, limit: limit,
            modelVersion: limit > 0 ? ImageSemanticsExtractor.modelVersion : nil
        ))
    }

    /// 指定照片的向量（图搜图的查询侧）。
    ///
    /// **只返回当前模型版本**的向量（第二轮评审 P1）：旧向量与候选集不在同一向量空间，
    /// 拿来算余弦就是跨空间比较。旧版本返回 nil——与「没有向量」共用同一条 unavailable
    /// 语义（不抛错），原因由 `queryVector(photoId:)` 区分。
    public func vector(photoId: String) throws -> SemanticVector? {
        try Self.queryVector(photoId: photoId, store: store).vector
    }

    /// `vector(photoId:)` 的带原因版本：额外说明 nil 是否因为**模型版本过期**。
    ///
    /// - Returns: `vector` = 当前版本的可解码向量；`staleVersion` = 行存在但 `model_version` 不符。
    private static func queryVector(
        photoId: String, store: any PhotoSemanticsStore
    ) throws -> (vector: SemanticVector?, staleVersion: Bool) {
        guard let row = try store.load(photoId: photoId) else { return (nil, false) }
        // 为什么返回 nil 而不是抛错：保持现有 unavailable 语义——检索是「能算就算、
        // 不能算给原因」的可选能力，调用方不该为一张旧照片中断搜索/回填流程。
        guard row.modelVersion == ImageSemanticsExtractor.modelVersion else {
            return (nil, true)
        }
        let labels = Self.decodeLabels(row.labelsJson)
        let vector = SemanticFeatureCodec.decode(row.feature, dimension: row.featureDim)
        guard !vector.isEmpty else { return (nil, false) }
        return (
            SemanticVector(
                photoId: row.photoId, labels: labels, vector: vector,
                modelVersion: row.modelVersion),
            false)
    }

    // MARK: 图搜图

    /// 与给定照片相似的照片（余弦降序）。查询照片自身不进入结果。
    public func similar(
        to photoId: String,
        sessionId: String,
        limit: Int = 50,
        minSimilarity: Double = SemanticIndex.defaultMinSimilarity
    ) throws -> SemanticSearchOutcome {
        guard limit > 0 else {
            return SemanticSearchOutcome(
                sessionId: sessionId, method: .featurePrint, hits: [], scanned: 0, skipped: 0,
                unavailableReason: "limit must be positive")
        }
        return try store.withReadSnapshot { store in
            let loaded = try Self.queryVector(photoId: photoId, store: store)
            guard let query = loaded.vector else {
                return SemanticSearchOutcome(
                    sessionId: sessionId, method: .featurePrint, hits: [], scanned: 0, skipped: 0,
                    unavailableReason: loaded.staleVersion
                        ? Self.staleModelVersionReason
                        : "semantic_unavailable: 当前照片没有语义向量")
            }
            return try Self.rankedSimilar(
                to: query.vector, excluding: [photoId], sessionId: sessionId,
                limit: limit, minSimilarity: minSimilarity, store: store)
        }
    }

    // MARK: 多选种子（图搜图·集合版）

    /// 以**多张选中照片的平均向量**做相似检索（Wave2 / task-14）。
    ///
    /// 为什么平均而不是逐张并集：单张构图抖动会把"同一场景但换了机位"的照片排除，
    /// 平均向量把这几张的共同内容拉到中心，语义更接近"找这类照片"。
    /// 与单张版共用同一套分块扫描/有界 top-K，只是查询向量不同。
    public func similar(
        to photoIds: [String],
        sessionId: String,
        limit: Int = 50,
        minSimilarity: Double = SemanticIndex.defaultMinSimilarity
    ) throws -> SemanticSearchOutcome {
        guard limit > 0 else {
            return SemanticSearchOutcome(
                sessionId: sessionId, method: .featurePrint, hits: [], scanned: 0, skipped: 0,
                unavailableReason: "limit must be positive")
        }
        let seeds = Array(Set(photoIds.filter { !$0.isEmpty })).sorted()
        guard !seeds.isEmpty else {
            return SemanticSearchOutcome(
                sessionId: sessionId, method: .featurePrint, hits: [], scanned: 0, skipped: 0,
                unavailableReason: "semantic_unavailable: 没有可用的种子照片")
        }
        return try store.withReadSnapshot { store in
            var vectors: [[Float]] = []
            var seedSkipped = 0
            var staleSeeds = 0
            for photoId in seeds {
                let loaded = try Self.queryVector(photoId: photoId, store: store)
                guard let vector = loaded.vector?.vector, !vector.isEmpty else {
                    seedSkipped += 1
                    if loaded.staleVersion { staleSeeds += 1 }
                    continue
                }
                // 只平均同维向量，保留首个可读种子的维度。
                if let first = vectors.first, first.count != vector.count {
                    seedSkipped += 1
                    continue
                }
                vectors.append(vector)
            }
            guard let query = Self.averageVector(vectors) else {
                let reason = staleSeeds == seeds.count
                    ? Self.staleModelVersionReason
                    : "semantic_unavailable: 选中照片没有语义向量"
                return SemanticSearchOutcome(
                    sessionId: sessionId, method: .featurePrint, hits: [], scanned: 0,
                    skipped: seedSkipped, unavailableReason: reason)
            }
            return try Self.rankedSimilar(
                to: query, excluding: Set(seeds), sessionId: sessionId, limit: limit,
                minSimilarity: minSimilarity, store: store, skippedSeeds: seedSkipped)
        }
    }

    private struct RankedFeature {
        let photoId: String
        let similarity: Double
        let labelsJson: String
    }

    private static func rankedSimilar(
        to query: [Float], excluding seeds: Set<String>, sessionId: String,
        limit: Int, minSimilarity: Double, store: any PhotoSemanticsStore, skippedSeeds: Int = 0
    ) throws -> SemanticSearchOutcome {
        let queryNorm = Self.l2Norm(query)
        var candidates: [RankedFeature] = []
        let scan = try scanCandidates(
            sessionId: sessionId, preferredDimension: query.count, store: store,
            load: { try store.loadRows(sessionId: sessionId, photoIds: $0) },
            decode: { row -> (dimension: Int, payload: Data)? in
                guard row.modelVersion == ImageSemanticsExtractor.modelVersion,
                      let feature = row.feature else { return nil }
                let dimension = SemanticFeatureCodec.readableDimension(
                    byteCount: feature.count, storedDimension: row.featureDim)
                return (dimension, feature)
            }
        ) { row, feature in
            guard !seeds.contains(row.photoId) else { return }
            let similarity = Self.compressedCosine(query, norm: queryNorm, feature: feature)
            guard similarity >= minSimilarity else { return }
            Self.insertBounded(
                RankedFeature(photoId: row.photoId, similarity: similarity, labelsJson: row.labelsJson),
                into: &candidates, capacity: limit
            ) { lhs, rhs in
                lhs.similarity != rhs.similarity ? lhs.similarity > rhs.similarity : lhs.photoId < rhs.photoId
            }
        }
        let hits = candidates.map { candidate in
            SemanticSearchHit(photoId: candidate.photoId, similarity: candidate.similarity,
                              labels: Self.decodeLabels(candidate.labelsJson), matchedLabels: [])
        }
        return SemanticSearchOutcome(
            sessionId: sessionId, method: .featurePrint, hits: hits,
            scanned: scan.scanned, skipped: scan.skipped + skippedSeeds,
            unavailableReason: scan.staleOnly ? Self.staleModelVersionReason : nil)
    }

    /// 等权平均向量：**先 L2 归一化再平均**（cosine 的尺度不变性只保证尺度不变，
    /// 不保证等权——直接平均会让范数大的种子主导方向）。
    ///
    /// - 空输入 / 全部零向量 → nil；
    /// - 维度不一致：只取第一个有效向量的维度那一批（其余跳过，与旧行为一致）；
    /// - 返回值为"单位向量的均值"（未再做一次归一化：调用方只用它算 cosine，
    ///   幅度不影响结果，但保留幅度便于未来做距离型指标）。
    public static func averageVector(_ vectors: [[Float]]) -> [Float]? {
        var sum: [Float]?
        var used = 0
        for vector in vectors {
            guard !vector.isEmpty else { continue }
            if let existing = sum, existing.count != vector.count { continue }
            let norm = Self.l2Norm(vector)
            guard norm > 0 else { continue }
            if sum == nil { sum = [Float](repeating: 0, count: vector.count) }
            guard var total = sum, total.count == vector.count else { continue }
            for index in vector.indices { total[index] += vector[index] / norm }
            sum = total
            used += 1
        }
        guard let total = sum, used > 0 else { return nil }
        let divisor = Float(used)
        return total.map { $0 / divisor }
    }

    /// L2 范数（cosine 归一化用）。
    static func l2Norm(_ vector: [Float]) -> Float {
        var squares: Float = 0
        for value in vector { squares += value * value }
        return squares.squareRoot()
    }

    // MARK: 标签匹配（文搜）

    /// 标签文本匹配：按命中标签数排序。Jaccard 作为可选下限。
    /// 不做 CLIP 文本编码（无模型资产）：标签与查询参数都是英文原串。
    /// 中文显示/中文输入→英文映射在 UI（GatherUI/SemanticSearch/SemanticLabelCatalog），
    /// 不进入本层、不写盘（关键词路径仍是 AI|场景|<英文>，可逆）。
    public func search(
        sessionId: String,
        labels query: [String],
        limit: Int = 100,
        minJaccard: Double = 0
    ) throws -> SemanticSearchOutcome {
        let keys = Set(query.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty })
        guard !keys.isEmpty else {
            return SemanticSearchOutcome(
                sessionId: sessionId, method: .labels, hits: [], scanned: 0, skipped: 0,
                unavailableReason: "INVALID_PARAM: labels must not be empty")
        }
        return try store.withReadSnapshot { store in
            try Self.rankedLabels(keys, sessionId: sessionId, limit: limit, minJaccard: minJaccard, store: store)
        }
    }

    private struct RankedLabels {
        let photoId: String
        let labels: [SemanticLabel]
        let score: Int
    }

    /// Vision repeats vocabulary across photos even when every confidence changes.
    /// Cache ASCII spellings only. Other spellings retain Foundation's Unicode handling.
    private struct LabelMatches {
        let queries: Set<String>
        private var ascii: [String: (key: String, matched: Bool)] = [:]

        init(queries: Set<String>) {
            self.queries = queries
        }

        mutating func evaluate(_ label: SemanticLabel) -> (key: String, matched: Bool) {
            let cacheable = label.label.utf8.allSatisfy { $0 < 128 }
            if cacheable, let stored = ascii[label.label] { return stored }
            let key = label.normalizedKey
            let result = (key, queries.contains { key.contains($0) })
            if cacheable, ascii.count < 4_096 { ascii[label.label] = result }
            return result
        }
    }

    private static func rankedLabels(
        _ keys: Set<String>, sessionId: String, limit: Int, minJaccard: Double,
        store: any PhotoSemanticsStore
    ) throws -> SemanticSearchOutcome {
        let capacity = max(0, limit)
        let canMatch = capacity > 0 && minJaccard <= 1
        let checkJaccard = minJaccard > 0
        var matches = LabelMatches(queries: keys)
        var candidates: [RankedLabels] = []
        let scan = try scanCandidates(
            sessionId: sessionId, preferredDimension: 0, store: store,
            load: { try store.loadLabelRows(sessionId: sessionId, photoIds: $0) },
            decode: { row -> (dimension: Int, payload: Void)? in
                guard row.modelVersion == ImageSemanticsExtractor.modelVersion else { return nil }
                // The label matcher only needs the same dimension check as the vector decoder.
                let dimension = SemanticFeatureCodec.readableDimension(
                    byteCount: row.featureByteCount, storedDimension: row.featureDim)
                return (dimension, ())
            }
        ) { row, _ in
            guard canMatch else { return }
            let labels = decodeLabelPayload(row.labelsJson)
            var score = 0
            var rowKeys: Set<String> = []
            for label in labels {
                let result = matches.evaluate(label)
                score += result.matched ? 1 : 0
                if checkJaccard { rowKeys.insert(result.key) }
            }
            guard score > 0 else { return }
            guard !checkJaccard || jaccard(keys, rowKeys) >= minJaccard else { return }
            insertBounded(
                RankedLabels(photoId: row.photoId, labels: labels, score: score),
                into: &candidates, capacity: capacity
            ) { lhs, rhs in
                lhs.score != rhs.score ? lhs.score > rhs.score : lhs.photoId < rhs.photoId
            }
        }
        let hits = candidates.map { candidate in
            let labels = candidate.labels.sorted()
            let matched = labels.compactMap { matches.evaluate($0).matched ? $0.label : nil }
            return SemanticSearchHit(
                photoId: candidate.photoId, similarity: nil, labels: labels, matchedLabels: matched)
        }
        return SemanticSearchOutcome(
            sessionId: sessionId, method: .labels, hits: hits,
            scanned: scan.scanned, skipped: scan.skipped,
            unavailableReason: scan.staleOnly ? Self.staleModelVersionReason : nil)
    }

    // MARK: 场景分组

    /// 会话内场景分组（标签 Jaccard ≥ threshold 或余弦 ≥ cosine）。
    /// 只返回 ≥ 2 张的组；组内按相似度并入 leader，最多 maxClusterRows 行参与。
    public func sceneGroups(
        sessionId: String,
        labelJaccard: Double = SemanticIndex.defaultLabelJaccard,
        cosine: Double = SemanticIndex.defaultCosine,
        maxRows: Int = SemanticIndex.maxClusterRows
    ) throws -> [SemanticSceneGroup] {
        let limit = maxRows > 0 ? maxRows : Self.maxClusterRows
        let decoded = try vectors(sessionId: sessionId, limit: limit)
        return Self.cluster(
            decoded.vectors, labelJaccard: labelJaccard, cosineThreshold: cosine)
    }

    /// 纯函数：贪心分组（便于测试，无 I/O）。
    public static func cluster(
        _ rows: [SemanticVector],
        labelJaccard: Double = SemanticIndex.defaultLabelJaccard,
        cosineThreshold: Double = SemanticIndex.defaultCosine
    ) -> [SemanticSceneGroup] {
        var groups: [(keys: Set<String>, norm: Float, members: [SemanticVector], basis: SemanticSceneGroup.Basis)] = []
        for row in rows {
            let keys = row.labelKeys
            let norm = l2Norm(row.vector)
            var placed = false
            for index in groups.indices {
                if jaccard(groups[index].keys, keys) >= labelJaccard {
                    groups[index].members.append(row)
                    placed = true
                    break
                }
                if cosine(groups[index].members[0].vector, row.vector,
                          leftNorm: groups[index].norm, rightNorm: norm) >= cosineThreshold {
                    groups[index].members.append(row)
                    groups[index].basis = .embedding
                    placed = true
                    break
                }
            }
            if !placed {
                groups.append((keys: keys, norm: norm, members: [row], basis: .labels))
            }
        }
        return groups
            .filter { $0.members.count >= 2 }
            .map { group in
                SemanticSceneGroup(
                    photoIds: group.members.map(\.photoId).sorted(),
                    labels: sharedLabels(of: group.members),
                    basis: group.basis)
            }
            .sorted { lhs, rhs in
                if lhs.photoIds.count != rhs.photoIds.count {
                    return lhs.photoIds.count > rhs.photoIds.count
                }
                return (lhs.photoIds.first ?? "") < (rhs.photoIds.first ?? "")
            }
    }

    /// 组内出现次数最多的前 3 个标签（explanation 用）。
    static func sharedLabels(of members: [SemanticVector]) -> [String] {
        var counts: [String: Int] = [:]
        for member in members {
            for key in member.labelKeys { counts[key, default: 0] += 1 }
        }
        return counts
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(3)
            .map(\.key)
    }

    // MARK: 数学

    /// 余弦相似度：长度不一致/零向量返回 -1（调用方按"不可比"处理，不当作 0）。
    public static func cosine(_ lhs: [Float], _ rhs: [Float]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return -1 }
        return cosine(lhs, rhs, leftNorm: l2Norm(lhs), rightNorm: l2Norm(rhs))
    }

    private static func cosine(_ lhs: [Float], _ rhs: [Float], leftNorm: Float, rightNorm: Float) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return -1 }
        guard leftNorm > 0, rightNorm > 0 else { return -1 }
        var dot: Float = 0
        for index in lhs.indices {
            dot += lhs[index] * rhs[index]
        }
        return Double(dot / (leftNorm * rightNorm))
    }

    /// Scan a dimension-checked little-endian BLOB directly. Accumulation uses
    /// the same Float order as the expanded-vector cosine.
    private static func compressedCosine(_ query: [Float], norm: Float, feature: Data) -> Double {
        guard norm > 0 else { return -1 }
        return feature.withUnsafeBytes { bytes in
            var dot: Float = 0
            var squareNorm: Float = 0
            for (index, input) in query.enumerated() {
                let bits = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: UInt16.self))
                #if arch(arm64)
                let value = Float(Float16(bitPattern: bits))
                #else
                let value = SemanticFeatureCodec.float(fromHalf: bits)
                #endif
                dot += input * value
                squareNorm += value * value
            }
            guard squareNorm > 0 else { return -1 }
            return Double(dot / (norm * squareNorm.squareRoot()))
        }
    }

    /// Jaccard 相似度（空集 = 0，不是 1：两张都没有标签不该算"完全同场景"）。
    public static func jaccard(_ lhs: Set<String>, _ rhs: Set<String>) -> Double {
        guard !lhs.isEmpty || !rhs.isEmpty else { return 0 }
        let (small, large) = lhs.count <= rhs.count ? (lhs, rhs) : (rhs, lhs)
        let common = small.reduce(into: 0) { $0 += large.contains($1) ? 1 : 0 }
        return Double(common) / Double(lhs.count + rhs.count - common)
    }

    // MARK: 标签 JSON

    public static func encodeLabels(_ labels: [SemanticLabel]) -> String {
        let sorted = labels.sorted()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(sorted)
            return String(data: data, encoding: .utf8) ?? "[]"
        } catch {
            return "[]"
        }
    }

    public static func decodeLabels(_ json: String) -> [SemanticLabel] {
        decodeLabelPayload(json).sorted()
    }

    private static func decodeLabelPayload(_ json: String) -> [SemanticLabel] {
        guard !json.isEmpty else { return [] }
        do {
            return try JSONValueCoding.decoder.decode([SemanticLabel].self, from: Data(json.utf8))
        } catch {
            return []
        }
    }

    // MARK: 内部

    private static func scanCandidates<Row, Payload>(
        sessionId: String,
        preferredDimension: Int,
        store: any PhotoSemanticsStore,
        load: ([String]) throws -> [Row],
        decode: (Row) -> (dimension: Int, payload: Payload)?,
        body: (Row, Payload) -> Void
    ) throws -> (scanned: Int, skipped: Int, staleOnly: Bool) {
        // 先只取 id，再按块读取所需字段：峰值内存 = id 集合 + 一个块。
        // P0-3：只比较**当前模型版本**的向量——同维不同模型（2048 维的两次升级）
        // 混算出来的余弦没有意义，而 dimension 判断抓不到这种情况。
        let ids = try store.indexedPhotoIds(
            sessionId: sessionId, modelVersion: ImageSemanticsExtractor.modelVersion).sorted()
        // P1-5：不再按行数截断——有界的是"每批内存"，不是"比较范围"。
        // 全是旧版本行时给调用方一个显式原因，别让它变成"没有相似照片"。
        // 第二轮 P2：只有当前版本集合为空时才做存在性判断，用 count（O(1) 行返回）
        // 取代第二次 indexedPhotoIds——同一个会话不再连取两遍 id 集合。合并成一条 SQL
        // 需要协议新增 (photo_id, model_version) 投影，属后续项。
        var staleOnly = false
        if ids.isEmpty {
            staleOnly = try store.count(sessionId: sessionId) > 0
        }
        let chunkSize = max(1, Self.scanChunkRows)
        var expectedDim = max(0, preferredDimension)
        var scanned = 0
        var skipped = 0
        var offset = 0
        while offset < ids.count {
            let end = min(offset + chunkSize, ids.count)
            let chunk = Array(ids[offset..<end])
            offset = end
            for row in try load(chunk) {
                guard let decoded = decode(row), decoded.dimension > 0 else {
                    skipped += 1
                    continue
                }
                // 同一会话内只比较同维向量：系统升级后 2048 vs 1024 混排会让余弦恒 -1。
                if expectedDim == 0 { expectedDim = decoded.dimension }
                guard decoded.dimension == expectedDim else { skipped += 1; continue }
                scanned += 1
                body(row, decoded.payload)
            }
        }
        return (scanned, skipped, staleOnly)
    }

    /// 有界 top-K：内存里只保留 capacity 条。
    ///
    /// 与"全量收集 → 排序 → prefix(capacity)"等价：比较器是全序（同分由 photoId
    /// 决定），扫描顺序不影响谁能进前 K。
    private static func insertBounded<Hit>(
        _ hit: Hit,
        into hits: inout [Hit],
        capacity: Int,
        rankedBefore: (Hit, Hit) -> Bool
    ) {
        guard capacity > 0 else { return }
        if hits.count == capacity {
            guard let last = hits.last, rankedBefore(hit, last) else { return }
            hits.removeLast()
        }
        var start = 0
        var end = hits.count
        while start < end {
            let index = start + (end - start) / 2
            if rankedBefore(hit, hits[index]) { end = index }
            else { start = index + 1 }
        }
        hits.insert(hit, at: start)
    }

    private func decode(_ rows: [PhotoSemanticsRow]) throws -> (vectors: [SemanticVector], skipped: Int) {
        var vectors: [SemanticVector] = []
        vectors.reserveCapacity(rows.count)
        var skipped = 0
        var expectedDim = 0
        for row in rows {
            // P1：只解码当前模型版本——两种向量空间（同维不同模型）混算余弦没有意义。
            guard row.modelVersion == ImageSemanticsExtractor.modelVersion else { skipped += 1; continue }
            let vector = SemanticFeatureCodec.decode(row.feature, dimension: row.featureDim)
            guard !vector.isEmpty else { skipped += 1; continue }
            // 同一会话内只比较同维向量：系统升级后 2048 vs 1024 混排会让余弦恒 -1。
            if expectedDim == 0 { expectedDim = vector.count }
            guard vector.count == expectedDim else { skipped += 1; continue }
            vectors.append(SemanticVector(
                photoId: row.photoId,
                labels: Self.decodeLabels(row.labelsJson),
                vector: vector,
                modelVersion: row.modelVersion))
        }
        return (vectors, skipped)
    }
}

// MARK: - 采集（Vision）

/// feature print + 分类标签的采集器。失败一律 .failure(.unsupported/.requestFailed)，
/// 调用方跳过并记 semantic_unavailable，绝不阻断 model.review。
public enum ImageSemanticsExtractor {
    /// 包含采集图像、Vision 请求和向量存储格式的版本。旧行无法确认这些参数，需重新生成。
    public static let modelVersion = "vision.fp2-classify2.cg1280.f16-v1"
    /// 标签上限（plan §3.11.5 top-8）。
    public static let maxLabels = 8
    /// 低于该置信度的标签丢弃（Vision 会给一长串 ~0.01 的噪声标签）。
    public static let minLabelConfidence = 0.05

    public static var isSupported: Bool {
        #if canImport(Vision)
        return true
        #else
        return false
        #endif
    }

    public static func observe(
        _ image: CGImage,
        maxLabels: Int = ImageSemanticsExtractor.maxLabels
    ) -> Result<SemanticObservation, SemanticFailure> {
        #if canImport(Vision)
        let handler = VNImageRequestHandler(cgImage: image)
        let featureRequest = VNGenerateImageFeaturePrintRequest()
        let classifyRequest = VNClassifyImageRequest()
        featureRequest.revision = VNGenerateImageFeaturePrintRequestRevision2
        classifyRequest.revision = VNClassifyImageRequestRevision2
        do {
            try handler.perform([featureRequest, classifyRequest])
        } catch {
            return .failure(.requestFailed(String(describing: error)))
        }
        var feature: [Float] = []
        if let observation = featureRequest.results?.first {
            feature = decodeFeaturePrint(observation)
        }
        var labels: [SemanticLabel] = []
        if let classifications = classifyRequest.results {
            labels = classifications
                .filter { $0.confidence >= Float(minLabelConfidence) }
                .sorted { $0.confidence > $1.confidence }
                .prefix(max(0, maxLabels))
                .map { SemanticLabel(label: $0.identifier, confidence: Double($0.confidence)) }
        }
        // 两条请求都空 = 这个系统没有任何语义能力：按不可用上报，避免写空行。
        guard !feature.isEmpty || !labels.isEmpty else {
            return .failure(.unsupported)
        }
        return .success(SemanticObservation(labels: labels, feature: feature))
        #else
        _ = image
        _ = maxLabels
        return .failure(.unsupported)
        #endif
    }

    #if canImport(Vision)
    /// VNFeaturePrintObservation.data → [Float]（按 elementType 解 4/8 字节元素）。
    static func decodeFeaturePrint(_ observation: VNFeaturePrintObservation) -> [Float] {
        let data = observation.data
        let count = observation.elementCount
        guard count > 0, !data.isEmpty else { return [] }
        switch observation.elementType {
        case .float:
            guard data.count == count * MemoryLayout<Float>.size else { return [] }
            var values = [Float]()
            values.reserveCapacity(count)
            data.withUnsafeBytes { raw in
                for index in 0..<count {
                    values.append(raw.loadUnaligned(
                        fromByteOffset: index * MemoryLayout<Float>.size, as: Float.self))
                }
            }
            return values
        case .double:
            guard data.count == count * MemoryLayout<Double>.size else { return [] }
            var values = [Float]()
            values.reserveCapacity(count)
            data.withUnsafeBytes { raw in
                for index in 0..<count {
                    let value = raw.loadUnaligned(
                        fromByteOffset: index * MemoryLayout<Double>.size, as: Double.self)
                    values.append(Float(value))
                }
            }
            return values
        default:
            return []
        }
    }
    #endif
}
