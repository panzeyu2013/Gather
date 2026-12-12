// desktop/native/gather-core/Sources/GatherProtocol/API/Inputs/JobInputs.swift
// Cut 1 / 阶段 1A：JobAPI 输入（jobs.* 4 条 + index.scan -> 5 个方法）。
//
// 对应命令：jobs.list / cancel / retry / clear_completed、index.scan。
// 复用：JobRequest 直接复用 Protocol/Jobs.swift 的 JobCreateParams
// （它是 99 个 *Params 中唯一有真实调用方的类型；形状与 JobService.create 一致）。
// 校验归属：
// - jobs.list 的 includeCheckpoint 缺省 true（旧命令只读取 bool，非 bool 视为 true）；
// - jobs.clear_completed 为破坏性入口，使用 Confirmed<ClearCompletedInput>；
// - index.scan 不再有独立方法：调用方用 start(JobCreateParams.metadataScan(...))。
//   R1 P1-3：dedupeKey/checkpoint 是 Job 去重与续跑的服务端私有规则，
//   只能由本文件的工厂定义；UI/Host 只传 sessionId + 业务扫描范围。

import Foundation
import CryptoKit

/// JobAPI.start 的请求类型（设计里的 JobRequest；复用既有 JobCreateParams）。
public typealias JobRequest = JobCreateParams

/// 新扫描的输入范围。重试已存在的任务时，沿用那一行的请求和 checkpoint。
public enum MetadataScanScope: Equatable, Sendable {
    case directory
    case paths([String])
    case workspace

    private static let scopeKey = "scanScope"
    private static let pathsKey = JobCreateParams.metadataScanRequestedPathsKey

    package init(checkpoint: [String: JSONValue]) throws {
        if checkpoint[Self.scopeKey] == .string("workspace") {
            self = .workspace
            return
        }
        guard let value = checkpoint[Self.pathsKey] else {
            guard checkpoint[Self.scopeKey] == nil else {
                throw GatherError.invalidParameter(field: Self.scopeKey, reason: "missing scan paths")
            }
            self = .directory
            return
        }
        guard checkpoint[Self.scopeKey] == nil || checkpoint[Self.scopeKey] == .string("paths"),
              let elements = value.arrayElements else {
            throw GatherError.invalidParameter(field: Self.pathsKey, reason: "expected a path array")
        }
        let paths = elements.compactMap(\.stringValue)
        guard paths.count == elements.count else {
            throw GatherError.invalidParameter(field: Self.pathsKey, reason: "expected strings")
        }
        // 旧任务用空数组表示全树。新任务用 scope 区分显式空集合。
        self = paths.isEmpty && checkpoint[Self.scopeKey] == nil ? .directory : .paths(paths)
    }

    fileprivate var arguments: (identity: String, checkpoint: [String: JSONValue]) {
        switch self {
        case .directory:
            // 舍弃历史会话级键，避免新全量任务与旧版本已入队的窄扫描合并。
            return (":directory", [:])
        case .workspace:
            return (":workspace", [Self.scopeKey: .string("workspace")])
        case .paths(let paths):
            let normalized = Set(paths.map(ScanPath.canonical)).sorted()
            let digest = SHA256.hash(data: Data(normalized.joined(separator: "\u{0}").utf8))
            let identity = digest.map { String(format: "%02x", $0) }.joined()
            return (":paths:\(identity)", [
                Self.scopeKey: .string("paths"),
                Self.pathsKey: .array(normalized.map(JSONValue.string)),
            ])
        }
    }
}

// MARK: - Job 请求工厂

extension JobCreateParams {
    public static let metadataScanRequestedPathsKey = "requestedPaths"

    /// 目录全树扫描的基础键。指定范围和触发选项使用各自的任务标识。
    public static func metadataScanDedupeKey(sessionId: String) -> String {
        metadataScan(sessionId: sessionId, scope: .directory).dedupeKey
    }

    public static func metadataScan(
        sessionId: String,
        requestedPaths: [String]?
    ) -> JobCreateParams {
        let scope = requestedPaths.flatMap { $0.isEmpty ? nil : MetadataScanScope.paths($0) }
        return metadataScan(sessionId: sessionId, scope: scope ?? .directory)
    }

