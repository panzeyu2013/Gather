// desktop/native/gather-core/Sources/GatherProtocol/Protocol/Core.swift
// TS 源: packages/shared/src/protocol/core.ts（契约基线: docs/IPC_CONTRACT.md）
// 纯值类型契约层：禁止依赖任何 TS 运行时；仅 Foundation。
//
// 映射决策:
// - TS string-literal 联合 → Swift `String` 原始值枚举，rawValue 与 TS 字符串逐一对应；
//   不做 unknown 兜底 —— 解码失败即契约漂移，由对账测试捕获。
// - TS 可选字段 `?` → Swift `Optional`，缺省即 nil；编码时 nil 不输出 key（与 TS 一致）。
// - TS `Record<string, unknown>` → `[String: JSONValue]`（JSONValue 为任意 JSON 值的枚举）。

import Foundation

// ── 状态枚举 ──
// TS: SessionStatus / AnalysisStatus / WritebackStatus（core.ts）

public enum SessionStatus: String, Codable, CaseIterable, Equatable, Sendable {
    case draft
    case photosLoaded = "photos_loaded"
    case analyzing
    case review
    case completed
}

public enum AnalysisStatus: String, Codable, CaseIterable, Equatable, Sendable {
    case idle
    case running
    case done
    case failed
    case cancelled
}

public enum WritebackStatus: String, Codable, CaseIterable, Equatable, Sendable {
    case idle
    case running
    case done
    case partial
    case cleaned
}

// ── 任意 JSON 值 ──
// TS: Record<string, unknown> / 响应 error.params 里的 value 类型
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "无法解码 JSONValue")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

// ── JSONValue 访问器 ──
// 供宿主（gather-app）等消费方安全读取，避免在模块外做 case 模式匹配
// （macOS 26 SDK Foundation 自带同名 JSONValue，模块外 .object 等模式
// 会解析到 Foundation 版本导致编译错误；访问器集中在本模块内实现）。
// 注意：stringValue/arrayValue 已有 RepositorySupport.swift 的重载（String
// /[String] 语义），此处不重复定义。
public extension JSONValue {
    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// 原始数组元素（RepositorySupport.arrayValue 是 [String]? 便捷版）。
    var arrayElements: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }
}

// ── JSONValue 便捷访问器（Cut 3 / 3a 从 RepositorySupport.swift 上移）──
// 键与 TS `JSON.stringify` 一致，不做 key 转换。原注释：Protocol 侧不重复定义
// stringValue/arrayValue（String/[String] 语义），这里承接仓库层与算法层共用的
// 便捷方法；Persistence/Analysis/Domain 经 import GatherProtocol 使用。

/// JSONValue 编解码器的共享实例（性能审计 2026-11-17）。
///
/// `JSONValue.parse` / `stringify` 在逐行路径上被高频调用（元数据缓存行的
/// keywords/descriptive、人脸 bbox、分析指纹等），旧实现每次调用新建
/// JSONEncoder/JSONDecoder。默认配置下二者没有跨调用可变状态（Foundation 已标
/// Sendable），复用不改变任何输出字节；损坏输入的抛错/回落语义也不变。
package enum JSONValueCoding {
    package static let encoder = JSONEncoder()
    package static let decoder = JSONDecoder()
}

extension JSONValue {
    public subscript(_ key: String) -> JSONValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var arrayValue: [String]? {
        guard case .array(let items) = self else { return nil }
        return items.compactMap { $0.stringValue }
    }

