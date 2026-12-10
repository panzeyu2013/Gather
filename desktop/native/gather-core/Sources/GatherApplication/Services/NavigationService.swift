// desktop/native/gather-core/Sources/GatherApplication/Services/NavigationService.swift
// TS 源: desktop/src/main/services/navigation/navigation.service.ts（Phase 3.6 移植）
//
// 行为契约（与 TS 逐条对应，红线见 NATIVE-DEVELOPMENT-ANALYSIS.md §3.6）：
//   - analyze：校验参数（NAV_BURST_GAP_INVALID/NAV_SCENE_GAP_INVALID）→
//     captureRows（重查询一次，复用）→ 指纹缓存（非 dryRun 且指纹相同直接
//     返回缓存组）→ burst/scene 两组 → withLead → persistAutomatic → list
//   - 分组边界：gap 无效/超阈值、相机不同（空值视为同机）、burst 需文件名
//     序号连续（差 1..3，无数字视为连续）+ 汉明距离 ≤14；scene 需同目录 +
//     汉明距离 ≤24；组 ≥2 张才生成
//   - 指纹 = sha256([burst, scene, rows 六元组(含 sorted warnings)])，任何
//     lead 要素变化都会使缓存失效
//   - list：组 <2 张 flatMap 过滤；按 group_type, created_at, id 排序
//   - split：splitIndex 越界抛 NAV_SPLIT_OUT_OF_GROUP；两个新 manual 组
//   - merge：≥2 组（NAV_MERGE_MIN_TWO）、全部存在（NAV_GROUP_NOT_FOUND）、
//     同类型（NAV_MERGE_TYPE_MISMATCH）；按 captureRows 顺序排序合并且重算 lead
//   - withLead：hasQuality 时 qualityScore + rating*0.08 - 闭眼惩罚(0.25) 降序；
//     否则 rating 降序；explanation 三态
//   - persistAutomatic：manual 成员从自动组剔除（per type）
// 与 TS 的差异：
//   - crypto.createHash('sha256') → GatherPersistence SHA256（SHA256.swift 纯
//     Swift 实现，FIPS 180-4，Linux 兼容）
//   - path.basename/dirname → URL 处理；Date.parse → ISO8601DateFormatter
//   - 无 worker：captureRows 单次查询 + IN chunk 800 一致
import Foundation
import Synchronization
import GatherPersistence
import GatherProtocol

// MARK: - 参数校验

/// TS: validateNavigationParameters —— 参数非法抛错。
public func validateNavigationParameters(burstGapSeconds: Double, sceneGapSeconds: Double) throws {
    if !burstGapSeconds.isFinite || burstGapSeconds < 0.1 || burstGapSeconds > 300 {
        throw NavigationError.burstGapInvalid
    }
    if !sceneGapSeconds.isFinite || sceneGapSeconds < burstGapSeconds || sceneGapSeconds > 86_400 {
        throw NavigationError.sceneGapInvalid
    }
}

/// 导航错误：code 是唯一真相源；description 与 TS 错误消息字符串逐字一致（日志/桥接用）。
public enum NavigationError: Error, CustomStringConvertible, CodedError {
    case burstGapInvalid
    case sceneGapInvalid
    case groupNotFound
    case splitOutOfGroup
    case mergeMinTwo
    case mergeTypeMismatch

    public var code: GatherErrorCode {
        switch self {
        case .burstGapInvalid: return .NAV_BURST_GAP_INVALID
        case .sceneGapInvalid: return .NAV_SCENE_GAP_INVALID
        case .groupNotFound: return .NAV_GROUP_NOT_FOUND
        case .splitOutOfGroup: return .NAV_SPLIT_OUT_OF_GROUP
        case .mergeMinTwo: return .NAV_MERGE_MIN_TWO
        case .mergeTypeMismatch: return .NAV_MERGE_TYPE_MISMATCH
        }
    }

    public var description: String { code.rawValue }
}

// MARK: - 内部行类型