    public static func metadataScanCheckpoint(requestedPaths: [String]?) -> [String: JSONValue] {
        metadataScan(sessionId: "", requestedPaths: requestedPaths).checkpoint ?? [:]
    }

    public static func metadataScan(
        sessionId: String,
        scope: MetadataScanScope,
        autoQuality: Bool = false,
        generation: String? = nil
    ) -> JobCreateParams {
        let arguments = scope.arguments
        var key = "metadata.scan:\(sessionId)" + arguments.identity
        var checkpoint = arguments.checkpoint
        if autoQuality {
            key += ":quality"
            checkpoint["autoQuality"] = .bool(true)
        }
        if let generation { key += ":generation:\(generation)" }
        return JobCreateParams(
            type: .metadataScan,
            scopeType: "session",
            scopeId: sessionId,
            dedupeKey: key,
            checkpoint: checkpoint
        )
    }

    /// ingest.run checkpoint 的请求键，必须与 Host 执行器读取的键一致。
    public static let ingestRunRequestKey = "request"

    package static let ingestMoveJournalKey = "moveJournal"
    package static let ingestMoveJournalUnplanned = "unplanned"
    package static let ingestMoveJournalRequired = "required"

    /// 摄取 Job 的唯一构造入口：完整请求编码进 checkpoint，执行器按同一形状解码。
    /// P2：dedupeKey 带请求指纹；同会话换来源再摄取不得复用旧 job（否则返回
    /// 上一次请求的结果）。完全相同的请求仍复用活跃 job。
    public static func ingestRun(_ input: SessionIngestInput) throws -> JobCreateParams {
        let data = try JSONValueCoding.encoder.encode(input)
        // A repeated move request must find the same job after a process restart.
        let stableData = input.moveInsteadOfCopy
            ? try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: .sortedKeys)
            : data
        let json = String(decoding: stableData, as: UTF8.self)
        var fingerprint: UInt64 = 1_469_598_103_934_665_603
        for byte in json.utf8 {
            fingerprint = (fingerprint ^ UInt64(byte)) &* 1_099_511_628_211
        }
        var checkpoint: [String: JSONValue] = [
            "operation": .string("ingest"),
            ingestRunRequestKey: .string(json),
        ]
        if input.moveInsteadOfCopy {
            checkpoint[ingestMoveJournalKey] = .string(ingestMoveJournalUnplanned)
        }
        // 复用 checksum.backfill 作为 Job 载体：analysis_jobs.type 的 CHECK 约束
        // 不含 ingest.run，且本设计明确不改 schema；执行器按 operation 分派。
        return JobCreateParams(
            type: .checksumBackfill,
            scopeType: "session",
            scopeId: input.sessionId,
            dedupeKey: "ingest.run:\(input.sessionId):\(String(fingerprint, radix: 16))",
            checkpoint: checkpoint
        )
    }
}

/// jobs.list 的过滤条件。
public struct JobListFilter: Decodable, Sendable, Equatable {
    public let includeCheckpoint: Bool
    public let scopeId: String?

    public init(includeCheckpoint: Bool = true, scopeId: String? = nil) {
        self.includeCheckpoint = includeCheckpoint
        self.scopeId = scopeId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.includeCheckpoint = try container.decodeIfPresent(Bool.self, forKey: .includeCheckpoint) ?? true
        self.scopeId = try container.decodeIfPresent(String.self, forKey: .scopeId)
    }

    private enum CodingKeys: String, CodingKey {
        case includeCheckpoint, scopeId
    }
}

/// jobs.clear_completed 的载荷（Confirmed<ClearCompletedInput>）。
public struct ClearCompletedInput: Decodable, Sendable, Equatable {
    /// false = 只清成功终态（默认，保护阶段证据）；true = 只清失败/中断/取消。
    public let includeFailed: Bool

    public init(includeFailed: Bool = false) {
        self.includeFailed = includeFailed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.includeFailed = try container.decodeIfPresent(Bool.self, forKey: .includeFailed) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case includeFailed
    }
}
