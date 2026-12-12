// desktop/native/gather-app/Sources/GatherUI/Library/LibraryViewModel.swift
import Foundation
import Observation
import GatherProtocol

/// 一次「重新关联存储卷」的结果。
///
/// fileCount = 服务端实际改写的文件数。0 是**有意义**的结果（新目录里没有匹配到
/// 文件），必须让用户看见，而不是静默刷新后当作成功。
struct LibraryRelinkOutcome: Equatable, Sendable {
    let oldRoot: String
    let newRoot: String
    let fileCount: Int
}

/// TS: Library/index.tsx 筛选表单状态（useState 组，字符串语义对齐
/// <option value>：'' = 未筛选）。
public struct LibraryFilterState: Equatable, Sendable {
    public var search = ""
    public var rating = ""
    public var label = ""
    public var status = ""
    public var keyword = ""
    public var directory = ""
    public var volume = ""
    public var person = ""
    /// Wave2 / task-14：场景标签 bucket 值（facet 维 `scene`；选择规则是
    /// `keyword_path starts_with "AI|场景|<value>"`，不是扁平 keyword contains）。
    public var scene = ""
    /// Wave4a / task-39（E3）：person facet 的**精确**桶值（persons.name）。
    /// 与自由文本 `person` 分开：文本走 contains（用户模糊搜），facet 必须走 eq，
    /// 否则点"张三"会把"张三丰"也带进网格（facet 数 ≠ 网格数）。
    public var personFacet = ""
    public var duplicates = ""
    public var recentDays = ""
    // P1 / C：facet 维（单值选择；空串 = 不限）
    public var camera = ""
    public var lens = ""
    public var iso = ""
    public var year = ""
    /// P1 / C：规则编辑器的高级条件（AND/OR + between/in）。空组 = 不参与筛选。
    public var rules = FilterGroup(logic: .and, conditions: [])

    public init() {}

    /// 四个自由文本字段，键路径仅创建一次。
    public static let debouncedFields: Set<WritableKeyPath<LibraryFilterState, String> & Sendable> =
        [\.search, \.keyword, \.directory, \.person]
}

