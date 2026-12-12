// 能力校验与模块选择由适配器负责，批次快照原样传给引擎。
import Foundation
import GatherPersistence
import GatherProtocol

// MARK: - 引擎

/// 交付引擎的通用操作（Coordinator 的模块无关公开面）。
public protocol DeliveryEngine: Sendable {
    var reloadAckGateEnabled: Bool { get }
    func confirm(sessionId: String, module: DeliveryModule, batch: DeliveryBatch?) throws -> DeliveryConfirmSummary
    func cleanup(sessionId: String, module: DeliveryModule, batch: DeliveryBatch?) async throws -> DeliveryCleanupSummary
    func finalize(sessionId: String, module: DeliveryModule, batch: DeliveryBatch?) async throws -> DeliveryFinalizeSummary
    func mirrorWriteback(
        sessionId: String,
        module: DeliveryModule,
        items: [DeliveryWritebackMirrorItem]
    ) throws -> DeliveryMirrorSummary
    func metadataSummary(sessionId: String, module: DeliveryModule?) throws -> MetadataSyncSummary
    func replay() async throws -> DeliveryReplaySummary
}

extension DeliveryCoordinator: DeliveryEngine {}

public extension DeliveryEngine {
    var reloadAckGateEnabled: Bool { true }
}

extension DeliveryModule {
    /// 无独立 flush 命令的模块，允许用户通过清理重试待完成的文件操作。
    var replaysBeforeCleanup: Bool { self == .faceKeyword || self == .similarity }
}

package extension DeliveryModuleAdapter {
    /// 挑片、人脸关键词和相似度沿用同一组用户可见错误码。
    func confirmSync(sessionId: String, batch: DeliveryBatch?) throws {
        do {
            let summary = try confirm(sessionId: sessionId, batch: batch)
            if let blocker = summary.unconfirmedSessionIds.first {
                throw DeliveryError.otherSessionNotConfirmed(sessionId: blocker)
            }
        } catch DeliveryCoordinatorError.confirmIncomplete {
            throw DeliveryError.confirmIncomplete
        } catch DeliveryCoordinatorError.reloadNotAcknowledged {
            throw DeliveryError.confirmRequiresSync
        }
    }

    func cleanupSync(sessionId: String, batch: DeliveryBatch?) async throws -> CleanupResult {
        let summary = try await cleanup(sessionId: sessionId, batch: batch)
        let conflicts = summary.conflictedXmpPaths.map {
            MetadataWritebackFailure.from(DeliveryError.externallyModified, xmpPath: $0).description
        }
        return CleanupResult(deletedCount: summary.deletedCount, errors: summary.errors + conflicts)
    }
}

// MARK: - 适配器

/// 模块能力：feature 差异的唯一声明处（不是 switch 在 Coordinator 里）。
public enum DeliveryModuleCapability: String, CaseIterable, Sendable, Equatable {
    case confirm
    case cleanup
    case finalize
    case mirrorWriteback
    case metadataSummary

    /// 各交付模块真实具备的能力（与迁移前三个 port 的方法集合一一对应）。
    ///
    /// - culling：confirm + cleanup + finalize + mirror + metadataSummary；
    /// - face-keyword / similarity：confirm + cleanup + mirror；
    /// - template / metadata：与 face/similarity 同形（交付面尚未单独接线）。
    public static func capabilities(for module: DeliveryModule) -> Set<DeliveryModuleCapability> {
        switch module {
        case .culling:
            return [.confirm, .cleanup, .finalize, .mirrorWriteback, .metadataSummary]
        case .faceKeyword, .similarity, .template, .metadata:
            return [.confirm, .cleanup, .mirrorWriteback]
        }
    }
}

/// 模块适配器错误（新码，不映射 GatherError；API 边界再转）。
public enum DeliveryModuleAdapterError: Error, Equatable, CustomStringConvertible, LocalizedError {
    /// 该模块没有这个能力（例如 face-keyword 没有 finalize）。
    case unsupportedCapability(module: DeliveryModule, capability: DeliveryModuleCapability)

    public var code: String { "DELIVERY_MODULE_UNSUPPORTED_CAPABILITY" }

    public var description: String {
        switch self {
        case .unsupportedCapability(let module, let capability):
            return "\(code): \(module.rawValue)/\(capability.rawValue)"
        }
    }

    public var errorDescription: String? { description }
}

/// 模块适配器：5 个方法 + 3 个只读属性（module/capabilities/engine）。
public protocol DeliveryModuleAdapter: Sendable {
    var module: DeliveryModule { get }
    var capabilities: Set<DeliveryModuleCapability> { get }
    /// 旧端口（replayPendingDeliveries 等引擎级操作）的转发依赖；不暴露内部行。
    var engine: any DeliveryEngine { get }

    func confirm(sessionId: String, batch: DeliveryBatch?) throws -> DeliveryConfirmSummary
    func cleanup(sessionId: String, batch: DeliveryBatch?) async throws -> DeliveryCleanupSummary
    func finalize(sessionId: String, batch: DeliveryBatch?) async throws -> DeliveryFinalizeSummary
    func mirrorWriteback(
        sessionId: String,
        items: [DeliveryWritebackMirrorItem]
    ) throws -> DeliveryMirrorSummary
    func metadataSummary(sessionId: String) throws -> MetadataSyncSummary
}

/// 生产适配器：把模块常量固定下来，能力之外的调用显式失败。
public struct CoordinatorDeliveryAdapter: DeliveryModuleAdapter {
    public let module: DeliveryModule
    public let capabilities: Set<DeliveryModuleCapability>
    public let engine: any DeliveryEngine

    public init(
        engine: any DeliveryEngine,
        module: DeliveryModule,
        capabilities: Set<DeliveryModuleCapability>? = nil
    ) {
        self.module = module
        self.capabilities = capabilities ?? DeliveryModuleCapability.capabilities(for: module)
        self.engine = engine
    }

    public func confirm(sessionId: String, batch: DeliveryBatch?) throws -> DeliveryConfirmSummary {
        try require(.confirm)
        return try engine.confirm(sessionId: sessionId, module: module, batch: batch)
    }

    public func cleanup(sessionId: String, batch: DeliveryBatch?) async throws -> DeliveryCleanupSummary {
        try require(.cleanup)
        return try await engine.cleanup(sessionId: sessionId, module: module, batch: batch)
    }

    public func finalize(sessionId: String, batch: DeliveryBatch?) async throws -> DeliveryFinalizeSummary {
        try require(.finalize)
        return try await engine.finalize(sessionId: sessionId, module: module, batch: batch)
    }

    public func mirrorWriteback(
        sessionId: String,
        items: [DeliveryWritebackMirrorItem]
    ) throws -> DeliveryMirrorSummary {
        try require(.mirrorWriteback)
        return try engine.mirrorWriteback(sessionId: sessionId, module: module, items: items)
    }

    public func metadataSummary(sessionId: String) throws -> MetadataSyncSummary {
        try require(.metadataSummary)
        return try engine.metadataSummary(sessionId: sessionId, module: module)
    }

    private func require(_ capability: DeliveryModuleCapability) throws {
        guard capabilities.contains(capability) else {
            throw DeliveryModuleAdapterError.unsupportedCapability(
                module: module, capability: capability)
        }
    }
}

public extension DeliveryCoordinator {
    /// 取得固定模块的适配器（组合根/Domain 服务默认接线用；不缓存，无状态）。
    func adapter(for module: DeliveryModule) -> CoordinatorDeliveryAdapter {
        CoordinatorDeliveryAdapter(engine: self, module: module)
    }
}