/// TS: CaptureRow。
private struct CaptureRow {
    let id: String
    let filepath: String
    let filename: String
    let capturedAt: String
    let cameraModel: String
    let hashHex: String
    let rating: Double
    let qualityScore: Double
    let qualityWarnings: [String]
    let hasQuality: Bool
}

// MARK: - 服务

public final class NavigationService {
    private let navigationRepo: any NavigationRepository

    public init(navigationRepo: any NavigationRepository) {
        self.navigationRepo = navigationRepo
    }

    // MARK: API

    /// TS: analyze(sessionId, burstGapSeconds=2, sceneGapSeconds=1800, dryRun=false)。
    public func analyze(
        sessionId: String,
        burstGapSeconds: Double = 2,
        sceneGapSeconds: Double = 1_800,
        dryRun: Bool = false
    ) throws -> [NavigationGroup] {
        try validateNavigationParameters(burstGapSeconds: burstGapSeconds, sceneGapSeconds: sceneGapSeconds)
        let indexSeq = dryRun ? nil : try navigationRepo.catalogIndexSeq(sessionId: sessionId)
        let rows = try captureRows(sessionId: sessionId)
        let capturedAt = Dictionary(rows.map { ($0.id, $0.capturedAt) }, uniquingKeysWith: { first, _ in first })
        let fingerprint = try fingerprintHash(
            burst: burstGapSeconds, scene: sceneGapSeconds, rows: rows)

        if !dryRun, try navigationRepo.cachedFingerprint(sessionId: sessionId) == fingerprint {
            return try list(sessionId: sessionId, capturedAt: capturedAt)
        }

        let byId = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // 逐行预计算一次（性能审计 R2）：时间戳/文件名序号在 burst 与 scene 两个
        // 分组 pass 里共用；旧实现每个 pass 各算一遍（1 万行 ≈ 2 万次日期解析 +
        // 2 万次正则匹配）。预计算不改变取值/比较顺序/NaN 语义。
        let timestamps = rows.map { parseISODate($0.capturedAt) }
        let sequences = rows.map { filenameSequence($0.filename) }
        let groups = (
            group(rows: rows, type: .burst, gapSeconds: burstGapSeconds,
                  timestamps: timestamps, sequences: sequences)
                + group(rows: rows, type: .scene, gapSeconds: sceneGapSeconds,
                        timestamps: timestamps, sequences: sequences)
        ).map { withLead(group: $0, byId: byId) }

        if !dryRun {
            try navigationRepo.replaceAutomaticGroups(
                sessionId: sessionId, indexSeq: indexSeq, fingerprint: fingerprint
            ) { latestCaptures, manualRows in
                let latest = try fingerprintHash(
                    burst: burstGapSeconds, scene: sceneGapSeconds, rows: captures(latestCaptures))
                guard latest == fingerprint else { throw GroupAnalysisInputsChanged() }
                return automaticGroups(groups, excluding: manualRows, byId: byId, fingerprint: fingerprint)
            }
            return try list(sessionId: sessionId, capturedAt: capturedAt)
        }
        return groups
    }

    /// TS: list(sessionId, capturedAt?) —— 组 <2 张被过滤。
    public func list(sessionId: String, capturedAt: [String: String]? = nil) throws -> [NavigationGroup] {
        let rows = try navigationRepo.listGroups(sessionId: sessionId)

        let capturedByPhoto: [String: String]
        if let capturedAt {
            capturedByPhoto = capturedAt
        } else {
            capturedByPhoto = Dictionary(
                (try captureRows(sessionId: sessionId)).map { ($0.id, $0.capturedAt) },
                uniquingKeysWith: { first, _ in first }
            )
        }
        return rows.compactMap { row -> NavigationGroup? in
            guard let photoIds = parsePhotoIds(row.photoIdsJSON),
                  photoIds.count >= 2
            else { return nil }
            return NavigationGroup(
                id: row.id,
                type: NavigationGroupType(rawValue: row.type) ?? .burst,
                photoIds: photoIds,
                startAt: capturedByPhoto[photoIds[0]] ?? "",
                endAt: capturedByPhoto[photoIds[photoIds.count - 1]] ?? "",
                leadPhotoId: row.leadPhotoId,
                explanation: row.explanation,
                source: NavigationGroupSource(rawValue: row.source) ?? .automatic
            )
        }
    }