    /// TS `JSON.stringify`。
    public static func stringify(_ value: JSONValue) throws -> String {
        let data = try JSONValueCoding.encoder.encode(value)
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// TS `JSON.parse`（解析失败抛出）。
    public static func parse(_ string: String) throws -> JSONValue {
        try JSONValueCoding.decoder.decode(JSONValue.self, from: Data(string.utf8))
    }

    /// Int64 → 数字（现有 case 为 .number(Double)，双端无损）。
    public static func int(_ value: Int64) -> JSONValue {
        .number(Double(value))
    }

    /// Double → 数字。
    public static func real(_ value: Double) -> JSONValue {
        .number(value)
    }
}

// ── 错误码 ──
// TS: GatherErrorCode（packages/shared/src/errors.ts，GATHER_ERROR_CODES as const）
// 映射决策：case 名与 TS 码同名（Swift 允许大写 case 名），String rawValue 自动等于 case 名，
// 因此 rawValue 与 TS 字符串逐字一致，无需显式 rawValue 与 `// TS:` 重命名标注。
public enum GatherErrorCode: String, Codable, CaseIterable, Equatable, Sendable {
    // C1 集成
    case C1_NOT_RUNNING
    case C1_NO_DOCUMENT
    case C1_NOT_AUTHORIZED
    case C1_SCRIPT_FAILED
    case C1_RELOAD_INCOMPLETE
    /// Capture One AppleScript 调用超时（宿主桥 `.timedOut`）。
    case C1_SCRIPT_TIMEOUT
    /// 导入时 Capture One 未选中任何照片（AppDelegate 通知载荷）。
    case C1_NO_SELECTED_PHOTOS
    /// G3：能从 C1 读判断数据但读取失败（脚本/字典/无文档等）——导入**不阻塞**，
    /// 退回仅按文件导入；UI 用本码提示「未能读取 C1 判断」。
    /// 与 C1_SCRIPT_FAILED 的区别：后者是「桥接坏了」（用户操作失败），本码是
    /// 「可选增强数据缺失」（导入已完成，判断数据没有带进来）。
    case C1_JUDGEMENTS_UNAVAILABLE
    /// 宿主初始化尚未完成时触发 C1 导入（菜单在启动早期即可用，回调还没挂上）。
    /// 语义不是「Capture One 未配置」——UI 必须提示「正在初始化」，而不是未知错误。
    /// 收进枚举而不是裸字符串：app 侧有一条「文案表不得含枚举之外的码」的契约测试。
    case GATHER_BOOTSTRAPPING
    case SCAN_READ_FAILED
    // XMP / metadata 同步协调 + writeback
    case XMP_CONFLICT_RESOLUTION_REQUIRED
    case XMP_CONFIRM_INCOMPLETE
    case XMP_CLEANUP_REQUIRES_LOADED
    case XMP_CONFIRM_REQUIRES_SYNC
    /// 结清时仍有未确认的关联会话：不得谎报成功（审查 N2/声明 12）。
    case XMP_CONFIRM_OTHER_SESSION_PENDING
    case XMP_EXTERNALLY_MODIFIED
    case XMP_BACKUP_MISSING
    // sidecar 文档本身的读写故障（SidecarXMPProvider 抛出，客户端按键分流处理）
    case XMP_DOCUMENT_CORRUPT
    case XMP_DOCUMENT_UNSUPPORTED
    case XMP_DOCUMENT_READ_FAILED
    case XMP_WRITE_FAILED
    case XMP_WRITE_VERIFICATION_FAILED
    case XMP_BACKUP_FAILED
    case XMP_RESTORE_FAILED
    case XMP_CLEANUP_ABORTED_EXTERNAL_EDIT
    case XMP_EXTERNAL_EDIT_CONFLICT
    case XMP_RELOAD_NOT_ACKED
    case XMP_CONFLICT_NOT_FOUND
    case XMP_CONFLICT_DETAILS_UNAVAILABLE
    case XMP_CHOICE_MISSING
    case XMP_ORPHAN_NOT_FOUND
    case XMP_ORPHAN_NOT_RETRYABLE
    case XMP_WRITER_TIMEOUT
    /// P1：JPEG 内嵌 IPTC/XMP 无法靠写 .xmp sidecar 清空（Bridge/C1 仍读到旧值）。
    /// 写 sidecar 成功但盘上合成值仍带被清空的字段 = 显式失败，不谎报成功。
    case JPEG_EMBEDDED_CLEAR_UNSUPPORTED
    case WRITEBACK_OTHER_MODULE_ACTIVE
    case WRITEBACK_UNDO_FACE_FAILED
    case WRITEBACK_FAILURES_PENDING
    case WRITEBACK_GROUP_NOT_IN_SESSION
    // Export 校验
    case EXPORT_PARAMS_INVALID
    case EXPORT_CONFIRMATION_REQUIRED
    case EXPORT_DIR_INVALID
    case EXPORT_DIR_ABSOLUTE_REQUIRED
    case EXPORT_DIR_ROOT_FORBIDDEN
    case EXPORT_DIR_INSIDE_SESSION
    case EXPORT_FORMAT_INVALID
    case EXPORT_FORMAT_UNSUPPORTED
    case EXPORT_VARIANT_POLICY_INVALID
    case EXPORT_ORIGINAL_NO_TRANSFORM
    case EXPORT_NAMING_EMPTY
    case EXPORT_NAMING_INVALID_CHARS
    case EXPORT_JPEG_QUALITY_INVALID
    case EXPORT_MAX_DIMENSION_INVALID
    case EXPORT_START_INDEX_INVALID
    case EXPORT_WATERMARK_TYPE_UNSUPPORTED
    case EXPORT_WATERMARK_TEXT_EMPTY
    case EXPORT_WATERMARK_OPACITY_INVALID
    case EXPORT_WATERMARK_FONT_SIZE_INVALID
    case EXPORT_XMP_CONFLICT
    case EXPORT_PATH_INVALID
    case EXPORT_DESTINATION_CHANGED
    case EXPORT_SOURCE_CHANGED
    case EXPORT_SCOPE_UNSUPPORTED
    /// 本次交付零成功且存在失败项（审查 D02）：全失败不得被记成交付完成。
    case EXPORT_ALL_FAILED
    /// 逐项可执行性诊断（审查 D09）：导出计划里该源文件不存在。
    case EXPORT_SOURCE_MISSING
    /// 逐项可执行性诊断（审查 D09）：源文件存在但不可读（权限/卷离线）。
    case EXPORT_SOURCE_UNREADABLE
    case EXPORT_RAW_CONVERT_UNSUPPORTED
    // W3 整套交付（output.run）／WebDAV 发布
    /// 没有任何可执行的配方。
    case OUTPUT_NO_RECIPES
    /// 交付根目录非法（空串/相对路径）。
    case OUTPUT_ROOT_INVALID
    /// 配方目标目录非法（相对路径/占位符展开后仍非法）。
    case OUTPUT_DESTINATION_INVALID
    /// 两条配方会写到同一目录（同一批成片互相覆盖）。
    case OUTPUT_RECIPE_CONFLICT
    /// manifest 写入失败：成片已写出，但审计/续跑记录缺失。
    case OUTPUT_MANIFEST_FAILED
    case WEBDAV_URL_INVALID
    case WEBDAV_LOCAL_MISSING
    case WEBDAV_NO_MATCHING_FILES
    case WEBDAV_KEYCHAIN_FAILED
    // Navigation
    case NAV_BURST_GAP_INVALID
    case NAV_SCENE_GAP_INVALID
    case NAV_GROUP_NOT_FOUND
    case NAV_MERGE_MIN_TWO
    case NAV_MERGE_TYPE_MISMATCH
    case NAV_SPLIT_OUT_OF_GROUP
    // Culling + culling history
    case CULLING_EMPTY_SELECTION
    case CULLING_PHOTOS_NOT_IN_SESSION
    case CULLING_HISTORY_NOT_FOUND
    case CULLING_HISTORY_ALREADY_UNDONE
    case CULLING_HISTORY_NOT_UNDONE
    case CULLING_HISTORY_DIVERGED
    case CULLING_HISTORY_STALE
    case CULLING_HISTORY_CORRUPT
    case CULLING_UNDO_NOT_LATEST
    case CULLING_REDO_OUT_OF_ORDER
    case CULLING_NO_SIMILARITY
    case CULLING_GROUP_TOO_SMALL
    case CULLING_KEEP_NOT_IN_GROUP
    case CULLING_CURSOR_INVALID
    case CULLING_FILTER_INVALID
    // Triage（技术质量初筛）
    case TRIAGE_NOT_READY
    case TRIAGE_STALE
    case TRIAGE_APPLY_INVALID
    case TRIAGE_POLICY_INVALID
    // 关键词（K0）
    case KEYWORD_OWNED_BY_SOURCE
    // Asset relink
    case ASSET_RELINK_XMP_BUSY
    case ASSET_RELINK_OUTBOX_CONFLICT
    case ASSET_RELINK_XMP_CONFLICT
    /// 淘汰/手动移动的目标路径已被其它 asset_files 行登记（不能覆盖/合并，整次移出回滚）。
    case ASSET_RELINK_TARGET_EXISTS
    /// 重链接根目录校验（缺陷⑥）：同根 / 两向嵌套 / 根下无登记文件 / 无候选
    /// 通过身份校验 —— 一律显式失败，绝不用 0 冒充成功。
    case ASSET_RELINK_SAME_ROOT
    case ASSET_RELINK_NESTED_ROOT
    case ASSET_RELINK_NO_FILES_REGISTERED
    case ASSET_RELINK_NO_VERIFIED_FILE
    // Face 关键字服务 + 模型下载
    case FACE_EPS_INVALID
    case FACE_MIN_CLUSTER_INVALID
    case FACE_NO_PHOTOS
    case FACE_SELF_MERGE
    // P0 / F0：拆分与复核
    case FACE_CLUSTER_BOUND
    case FACE_SPLIT_EMPTY
    case FACE_SPLIT_INVALID_MEMBER
    case FACE_SPLIT_KEEP_ONE
    case FACE_SPLIT_MEMBER_UNRESOLVED
    case FACE_REVIEW_CURSOR_INVALID
    // B0：备份 / 恢复 / 诊断
    case BACKUP_FAILED
    case BACKUP_VERIFY_FAILED
    case BACKUP_INSUFFICIENT_SPACE
    case BACKUP_PERMISSION_DENIED
    case BACKUP_BUSY
    case RESTORE_FAILED
    case JOB_RESTORE_REVIEW_REQUIRED
    case RESTORE_VERIFY_FAILED
    case RESTORE_VERSION_UNSUPPORTED
    case RESTORE_INSUFFICIENT_SPACE
    case RESTORE_PERMISSION_DENIED
    case RESTORE_BUSY
    case DIAGNOSTICS_EXPORT_FAILED
    // Similarity
    case SIM_THRESHOLD_INVALID
    case SIM_MIN_GROUP_INVALID
    case SIM_ANALYSIS_MISSING
    case SIM_THRESHOLD_NO_RESULTS
    case SIM_PREVIEW_REQUIRED
    case SIM_PREVIEW_STALE
    // Session 来源 + 身份
    case SESSION_SOURCE_NOT_DIR
    case SESSION_SOURCE_ROOT_FORBIDDEN
    /// 指定根目录不包含工作区内的全部照片（params[count] 为根外张数）。
    case SESSION_SOURCE_EXCLUDES_PHOTOS
    case SESSION_NOT_FOUND
    case SESSION_IDS_REQUIRED
    // Culling
    case CULLING_PHOTO_NOT_IN_SESSION
    case CULLING_REVISION_CONFLICT
    /// 选择在“预览/确认”与“执行”之间发生变化（scope/filters/组员）。
    case CULLING_SELECTION_CHANGED
    case CULLING_PATCH_INVALID
    case CULLING_INVALID_SCOPE
    case CULLING_FINALIZE_CONFIRM_REQUIRED
    case CULLING_RESET_CONFIRM_REQUIRED
    case CULLING_NO_DECISIONS
    // Writeback / cleanup 确认
    case WRITEBACK_CONFIRM_REQUIRED
    case WRITEBACK_RETRY_CONFIRM_REQUIRED
    case WRITEBACK_CLEANUP_CONFIRM_REQUIRED
    case FKW_UNBIND_CONFIRM_REQUIRED
    case FKW_CLEANUP_CONFIRM_REQUIRED
    // Face 关键字服务
    case FKW_NO_OBSERVATIONS
    case FKW_ANALYSIS_RUNNING
    case FKW_CLUSTER_NOT_FOUND
    case FKW_CLUSTER_NOT_IN_SESSION
    case FKW_CLUSTER_MEMBER_NOT_FOUND
    case FKW_ROLE_NAME_EMPTY
    case FKW_KEYWORDS_INVALID
    case FKW_ITEMS_INVALID
    /// 写回预览已过期（绑定/成员/关键词在预览后发生变化）。
    case FKW_PREVIEW_STALE
    // Similarity
    case SIM_ANALYSIS_RUNNING
    case SIM_NO_PHOTOS
    case SIM_NO_HASH_DATA
    case SIM_NO_HASH_RECLUSTER
    case SIM_NO_RESULTS
    // Duplicate / metadata / jobs / settings / quality / index / asset
    case DUP_RESOLVE_CONFIRM_REQUIRED
    case DUP_RESOLVE_MEMBER_CONFIRM_REQUIRED
    /// 视觉阈值非法（§4.2 P2）：必须是 0...64 的整数。
    case DUP_THRESHOLD_INVALID
    case DUP_GROUP_NOT_FOUND
    case DUP_MEMBER_NOT_FOUND
    case DUPLICATE_SCAN_BUSY
    case METADATA_RESOLVE_ORPHAN_CONFIRM_REQUIRED
    case METADATA_KEYWORDS_INVALID
    case METADATA_PATCH_INVALID
    case METADATA_RATING_INVALID
    case METADATA_LABEL_INVALID
    case METADATA_KEYWORDS_OP_INVALID
    case METADATA_PATCH_EMPTY
    case METADATA_MUTATION_EMPTY
    /// 模板预览之后模板字段/照片集/policy 发生变化（apply 前复算令牌）。
    case METADATA_PREVIEW_STALE
    // Metadata 模板批次
    case TEMPLATE_NOT_FOUND
    case TEMPLATE_BATCH_NOT_FOUND
    case TEMPLATE_BATCH_ALREADY_UNDONE
    case TEMPLATE_BATCH_TYPE_MISMATCH
    case SETTINGS_LANGUAGE_INVALID
    case QUALITY_NO_ASSET_FILE
    case INDEX_SESSION_NO_SOURCE
    // 摄取失败
    case INGEST_CHECKSUM_MISMATCH
    case INGEST_DESTINATION_EXISTS
    case INGEST_PATH_INVALID
    case INGEST_TRANSFER_FAILED
    case ASSET_LINK_CANDIDATE_NOT_FOUND
    case ASSET_FILE_NOT_LINKED
    case ASSET_MIGRATION_INCOMPLETE
    case SESSION_DELETE_NOT_CONFIRMED
    case MODEL_EXTRACT_FAILED
    case FACE_WORKERS_INIT_FAILED
    case FILTER_CRITERIA_INVALID
    case FILTER_FIELD_UNKNOWN
    case ALBUM_DELETE_CONFIRM_REQUIRED
    case ALBUM_NOT_FOUND
    case PERSON_NOT_FOUND
    case PERSON_MERGE_CONFIRM_REQUIRED
    case PERSON_REMOVE_PHOTO_CONFIRM_REQUIRED
    case ASSET_LINK_ACCEPT_CONFIRM_REQUIRED
    case ASSET_LINK_REJECT_CONFIRM_REQUIRED
    case ASSET_RELINK_CONFIRM_REQUIRED
    // Cut 1（D-010）：类型化 API 的通用参数错误与路径授权错误。
    case INVALID_PARAM
    case PHOTO_NOT_FOUND
}

// ── 共享的 writeback / cleanup 类型（core.ts:35-105）──
// face.ts import type { WritebackOptions, WritebackItem } from './core'，
// 这些类型属 core.ts 归属，Face.swift 直接引用。

// TS: WritebackAttributes（core.ts:35-40）
public struct WritebackAttributes: Codable, Equatable, Sendable {
    public var keywords: [String]? // TS: keywords?
    public var rating: Double? // TS: rating?
    public var label: String? // TS: label?