/// TS: Library/index.tsx buildCriteria（Library.tsx:52-91）—— 逐字段映射为
/// FilterGroup（logic 'and'）。筛选值类型与 FilterEngine 契约对齐：
/// rating gte number / has_duplicates eq bool / keywords contains_any [String]。
public func buildLibraryCriteria(_ state: LibraryFilterState) -> FilterGroup {
    var conditions: [FilterCondition] = []

    func add(_ field: String, _ operator: FilterOperator, _ value: JSONValue) {
        conditions.append(.rule(FilterRule(field: field, operator: `operator`, value: value)))
    }

    let search = state.search.trimmingCharacters(in: .whitespaces)
    if !search.isEmpty {
        // P1 / C：多字段搜索——文件名 / 标题 / 说明 / 关键词任意命中即可。
        // 必须是 OR 子组：并进外层 AND 会要求"文件名也命中"，等于没扩。
        // title/description 经 FilterEngine 的 jsonFields 映射到 iptc_json。
        conditions.append(.group(FilterGroup(logic: .or, conditions: [
            .rule(FilterRule(field: "filename", operator: .contains, value: .string(search))),
            .rule(FilterRule(field: "title", operator: .contains, value: .string(search))),
            .rule(FilterRule(field: "description", operator: .contains, value: .string(search))),
            .rule(FilterRule(field: "headline", operator: .contains, value: .string(search))),
            .rule(FilterRule(field: "creator", operator: .containsAny, value: .array([.string(search)]))),
            .rule(FilterRule(field: "copyright", operator: .contains, value: .string(search))),
            .rule(FilterRule(field: "city", operator: .contains, value: .string(search))),
            .rule(FilterRule(field: "country", operator: .contains, value: .string(search))),
            .rule(FilterRule(field: "location", operator: .contains, value: .string(search))),
            .rule(FilterRule(field: "keywords", operator: .contains, value: .string(search))),
        ])))
    }
    if let rating = Int(state.rating) {
        add("rating", .gte, .number(Double(rating)))
    }
    if !state.label.isEmpty {
        add("label", .eq, .string(state.label))
    }
    if !state.status.isEmpty {
        // TS: online → status neq 'missing'；missing → status eq 'missing'。
        add("status", state.status == "online" ? .neq : .eq, .string("missing"))
    }
    let keyword = state.keyword.trimmingCharacters(in: .whitespaces)
    if !keyword.isEmpty {
        add("keywords", .containsAny, .array([.string(keyword)]))
    }
    let directory = state.directory.trimmingCharacters(in: .whitespaces)
    if !directory.isEmpty {
        add("directory", .startsWith, .string(directory))
    }
    if !state.volume.isEmpty {
        add("volume", .eq, .string(state.volume))
    }
    let personFacet = state.personFacet.trimmingCharacters(in: .whitespaces)
    let person = state.person.trimmingCharacters(in: .whitespaces)
    if !personFacet.isEmpty {
        // E3：facet 桶值是精确姓名 → eq；不能复用文本字段的 contains（LIKE 子串）。
        add("person", .eq, .string(personFacet))
    } else if !person.isEmpty {
        add("person", .contains, .string(person))
    }
    // Wave2 / task-14：scene facet 的选择必须等价于 FacetQuery.scene 的计数口径
    // （keyword_path 子树）；用 contains 会把 "beach" 误命中 "beach-wedding" 的兄弟节点。
    let scene = state.scene.trimmingCharacters(in: .whitespaces)
    if !scene.isEmpty {
        add(FilterFields.keywordPath, .startsWith,
            .string("\(SemanticKeywordPath.scene)|\(scene)"))
    }
    if !state.duplicates.isEmpty {
        add("has_duplicates", .eq, .bool(state.duplicates == "yes"))
    }
    // P1 / C：规则编辑器的高级条件（逻辑由 rules.logic 决定）。
    if !state.rules.conditions.isEmpty {
        conditions.append(.group(state.rules))
    }

    // P1 / C：facet 维 —— 与 FacetQuery 的维度与字段一一对应。
    let camera = state.camera.trimmingCharacters(in: .whitespaces)
    if !camera.isEmpty { add("camera_model", .eq, .string(camera)) }
    let lens = state.lens.trimmingCharacters(in: .whitespaces)
    if !lens.isEmpty { add("lens_model", .eq, .string(lens)) }
    if let iso = Int(state.iso) { add("iso", .eq, .number(Double(iso))) }
    let year = state.year.trimmingCharacters(in: .whitespaces)
    if !year.isEmpty { add("date_taken", .startsWith, .string(year)) }

    if let recentDays = Int(state.recentDays) {
        let since = Date().addingTimeInterval(-Double(recentDays) * 86_400).ISO8601Format()
        add("created_at", .gte, .string(since))
    }
    return FilterGroup(logic: .and, conditions: conditions)
}

/// 数据访问抽象：ViewModel 依赖协议，测试可注入 stub（错误态）或
/// GatherHost 的 async 数据适配器（临时 SQLite + typed API）。
/// Swift 6 迁移：协议继承 Sendable（Live 实现只持有不可变的各域 API），使
/// @MainActor ViewModel 可在 async 调用中安全地把 provider existential 送出。
/// WP4b：端口全面 async；同步核 / 同步端口 / SyncAPIPortBridge 已删除，
/// 生产实现移到 GatherHost。
public protocol LibraryDataProvider: Sendable {
    func listSessions() async throws -> [SessionData]
    /// TS: filterApi.photosGlobal → { photos, total }。
    /// async：分页大查询经 executeAsync 走后台线程（避免 @MainActor 主线程阻塞）。
    func globalPhotos(
        criteria: FilterGroup,
        sessionId: String?,
        limit: Int,
        offset: Int
    ) async throws -> (photos: [GlobalPhotoResult], total: Int)