    /// TS: split(sessionId, groupId, beforePhotoId)。
    public func split(sessionId: String, groupId: String, beforePhotoId: String) throws -> [NavigationGroup] {
        let groups = try list(sessionId: sessionId)
        guard let group = groups.first(where: { $0.id == groupId }) else {
            throw NavigationError.groupNotFound
        }
        let splitIndex = group.photoIds.firstIndex(of: beforePhotoId) ?? -1
        if splitIndex <= 0 || splitIndex >= group.photoIds.count {
            throw NavigationError.splitOutOfGroup
        }
        let rows = try captureRows(sessionId: sessionId)
        let byId = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let replacements = [
            NavigationGroup(
                id: UUID().uuidString.lowercased(),
                type: group.type,
                photoIds: Array(group.photoIds[0..<splitIndex]),
                startAt: group.startAt,
                endAt: group.endAt,
                explanation: group.explanation,
                source: .manual
            ),
            NavigationGroup(
                id: UUID().uuidString.lowercased(),
                type: group.type,
                photoIds: Array(group.photoIds[splitIndex..<group.photoIds.count]),
                startAt: group.startAt,
                endAt: group.endAt,
                explanation: group.explanation,
                source: .manual
            ),
        ].map { withLead(group: $0, byId: byId) }

        try navigationRepo.replaceGroup(
            sessionId: sessionId,
            groupId: groupId,
            with: replacements.map { write($0, source: .manual, fingerprint: "") }
        )
        return try list(sessionId: sessionId)
    }

    /// TS: merge(sessionId, groupIds)。
    public func merge(sessionId: String, groupIds: [String]) throws -> [NavigationGroup] {
        let uniqueIds = Array(Set(groupIds))
        if uniqueIds.count < 2 {
            throw NavigationError.mergeMinTwo
        }
        let all = try list(sessionId: sessionId)
        let selected = all.filter { uniqueIds.contains($0.id) }
        if selected.count != uniqueIds.count {
            throw NavigationError.groupNotFound
        }
        if Set(selected.map { $0.type }).count != 1 {
            throw NavigationError.mergeTypeMismatch
        }
        let rows = try captureRows(sessionId: sessionId)
        let byId = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let order = Dictionary(rows.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let photoIds = Array(Set(selected.flatMap { $0.photoIds }))
            .sorted { (order[$0] ?? 0) < (order[$1] ?? 0) }
        let merged = withLead(
            group: NavigationGroup(
                id: UUID().uuidString.lowercased(),
                type: selected[0].type,
                photoIds: photoIds,
                startAt: "",
                endAt: "",
                explanation: "",
                source: .manual
            ),
            byId: byId
        )
        try navigationRepo.mergeGroups(
            sessionId: sessionId,
            groupIds: uniqueIds,
            into: write(merged, source: .manual, fingerprint: "")
        )
        return try list(sessionId: sessionId)
    }

    // MARK: captureRows

    /// TS: captureRows —— 主查询 + 每 800 个 asset_file 一次 IN 查询的
    /// technical_quality 结果（每文件最新一条）。
    private func captureRows(sessionId: String) throws -> [CaptureRow] {
        try captures(navigationRepo.captureRows(sessionId: sessionId))
    }

    private func captures(_ rows: [NavigationCaptureRow]) -> [CaptureRow] {
        rows.map { row in
            let quality = safeQuality(value: row.qualityJSON)
            return CaptureRow(
                id: row.id,
                filepath: row.filepath,
                filename: row.filename,
                capturedAt: row.capturedAt,
                cameraModel: row.cameraModel,
                hashHex: row.hashHex,
                rating: row.rating,
                qualityScore: quality.qualityScore,
                qualityWarnings: quality.warnings,
                hasQuality: quality.hasQuality
            )
        }
    }

    /// TS: safeQuality —— result_json 解析；status != 'failed' 且有 qualityScore
    /// 才算 hasQuality。
    private func safeQuality(value: String?) -> (qualityScore: Double, warnings: [String], hasQuality: Bool) {
        guard let value, let data = value.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return (0, [], false)
        }
        let score = (object["qualityScore"] as? NSNumber)?.doubleValue ?? 0
        let warnings = (object["warnings"] as? [Any])?.compactMap { $0 as? String } ?? []
        let status = object["status"] as? String
        let hasQuality = status != "failed" && (object["qualityScore"] as? NSNumber) != nil
        return (score, warnings, hasQuality)
    }