    public init(keywords: [String]? = nil, rating: Double? = nil, label: String? = nil) {
        self.keywords = keywords
        self.rating = rating
        self.label = label
    }
}

// TS: WritebackOptions（core.ts:47-52）
public struct WritebackOptions: Codable, Equatable, Sendable {
    public var createAlbums: Bool? // TS: createAlbums?
    public var addPrefix: Bool? // TS: addPrefix?
    public var markUngrouped: Bool? // TS: markUngrouped?
    public var writeIPTC: Bool? // TS: writeIPTC?

    public init(createAlbums: Bool? = nil, addPrefix: Bool? = nil, markUngrouped: Bool? = nil, writeIPTC: Bool? = nil) {
        self.createAlbums = createAlbums
        self.addPrefix = addPrefix
        self.markUngrouped = markUngrouped
        self.writeIPTC = writeIPTC
    }
}

// TS: WritebackPreview（core.ts:54-58）
public struct WritebackPreview: Codable, Equatable, Sendable {
    public var items: [WritebackItem]
    public var totalCount: Int
    public var affectedPhotos: Int
    /// P1-4：预览身份。写回时服务端复算，不一致拒绝写入。
    public var previewToken: String?

    public init(
        items: [WritebackItem],
        totalCount: Int,
        affectedPhotos: Int,
        previewToken: String? = nil
    ) {
        self.items = items
        self.totalCount = totalCount
        self.affectedPhotos = affectedPhotos
        self.previewToken = previewToken
    }
}

// TS: WritebackItem.preview.dirtyFields（core.ts 内联联合 'rating' | 'label' | 'keywords'）
public enum WritebackDirtyField: String, Codable, CaseIterable, Equatable, Sendable {
    case rating
    case label
    case keywords
}

// TS: WritebackItem.preview（core.ts:76-84 内联匿名对象）
public struct WritebackItemPreview: Codable, Equatable, Sendable {
    public var dirtyFields: [WritebackDirtyField]
    public var before: WritebackAttributes
    public var after: WritebackAttributes
    public var source: String
    public var sharedPhotoCount: Int
    public var externalChanged: Bool
    public var willCreate: Bool

