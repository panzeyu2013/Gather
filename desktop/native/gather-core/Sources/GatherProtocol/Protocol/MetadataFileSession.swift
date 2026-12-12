// JPEG 内嵌会话和文件替换前的持久化回调。实现位于 GatherMetadataIO。
import Foundation

/// 一次写回的结果（供 deliveries.base_fingerprint / backup_path 落库）。
public struct MetadataRewriteReport: Codable, Equatable, Sendable {
    public var bytesBefore: Int64
    public var bytesAfter: Int64
    /// "size:mtimeMs:sha256" —— 与 MetadataFingerprint 同格式。
    public var fingerprintAfter: String
    /// 写后扫描段 SHA-256（写前/写后必须相等）。
    public var scanDigest: String
    public var touchedIIM: Bool
    public var headerBackupPath: String

    public init(
        bytesBefore: Int64, bytesAfter: Int64, fingerprintAfter: String,
        scanDigest: String, touchedIIM: Bool, headerBackupPath: String
    ) {
        self.bytesBefore = bytesBefore
        self.bytesAfter = bytesAfter
        self.fingerprintAfter = fingerprintAfter
        self.scanDigest = scanDigest
        self.touchedIIM = touchedIIM
        self.headerBackupPath = headerBackupPath
    }
}

/// 一个已经打开的内嵌目标。生命周期：open → (optional backup) → commit/abort。
public protocol MetadataRewriteSession: AnyObject, Sendable {
    /// 打开时的 "size:mtimeMs:sha256"（一次遍历算出）。
    var fingerprintBefore: String { get }
    /// 盘上当前属性（XMP + IIM，sidecar 覆盖规则由实现决定）。
    var attributes: MetadataWriteAttributes { get }
    /// 头部字节数（诊断/预算用）。
    var headerByteCount: Int { get }
    /// 写头部备份（幂等：重复调用返回同一路径）。
    func writeHeaderBackup() async throws -> String
    /// 提交（写临时文件 → 替换前校验 → 原子替换）。
    func commit(_ attributes: MetadataWriteAttributes) async throws -> MetadataRewriteReport
    /// 放弃（关闭句柄/清临时文件）。
    func abort() async
}

/// 内嵌目标的会话工厂。返回 nil = 不是内嵌目标或不支持（sidecar/RAW/fake）。
public protocol MetadataRewriteSessionFactory: Sendable {
    func open(photoPath: String) async throws -> (any MetadataRewriteSession)?
}

/// 文件写入者在校验完临时文件、替换目标前提供完整输出的 SHA-256。
/// 回调失败时禁止替换。只有支持这个回调的写入者才可在崩溃后自动补确认。
package typealias MetadataOutputRecorder = @Sendable (_ path: String, _ sha256: String) throws -> Void

package protocol StagedMetadataProvider: XMPProvider {
    func writeAttributes(
        photoPath: String, attributes: MetadataWriteAttributes, beforeInstall: MetadataOutputRecorder?
    ) async throws
}

package protocol StagedMetadataSession: MetadataRewriteSession {
    func commit(_ attributes: MetadataWriteAttributes,
                beforeInstall: MetadataOutputRecorder?) async throws -> MetadataRewriteReport
}