    // MARK: 分组

    /// TS: group —— 顺序扫描 + 边界判定（见文件头红线）。
    private func group(
        rows: [CaptureRow],
        type: NavigationGroupType,
        gapSeconds: Double,
        timestamps: [Double],
        sequences: [Int?]
    ) -> [NavigationGroup] {
        var groups: [NavigationGroup] = []
        var current: [CaptureRow] = []
        let flush = {
            if current.count >= 2 {
                groups.append(NavigationGroup(
                    id: UUID().uuidString.lowercased(),
                    type: type,
                    photoIds: current.map { $0.id },
                    startAt: current[0].capturedAt,
                    endAt: current[current.count - 1].capturedAt,
                    explanation: "",
                    source: .automatic
                ))
            }
            current = []
        }
        // timestamps/sequences 由 analyze 预计算并传入（见调用处注释）；
        // previous 存在时其行号恒为 index - 1：current 是连续后缀，只在边界 flush 后重新累积。
        for (index, row) in rows.enumerated() {
            let previous = current.last
            let gap = previous == nil ? 0 : (timestamps[index] - timestamps[index - 1]) / 1000
            let directoryChanged = previous.map { TSPath.dirname($0.filepath) != TSPath.dirname(row.filepath) } ?? false
            let sameCamera = previous == nil || previous!.cameraModel.isEmpty || row.cameraModel.isEmpty
                || previous!.cameraModel == row.cameraModel
            let previousSequence = previous == nil ? nil : sequences[index - 1]
            let currentSequence = sequences[index]
            let sequential = previousSequence == nil || currentSequence == nil
                || (currentSequence! > previousSequence! && currentSequence! - previousSequence! <= 3)
            let visualDistance = previous.flatMap { hammingDistance($0.hashHex, row.hashHex) }
            let visuallyRelated = visualDistance == nil || visualDistance! <= (type == .burst ? 14 : 24)
            let boundary = previous != nil && (
                !gap.isFinite ||
                gap < 0 ||
                gap > gapSeconds ||
                !sameCamera ||
                (type == .burst && (!sequential || !visuallyRelated)) ||
                (type == .scene && (directoryChanged || !visuallyRelated))
            )
            if boundary { flush() }
            current.append(row)
        }
        flush()
        return groups
    }

    /// TS: withLead —— 见文件头红线。
    private func withLead(group: NavigationGroup, byId: [String: CaptureRow]) -> NavigationGroup {
        let hasAnyQuality = group.photoIds.contains { byId[$0]?.hasQuality == true }
        let ranked = group.photoIds
            .compactMap { byId[$0] }
            .sorted { left, right in
                if !hasAnyQuality { return left.rating > right.rating }
                let hasClosedEyeRisk: ([String]) -> Bool = { warnings in
                    warnings.contains("closed_eye_risk_heuristic") || warnings.contains("closed_eye_risk")
                }
                let leftPenalty = hasClosedEyeRisk(left.qualityWarnings) ? 0.25 : 0
                let rightPenalty = hasClosedEyeRisk(right.qualityWarnings) ? 0.25 : 0
                // TS: (right.score + right.rating*0.08 - rightPenalty) -
                //      (left.score + left.rating*0.08 - leftPenalty) —— 降序。
                return (left.qualityScore + left.rating * 0.08 - leftPenalty)
                    > (right.qualityScore + right.rating * 0.08 - rightPenalty)
            }
        let lead = ranked.first
        let explanation: String
        if lead != nil && hasAnyQuality {
            explanation = "NAV_RECOMMEND_QUALITY"
        } else if let lead, lead.rating > 0 {
            explanation = "NAV_RECOMMEND_RATING"
        } else {
            explanation = "NAV_RECOMMEND_ORDER"
        }
        return NavigationGroup(
            id: group.id,
            type: group.type,
            photoIds: group.photoIds,
            startAt: byId[group.photoIds[0]]?.capturedAt ?? group.startAt,
            endAt: byId[group.photoIds[group.photoIds.count - 1]]?.capturedAt ?? group.endAt,
            leadPhotoId: lead?.id,
            explanation: explanation,
            source: group.source
        )
    }