    public init(dirtyFields: [WritebackDirtyField], before: WritebackAttributes, after: WritebackAttributes, source: String, sharedPhotoCount: Int, externalChanged: Bool, willCreate: Bool) {
        self.dirtyFields = dirtyFields
        self.before = before
        self.after = after
        self.source = source
        self.sharedPhotoCount = sharedPhotoCount
        self.externalChanged = externalChanged
        self.willCreate = willCreate
    }
}

// TS: WritebackItem（core.ts:60-84）
public struct WritebackItem: Codable, Equatable, Sendable {
    public var id: Int? // TS: id?
    public var photoId: String
    public var photoPath: String
    public var sessionId: String
    public var module: String
    public var keywords: [String]
    public var attributes: WritebackAttributes? // TS: attributes?
    public var xmpPath: String
    public var backupPath: String
    public var xmpStatus: String
    public var errorMessage: String
    public var attemptCount: Int
    public var lastAttemptAt: String
    public var preview: WritebackItemPreview? // TS: preview?

    public init(
        id: Int? = nil,
        photoId: String,
        photoPath: String,
        sessionId: String,
        module: String,
        keywords: [String],
        attributes: WritebackAttributes? = nil,
        xmpPath: String,
        backupPath: String,
        xmpStatus: String,
        errorMessage: String,
        attemptCount: Int,
        lastAttemptAt: String,
        preview: WritebackItemPreview? = nil
    ) {
        self.id = id
        self.photoId = photoId
        self.photoPath = photoPath
        self.sessionId = sessionId
        self.module = module
        self.keywords = keywords
        self.attributes = attributes
        self.xmpPath = xmpPath
        self.backupPath = backupPath
        self.xmpStatus = xmpStatus
        self.errorMessage = errorMessage
        self.attemptCount = attemptCount
        self.lastAttemptAt = lastAttemptAt
        self.preview = preview
    }
}

public struct WritebackKeywordReceipt: Codable, Equatable, Sendable {
    public var photoId: String
    public var xmpPath: String
    public var added: [String]
    public var removed: [String]
    public var revision: Int?