    /// TS: albumApi.list / getPhotos / create / update / delete。
    /// 默认实现保留测试 stub 与最小第三方 provider 的兼容性；真实 provider
    /// 必须覆盖这些方法，避免 Library 页面静默丢失智能相册能力。
    func listAlbums() async throws -> [SmartAlbumData]
    func albumPhotos(
        albumId: String,
        limit: Int,
        offset: Int
    ) async throws -> (photos: [GlobalPhotoResult], total: Int)
    func createAlbum(name: String, criteria: FilterGroup) async throws -> SmartAlbumData
    func updateAlbum(albumId: String, criteria: FilterGroup) async throws
    /// 破坏性：confirmed 必须由视图的确认动作注入，**不设默认值**——
    /// 编译期强制每个调用点说明它拿到的是用户确认还是取消。
    func deleteAlbum(albumId: String, confirmed: Bool) async throws

    /// TS: assetApi.candidates / acceptCandidate / rejectCandidate / volumes / relinkRoot。
    func listAssetCandidates() async throws -> [AssetLinkCandidateData]
    /// 破坏性（合并/拆分会改变资产结构）：confirmed 同上。
    func updateAssetCandidate(candidateId: String, accept: Bool, confirmed: Bool) async throws
    func listAssetVolumes() async throws -> [AssetVolumeData]
    /// P1 / C：facet 计数（每维已排除自身条件）。sessionId == nil 表示全库。
    func facets(
        criteria: FilterGroup,
        sessionId: String?,
        dimensions: [String],
        limit: Int
    ) async throws -> [PhotoFacetGroup]
    /// 破坏性（改写该根下全部路径记录）：confirmed 同上。
    func relinkAssetRoot(oldRoot: String, newRoot: String, confirmed: Bool) async throws -> Int

    /// TS: metadataApi.orphans / resolveOrphan（B6b 起走 MetadataAPI）。
    func listMetadataOrphans() async throws -> [MetadataOrphan]
    /// .restore 会用备份覆盖照片文件（不可撤销）：只接收 Confirmed<T>，
    /// 确认来源由 UI 的确认弹窗决定（D-011）。
    func resolveMetadataOrphan(
        _ input: Confirmed<MetadataResolveOrphanInput>
    ) async throws -> [MetadataOrphan]
}

public extension LibraryDataProvider {
    func listAlbums() async throws -> [SmartAlbumData] { [] }

    func albumPhotos(
        albumId: String,
        limit: Int,
        offset: Int
    ) async throws -> (photos: [GlobalPhotoResult], total: Int) {
        ([], 0)
    }

    func createAlbum(name: String, criteria: FilterGroup) async throws -> SmartAlbumData {
        throw APIError.failed("ALBUM_NOT_SUPPORTED")
    }

    func updateAlbum(albumId: String, criteria: FilterGroup) async throws {
        throw APIError.failed("ALBUM_NOT_SUPPORTED")
    }

    func deleteAlbum(albumId: String, confirmed: Bool) async throws {
        throw APIError.failed("ALBUM_NOT_SUPPORTED")
    }

    func listAssetCandidates() async throws -> [AssetLinkCandidateData] { [] }

    func updateAssetCandidate(candidateId: String, accept: Bool, confirmed: Bool) async throws {
        throw APIError.failed("ASSET_LINK_NOT_SUPPORTED")
    }

    func listAssetVolumes() async throws -> [AssetVolumeData] { [] }

    /// P1 / C：stub 默认无 facet（面板隐藏）。
    func facets(
        criteria: FilterGroup,
        sessionId: String?,
        dimensions: [String],
        limit: Int
    ) async throws -> [PhotoFacetGroup] { [] }

    func relinkAssetRoot(oldRoot: String, newRoot: String, confirmed: Bool) async throws -> Int {
        throw APIError.failed("ASSET_RELINK_NOT_SUPPORTED")
    }

    func listMetadataOrphans() async throws -> [MetadataOrphan] { [] }