    /// Preserve manual membership when refreshing the automatic groups.
    private func automaticGroups(
        _ groups: [NavigationGroup],
        excluding manualRows: [(type: String, photoIdsJSON: String)],
        byId: [String: CaptureRow],
        fingerprint: String
    ) -> [NavigationGroupWrite] {
        var manuallyGrouped: [NavigationGroupType: Set<String>] = [:]
        for row in manualRows {
            guard let type = NavigationGroupType(rawValue: row.type),
                  let ids = parsePhotoIds(row.photoIdsJSON) else { continue }
            manuallyGrouped[type, default: []].formUnion(ids)
        }
        return groups.compactMap { group in
            let manual = manuallyGrouped[group.type] ?? []
            let photoIds = group.photoIds.filter { !manual.contains($0) }
            guard photoIds.count >= 2 else { return nil }
            let filtered = NavigationGroup(
                id: group.id, type: group.type, photoIds: photoIds,
                startAt: group.startAt, endAt: group.endAt, explanation: "", source: .automatic)
            let ranked = photoIds == group.photoIds ? group : withLead(group: filtered, byId: byId)
            return write(ranked, source: .automatic, fingerprint: fingerprint)
        }
    }

    /// NavigationGroup → 仓储写入载荷（JSON 编码在 Persistence）。
    private func write(
        _ group: NavigationGroup,
        source: NavigationGroupSource,
        fingerprint: String
    ) -> NavigationGroupWrite {
        NavigationGroupWrite(
            id: group.id,
            type: group.type.rawValue,
            photoIds: group.photoIds,
            leadPhotoId: group.leadPhotoId,
            explanation: group.explanation,
            source: source.rawValue,
            fingerprint: fingerprint
        )
    }

    // MARK: 指纹

    /// TS: sha256(JSON.stringify([...]))。
    private func fingerprintHash(
        burst: Double, scene: Double, rows: [CaptureRow]
    ) throws -> String {
        let payload: [Any] = [
            "navigation.v2",
            burst,
            scene,
            rows.map { row -> [Any] in
                [
                    row.id,
                    row.capturedAt,
                    row.filename,
                    TSPath.dirname(row.filepath),
                    row.cameraModel,
                    row.hashHex,
                    row.rating,
                    row.qualityScore,
                    row.hasQuality,
                    row.qualityWarnings.sorted(),
                ]
            },
        ]
        // 载荷全是 String/Double/[String]，编码失败只可能是"将来有人塞了非 JSON 值"；
        // 抛给 analyze 的错误通道，别再让 try! 把进程带走。
        let data = try JSONSerialization.data(withJSONObject: payload)
        return SHA256.hash(Data(data)).map { String(format: "%02x", $0) }.joined()
    }


}

// MARK: - 纯函数（对账友好，独立测试）

/// filenameSequence 的编译后正则缓存（性能审计 R2）。
///
/// 旧实现每次调用都 `NSRegularExpression(pattern:)` 编译一次，而它是逐行分组路径
/// （1 万张会话两遍分组 ≈ 1-2 万次调用）。`NSRegularExpression` 创建后不可变，
/// 但未标注 Sendable，故按项目并发约定用 `Synchronization.Mutex` 锁盒子持有
/// （与 `OSAllocatedUnfairLock` 同类的「锁盒子」写法；不新增 @unchecked Sendable /
/// nonisolated(unsafe)，cleanup-ratchet 指标不变）。首次调用编译，之后命中缓存；
/// 模式与匹配语义逐字不变（仍是同一个 NSRegularExpression 引擎）。
private let filenameSequenceRegex = Mutex<NSRegularExpression?>(nil)

