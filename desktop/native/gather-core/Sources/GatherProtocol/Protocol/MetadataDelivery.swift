// desktop/native/gather-core/Sources/GatherProtocol/Protocol/MetadataDelivery.swift
// P1 下一波：metadata/template 交付的生命周期投影（confirm / finalize / 备份统计）。

import Foundation

/// 会话内物理交付的身份。数量和路径都可复用，回执与用户命令必须比对修订。
public struct DeliveryBatch: Codable, Equatable, Sendable {
    public enum Target: String, Codable, Sendable, CaseIterable {
        case automatic, folder, captureOne

        package func requiresReload(_ automatic: Bool) -> Bool {
            self == .captureOne || (self == .automatic && automatic)
        }
    }
    public enum Action: Sendable {
        case confirm(DeliveryBatch?)
        case manualReload(DeliveryBatch?)
        case setTarget(Target)
    }
    public let sessionId: String
    public let target: Target
    public let requiresReload: Bool
    public let revisions: [Int64: Int64]
    public let reloadable: Bool

    public init(sessionId: String, target: Target, requiresReload: Bool,
                revisions: [Int64: Int64], reloadable: Bool = false) {
        self.sessionId = sessionId
        self.target = target
        self.requiresReload = requiresReload
        self.revisions = revisions
        self.reloadable = reloadable
    }
}

public struct MetadataDeliveryRow: Codable, Equatable, Sendable, Identifiable {
    public var xmpPath: String
    public var status: String
    public var modules: [String]
    public var backupBytes: Int
    public var updatedAt: String

    public var id: String { xmpPath }

    public init(
        xmpPath: String,
        status: String,
        modules: [String],
        backupBytes: Int = 0,
        updatedAt: String = ""
    ) {
        self.xmpPath = xmpPath
        self.status = status
        self.modules = modules
        self.backupBytes = backupBytes
        self.updatedAt = updatedAt
    }
}

public struct MetadataDeliveryState: Codable, Equatable, Sendable {
    public var pending: Int
    public var written: Int
    public var synced: Int
    public var failed: Int
    public var conflict: Int
    public var backupCount: Int
    public var backupBytes: Int64
    public var requiresReloadAck: Bool
    public var batch: DeliveryBatch?
    public var rows: [MetadataDeliveryRow]
    /// 逐条失败/跳过原因（finalize/confirm 的 XMP_* 码）；UI 直接展示。
    public var notices: [String]
    /// 最近一次 finalize 的计数（nil = 本次不是 finalize 返回）。
    public var finalizedDeleted: Int?
    public var finalizedRetained: Int?
    public var finalizedSkipped: Int?

    public init(
        pending: Int = 0,
        written: Int = 0,
        synced: Int = 0,
        failed: Int = 0,
        conflict: Int = 0,
        backupCount: Int = 0,
        backupBytes: Int64 = 0,
        requiresReloadAck: Bool = false,
        rows: [MetadataDeliveryRow] = [],
        notices: [String] = [],
        finalizedDeleted: Int? = nil,
        finalizedRetained: Int? = nil,
        finalizedSkipped: Int? = nil,
        batch: DeliveryBatch? = nil
    ) {
        self.pending = pending
        self.written = written
        self.synced = synced
        self.failed = failed
        self.conflict = conflict
        self.backupCount = backupCount
        self.backupBytes = backupBytes
        self.requiresReloadAck = requiresReloadAck
        self.batch = batch
        self.rows = rows
        self.notices = notices
        self.finalizedDeleted = finalizedDeleted
        self.finalizedRetained = finalizedRetained
        self.finalizedSkipped = finalizedSkipped
    }
}