    public init(photoId: String, xmpPath: String, added: [String], removed: [String], revision: Int? = nil) {
        self.photoId = photoId
        self.xmpPath = xmpPath
        self.added = added
        self.removed = removed
        self.revision = revision
    }
}

// TS: WritebackResult（core.ts:85-93）
public struct WritebackResult: Codable, Equatable, Sendable {
    public var totalAffected: Int
    public var written: Int
    public var failed: Int
    public var skipped: Int
    public var errors: [String]
    public var failedItems: [WritebackItem]
    public var report: String
    /// Actual per-target delta from the committed write, when the writer can prove it.
    public var keywordReceipts: [WritebackKeywordReceipt]?

    public init(
        totalAffected: Int,
        written: Int,
        failed: Int,
        skipped: Int,
        errors: [String],
        failedItems: [WritebackItem],
        report: String,
        keywordReceipts: [WritebackKeywordReceipt]? = nil
    ) {
        self.totalAffected = totalAffected
        self.written = written
        self.failed = failed
        self.skipped = skipped
        self.errors = errors
        self.failedItems = failedItems
        self.report = report
        self.keywordReceipts = keywordReceipts
    }
}

// TS: CleanupResult（core.ts:95-98）
public struct CleanupResult: Codable, Equatable, Sendable {
    public var deletedCount: Int
    public var errors: [String]

    public init(deletedCount: Int, errors: [String]) {
        self.deletedCount = deletedCount
        self.errors = errors
    }
}

// TS: AddPhotoResult（core.ts:100-104）
public struct AddPhotoResult: Codable, Equatable, Sendable {
    public var added: Int
    public var skipped: Int
    public var total: Int
    public var failedFiles: [String]

    public init(added: Int, skipped: Int, total: Int, failedFiles: [String]) {
        self.added = added
        self.skipped = skipped
        self.total = total
        self.failedFiles = failedFiles
    }
}