/// TS: filenameSequence —— 文件名尾部数字序列（无数字 → nil）。
func filenameSequence(_ filename: String) -> Int? {
    let basename = (filename as NSString).deletingPathExtension
    let fullRange = NSRange(location: 0, length: (basename as NSString).length)
    return filenameSequenceRegex.withLock { regex -> Int? in
        if regex == nil {
            regex = try? NSRegularExpression(pattern: #"(\d+)(?!.*\d)"#)
        }
        guard let regex,
              let match = regex.firstMatch(in: basename, range: fullRange)
        else { return nil }
        let range = match.range(at: 1)
        return Int((basename as NSString).substring(with: range))
    }
}

/// TS: hammingDistance —— 16 位 hex 的汉明距离（popcount）。
func hammingDistance(_ left: String, _ right: String) -> Int? {
    if left.isEmpty || right.isEmpty || left.count != right.count { return nil }
    guard let a = UInt64(left, radix: 16), let b = UInt64(right, radix: 16) else { return nil }
    return (a ^ b).nonzeroBitCount
}

/// parseISODate 的 EXIF/空格形态兜底解析器（性能审计 2026-11-17）。
///
/// 旧实现每次调用新建 3 个 formatter（ISO8601 ×2 + DateFormatter ×1），而它被
/// 逐行分组循环调用（1 万张照片 ≈ 2 万次调用 ≈ 6 万个 formatter）。带时区形态
/// 复用仓库唯一的 ISO 解析器 tsParseISODate（同一对 formatOptions、同一兜底顺序）；
/// 两种无时区形态由锁盒子持有（见下，评审 R5-03 修正了无锁静态共享）。
/// 取值与顺序与原实现逐条一致。
private enum LegacyWallDateParsers {
    private struct State {
        var exif: DateFormatter?
        var dashed: DateFormatter?
    }

    // 评审 R5-03：旧写法把两个 DateFormatter 放进 static let 无锁共享，违反本仓
    // RepositoryDateFormatters 自己的「DateFormatter 非线程安全、必须加锁」约定。
    // 现用 Synchronization.Mutex 锁盒子持有并在锁内解析（不新增 @unchecked Sendable /
    // nonisolated(unsafe)，cleanup-ratchet 指标不变）。顺序仍是 exif → dashed。
    private static let state = Mutex(State())

    static func date(from value: String) -> Date? {
        state.withLock { state -> Date? in
            if state.exif == nil {
                state.exif = make("yyyy:MM:dd HH:mm:ss")
                state.dashed = make("yyyy-MM-dd HH:mm:ss")
            }
            if let exif = state.exif, let date = exif.date(from: value) { return date }
            if let dashed = state.dashed, let date = dashed.date(from: value) { return date }
            return nil
        }
    }

    private static func make(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter
    }
}

/// TS: Date.parse(ISO string) → 毫秒时间戳。
func parseISODate(_ value: String) -> Double {
    // 前两步与原实现同义：ISO8601DateFormatter(.withInternetDateTime[, .withFractionalSeconds])。
    if let date = tsParseISODate(value) {
        return date.timeIntervalSince1970 * 1000
    }
    // 生产库的 date_taken 是 EXIF 原值（"2026:07:30 10:00:00"），
    // 也兼容无 T 的 ISO 空格形式；否则 gap 恒 NaN → 每张自成一组。
    if let date = LegacyWallDateParsers.date(from: value) {
        return date.timeIntervalSince1970 * 1000
    }
    return Double.nan
}

private func parsePhotoIds(_ json: String) -> [String]? {
    guard let data = json.data(using: .utf8),
          let ids = try? JSONSerialization.jsonObject(with: data) as? [String]
    else { return nil }
    return ids
}