    func resolveMetadataOrphan(
        _ input: Confirmed<MetadataResolveOrphanInput>
    ) async throws -> [MetadataOrphan] {
        throw APIError.failed("METADATA_ORPHAN_NOT_SUPPORTED")
    }
}

/// 真实实现已移到 GatherHost：UI 只保留 async 数据端口，
/// 不再 import 任何 Live API 实现，也不再有同步核/同步端口。
///
/// 全局图库视图模型：跨工作区照片浏览（filter.photos_global 分页 + 防抖）。
@MainActor
@Observable
public final class LibraryViewModel {
    /// TS: PAGE_SIZE = 60。
    public static let pageSize = 60

    let provider: LibraryDataProvider
    let debounceDelay: Duration
    @ObservationIgnored var debounceTask: Task<Void, Never>?
    @ObservationIgnored var fetchTask: Task<Void, Never>?
    @ObservationIgnored var eventRefreshTask: Task<Void, Never>?
    @ObservationIgnored var latestRequestID = 0
    // 全量加载、事件刷新和单项写回可以重叠。每个列表只接受其最新读取。
    @ObservationIgnored var supportReads: [PartialKeyPath<LibraryViewModel>: UUID] = [:]
    @ObservationIgnored var needsInitialSupport = true
    var pendingPage: Int?
    @ObservationIgnored var committed = LibraryFilterState()
    // 分页与分面共用查询快照，避免「最近 N 天」的时间边界随翻页漂移。
    @ObservationIgnored var committedCriteria = FilterGroup(logic: .and, conditions: [])
    @ObservationIgnored var committedSessionID: String?

    var facets: [PhotoFacetGroup] = []
    static let facetLimit = 40
    /// 照片查询成功后才启动分面，翻页复用计数；切换范围立即废弃旧响应。
    var facetRevision: Int?

    func refreshFacets() async {
        guard let revision = facetRevision, !Task.isCancelled else { return }
        do {
            let next = try await provider.facets(
                criteria: committedCriteria, sessionId: committedSessionID,
                dimensions: ["camera", "lens", "iso", "year", "label", "scene", "person"],
                limit: Self.facetLimit
            )
            guard facetRevision == revision, !Task.isCancelled else { return }
            facets = next
        } catch {
            guard facetRevision == revision, !Task.isCancelled else { return }
            facets = []
            actionError = CommandError(error)
        }
    }

    public internal(set) var phase: LoadPhase = .loading
    public internal(set) var sessions: [SessionData] = []
    public internal(set) var photos: [GlobalPhotoResult] = []
    public internal(set) var total = 0
    public internal(set) var page = 0
    public var isFetching: Bool { pendingPage != nil }
    public internal(set) var actionError: CommandError?
    public internal(set) var albums: [SmartAlbumData] = []
    public internal(set) var assetCandidates: [AssetLinkCandidateData] = []
    public internal(set) var metadataOrphans: [MetadataOrphan] = []
    public internal(set) var assetVolumes: [AssetVolumeData] = []
    public internal(set) var isSupportBusy = false
    /// 最近一次「重新关联存储卷」的结果（nil = 没有可展示的结果）。
    ///
    /// 只存语义（新旧根 + 实际改写的文件数），文案在渲染期按语言解析：
    /// 与 actionError 同一纪律，VM 不持有本地化字符串。
    var lastRelink: LibraryRelinkOutcome?
    /// 筛选表单（视图双向绑定；字段变更须经 onFilterChanged 提交）。
    public var filter = LibraryFilterState()
    /// 选中工作区（'' = 全部工作区，对齐 TS sessionFilter）。
    public var sessionFilter = ""
    /// 选中智能相册；nil 表示全部照片（TS selectedAlbum）。
    public internal(set) var selectedAlbumId: String?

    /// debounceDelay 测试可注入（默认 300ms，对齐 TS useDebouncedValue）。
    public init(provider: LibraryDataProvider, debounceDelay: Duration = .milliseconds(300)) {
        self.provider = provider
        self.debounceDelay = debounceDelay
    }
}
