// desktop/native/gather-core/Sources/GatherApplication/Services/Ingest/IngestService.swift
// P1 / D：摄取（计划 → 执行 → 校验），文件落地与库登记分离。
//
// 边界（重要）：本服务**只搬文件**，不写 photos/assets 表。登记统一交给
// IndexerService 扫描目标目录，避免把 RAW/JPEG 配对、volume/file_identity、
// checksum 回填这套语义复制成第二份实现。
//
// 安全原则：
// - 先计划后执行：plan 阶段完成重名检测、{seq} 一次性分配、去重判定；
// - 执行时先写专属暂存目录，校验通过后原子发布（不会覆盖后来出现的目标）；
// - 第二目的地只在主目的地校验通过后才复制；任何一步失败都记进结果，不抛出中断整批；
// - 主副本、sidecar 与第二目的地完成前保留源文件；失败时只回滚本次发布的文件。
// M14a：实现按职责拆到 IngestTypes.swift / IngestService+Plan.swift /
// IngestService+Execution.swift（纯搬移，参数/行为/注释零变化）。
import Foundation
import CryptoKit
import GatherProtocol

public final class IngestService: @unchecked Sendable {
    let fileManager: FileManager
    let now: @Sendable () -> Date
    /// P0 / C1：EXIF 读取端口（宿主注入 ImageIO 实现）。nil = 只按 mtime/now 命名。
    let exif: (any ExifProvider)?

    public init(
        fileManager: FileManager = .default,
        now: @escaping @Sendable () -> Date = { Date() },
        exif: (any ExifProvider)? = nil
    ) {
        self.fileManager = fileManager
        self.now = now
        self.exif = exif
    }

    /// Resolve existing ancestors on both sides before comparing a possibly
    /// unwritten output with its root.
    static func isWithin(_ path: String, root: String) -> Bool {
        guard !root.isEmpty else { return false }
        do {
            let target = try MoveJournal.canonicalPath(path)
            let base = try MoveJournal.canonicalPath(root)
            return target != base && target.hasPrefix(base == "/" ? base : base + "/")
        } catch {
            return false
        }
    }

    public enum IngestError: Error, Equatable, CustomStringConvertible, CodedError {
        case checksumMismatch(String)
        case destinationExists(String)
        case outsideDestinationRoot(String)
        /// 上次 replace 中途崩溃遗留的备份：拒绝覆盖并要求人工确认（绝不静默删除）。
        case leftoverReplaceBackup(String)
        case leftoverTransfer(String)
        case fileChanged(String)
        public var code: GatherErrorCode {
            switch self {
            case .checksumMismatch: .INGEST_CHECKSUM_MISMATCH
            case .destinationExists: .INGEST_DESTINATION_EXISTS
            case .outsideDestinationRoot: .INGEST_PATH_INVALID
            case .leftoverReplaceBackup, .leftoverTransfer, .fileChanged: .INGEST_TRANSFER_FAILED
            }
        }

        public var description: String {
            switch self {
            case .checksumMismatch(let path): "校验失败（复制后内容不一致）：\(path)"
            case .destinationExists(let path): "目标已存在，拒绝覆盖：\(path)"
            case .outsideDestinationRoot(let path): "目标不在目的地根目录下：\(path)"
            case .leftoverReplaceBackup(let path):
                "发现上次替换遗留的备份，可能是您的原片，请人工确认后再重试：\(path)"
            case .leftoverTransfer(let path):
                "发现旧版导入留下的文件，可能是您的原片，请人工确认后再重试：\(path)"
            case .fileChanged(let path): "导入期间文件发生变化：\(path)"
            }
        }
    }

    /// 流式 SHA-256（大文件不整块进内存）。
    public func checksum(_ path: String) throws -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: path])
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 4 << 20), !data.isEmpty else { return false }
            hasher.update(data: data)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
