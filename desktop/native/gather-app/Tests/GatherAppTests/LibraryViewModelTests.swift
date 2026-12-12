// desktop/native/gather-app/Tests/GatherAppTests/LibraryViewModelTests.swift
// Phase 3.2 Library 视图模型行为测试。
// 覆盖：buildCriteria 映射对账（TS Library.tsx:52-91）、分页（offset 语义/
// 页码边界）、筛选防抖（300ms 注入缩短）、查询条件变更页码归零、
// 错误态（stub 注入）；集成用例用真实临时 SQLite + 路由直连。

import Foundation
import Testing
@testable import GatherUI
@testable import GatherHost
@testable import GatherProtocol
@testable import GatherPersistence
@testable import GatherAnalysis
@testable import GatherApplication
import GatherTestSupport

// MARK: - Stub（错误态与调用记录）

/// 端口均为异步调用，替身与测试同在主线程，只有显式闸门会暂停响应。
@MainActor
private final class StubLibraryProvider: LibraryDataProvider {
    var sessions: [SessionData] = []
    var photos: [GlobalPhotoResult] = []
    var total = 0
    var photosError: String?
    var photosThrownError: Error?
    var albums: [SmartAlbumData] = []
    var deleteAlbumError: String?
    var listAlbumsError: String?
    var listCandidatesError: String?
    var listVolumesError: String?
    var orphans: [MetadataOrphan] = []
    var sessionsGate: AsyncGate?
    var nextPageGate: AsyncGate?
    var nextFacetGate: AsyncGate?
    var nextAlbumsGate: AsyncGate?
    var nextOrphanGate: AsyncGate?
    private(set) var fetchCalls: [(criteria: FilterGroup, sessionId: String?, limit: Int, offset: Int)] = []
    private(set) var facetCalls: [(criteria: FilterGroup, sessionId: String?)] = []
    private(set) var albumCalls = 0
    private(set) var destructiveCalls: [(command: String, confirmed: Bool)] = []
    private(set) var orphanCalls = 0
    private(set) var volumeCalls = 0
    private(set) var metadataInputs: [Confirmed<MetadataResolveOrphanInput>] = []

    func createAlbum(name: String, criteria: FilterGroup) async throws -> SmartAlbumData {
        let album = SmartAlbumData(
            id: name, schemaVersion: 1, name: name, description: "", filterCriteria: criteria,
            sortBy: "filename", sortOrder: "asc", icon: "", createdAt: "", updatedAt: "")
        albums.append(album)
        return album
    }

    func updateAlbum(albumId: String, criteria: FilterGroup) async throws {
        if let index = albums.firstIndex(where: { $0.id == albumId }) {
            albums[index].filterCriteria = criteria
        }
    }

    func deleteAlbum(albumId: String, confirmed: Bool) async throws {
        destructiveCalls.append(("album.delete", confirmed))
        if let deleteAlbumError {
            throw NSError(domain: "stub", code: 3, userInfo: [NSLocalizedDescriptionKey: deleteAlbumError])
        }
        if confirmed { albums.removeAll { $0.id == albumId } }
    }

    func listAssetCandidates() async throws -> [AssetLinkCandidateData] {
        if let listCandidatesError {
            throw NSError(domain: "stub", code: 4, userInfo: [NSLocalizedDescriptionKey: listCandidatesError])
        }
        return []
    }

    func updateAssetCandidate(candidateId: String, accept: Bool, confirmed: Bool) async throws {
        destructiveCalls.append((accept ? "assets.accept_candidate" : "assets.reject_candidate", confirmed))
    }

    func relinkAssetRoot(oldRoot: String, newRoot: String, confirmed: Bool) async throws -> Int {
        destructiveCalls.append(("assets.relink_root", confirmed))
        return 0
    }

    func listMetadataOrphans() async throws -> [MetadataOrphan] {
        orphanCalls += 1
        let snapshot = orphans
        let gate = nextOrphanGate
        nextOrphanGate = nil
        await gate?.wait()
        return snapshot
    }

    func listAssetVolumes() async throws -> [AssetVolumeData] {
        volumeCalls += 1
        if let listVolumesError {
            throw NSError(domain: "stub", code: 5, userInfo: [NSLocalizedDescriptionKey: listVolumesError])
        }
        return []
    }

    func resolveMetadataOrphan(
        _ input: Confirmed<MetadataResolveOrphanInput>
    ) async throws -> [MetadataOrphan] {
        metadataInputs.append(input)
        destructiveCalls.append(("metadata.resolve_orphan." + input.value.action.rawValue, true))
        return []
    }

    func listSessions() async throws -> [SessionData] {
        let snapshot = sessions
        let gate = sessionsGate
        sessionsGate = nil
        await gate?.wait()
        return snapshot
    }

    func globalPhotos(
        criteria: FilterGroup, sessionId: String?, limit: Int, offset: Int
    ) async throws -> (photos: [GlobalPhotoResult], total: Int) {
        if let photosThrownError { throw photosThrownError }
        if let photosError {
            throw NSError(domain: "stub", code: 1, userInfo: [NSLocalizedDescriptionKey: photosError])
        }
        fetchCalls.append((criteria, sessionId, limit, offset))
        let snapshot = (photos, total)
        let gate = nextPageGate
        nextPageGate = nil
        await gate?.wait()
        return snapshot
    }

    func albumPhotos(
        albumId: String, limit: Int, offset: Int
    ) async throws -> (photos: [GlobalPhotoResult], total: Int) {
        albumCalls += 1
        return (photos, total)
    }

    func facets(
        criteria: FilterGroup, sessionId: String?, dimensions: [String], limit: Int
    ) async throws -> [PhotoFacetGroup] {
        facetCalls.append((criteria, sessionId))
        let gate = nextFacetGate
        nextFacetGate = nil
        await gate?.wait()
        return [PhotoFacetGroup(dimension: "camera", buckets: [])]
    }

    func listAlbums() async throws -> [SmartAlbumData] {
        let snapshot = albums
        let failure = listAlbumsError
        let gate = nextAlbumsGate
        nextAlbumsGate = nil
        await gate?.wait()
        if let failure {
            throw NSError(domain: "stub", code: 2, userInfo: [NSLocalizedDescriptionKey: failure])
        }
        return snapshot
    }

    static func session(
        _ id: String, name: String = "工作区", sourcePath: String = ""
    ) -> SessionData {
        SessionData(
            id: id, name: name, status: .photosLoaded, photoCount: 3,
            analysisStatus: .idle, writebackStatus: .idle, importSource: "folder",
            sourcePath: sourcePath, failedWritebackCount: 0, truncatedImport: false,
            createdAt: "2026-01-01T00:00:00.000Z", updatedAt: "2026-01-01T00:00:00.000Z"
        )
    }

    static func photo(_ id: String, sessionId: String = "s1") -> GlobalPhotoResult {
        GlobalPhotoResult(
            photoId: id, assetId: id, sessionId: sessionId, sessionName: "工作区",
            sessionIds: [sessionId], sessionNames: ["工作区"], filename: "\(id).jpg",
            filepath: "/tmp/\(id).jpg", status: "online", rating: 0, label: "", keywords: []
        )
    }
}

/// NotificationCenter 观察盒：addObserver 回调闭包是 @Sendable、可能在任意线程执行，
/// Swift 6 禁止闭包直接改捕获的可变 var（#SendableClosureCaptures）。用 NSLock 保护
/// 记录值，append 与读取都走同一把锁；断言语义与原「局部 var」写法一致。
private final class NotificationRecorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    func append(_ value: Value) {
        lock.withLock { storage.append(value) }
    }

    var values: [Value] {
        lock.withLock { storage }
    }

    var count: Int {
        lock.withLock { storage.count }
    }
}

/// 以 zh-CN 解析分页区间文案：文案已延迟到渲染期（VM 只存 key + 参数），
/// 解析语言显式给定，不再依赖进程级 appLanguage。
@MainActor
private func chineseRangeText(_ viewModel: LibraryViewModel) -> String {
    L10n(language: .zhCN).resolve(viewModel.rangeText)
}

@MainActor
private func makeStubVM(delay: Duration = .zero) -> (LibraryViewModel, StubLibraryProvider) {
    let stub = StubLibraryProvider()
    return (LibraryViewModel(provider: stub, debounceDelay: delay), stub)
}

// MARK: - 真实服务集成（临时 SQLite + 路由直连）

private func makeLiveProvider() throws -> (LiveLibraryDataProvider, DBConnection) {
    let db = try makeTestDB()
    let services = AppServices.live(composition: AppComposition.make(db: db))
    return (LiveLibraryDataProvider(
        session: services.session,
        photo: services.photo,
        asset: services.asset,
        album: services.album,
        metadata: services.metadata
    ), db)
}

/// 照片 + 元数据缓存行（Library 过滤/排序依赖 cache 行）。
private func insertPhoto(
    _ db: DBConnection,
    id: String,
    sessionId: String,
    // V1 photos.status 只允许 pending/ready/removed/missing；Library 的
    // "online" 是过滤器语义（status != missing），落库用 ready。
    status: String = "ready",
    rating: Int = 0,
    label: String = "",
    keywords: String = "[]"
) throws {
    try insertPhotoRow(
        db, id: id, sessionId: sessionId, status: status,
        metadata: (rating: rating, label: label, keywords: keywords))
}

// MARK: - 用例

@MainActor
// .serialized：本套件里有多个用例会写库并广播领域变更（NotificationCenter 是
// 进程级总线），并行执行时别的用例发出的 .library/.metadata 会串进观察者的
// 数组里 —— 广播断言必须在无并发发布的条件下做。
@Suite("LibraryViewModel", .serialized)
struct LibraryViewModelTests {
    // ── buildCriteria 映射对账（TS Library.tsx buildCriteria 逐条件）──

    @Test func buildCriteriaMapsEveryField() {
        var state = LibraryFilterState()
        state.search = "  DSC_001  "
        state.rating = "4"
        state.label = "Red"
        state.status = "online"
        state.keyword = " 旅行 "
        state.directory = "/Volumes/Photo"
        state.volume = "vol:1"
        state.person = "小明"
        state.duplicates = "yes"
        state.recentDays = "7"

        let criteria = buildLibraryCriteria(state)
        #expect(criteria.logic == .and)
        #expect(criteria.conditions.count == 10)
        // P1 / C：搜索是 OR 子组。查找顺序必须"先顶层再嵌套"，
        // 否则会先撞上搜索组里的同名 keywords 规则（语义不同：containsAny 搜词）。
        func findRule(_ field: String, in conditions: [FilterCondition]) -> FilterRule? {
            for condition in conditions {
                if case .rule(let rule) = condition, rule.field == field { return rule }
            }
            for condition in conditions {
                if case .group(let group) = condition, let hit = findRule(field, in: group.conditions) {
                    return hit
                }
            }
            return nil
        }
        func rule(_ field: String) -> FilterRule? {
            findRule(field, in: criteria.conditions)
        }
        // 自由文本 trim 后入条件。
        #expect(rule("filename")?.operator == .contains)
        #expect(rule("filename")?.value == .string("DSC_001"))
        #expect(rule("rating")?.operator == .gte)
        #expect(rule("rating")?.value == .number(4))
        #expect(rule("label")?.value == .string("Red"))
        // online → status neq 'missing'；missing → eq。
        #expect(rule("status")?.operator == .neq)
        #expect(rule("status")?.value == .string("missing"))
        // keywords → contains_any [keyword]。
        #expect(rule("keywords")?.operator == .containsAny)
        #expect(rule("keywords")?.value == .array([.string("旅行")]))
        #expect(rule("directory")?.operator == .startsWith)
        #expect(rule("directory")?.value == .string("/Volumes/Photo"))
        #expect(rule("volume")?.value == .string("vol:1"))
        #expect(rule("person")?.operator == .contains)
        #expect(rule("person")?.value == .string("小明"))
        // duplicates yes → has_duplicates eq true。
        #expect(rule("has_duplicates")?.operator == .eq)
        #expect(rule("has_duplicates")?.value == .bool(true))
        // recentDays → created_at gte ISO8601（毫秒精度）。
        let since = rule("created_at")
        #expect(since?.operator == .gte)
        if case .string(let iso)? = since?.value {
            #expect(ISO8601DateFormatter().date(from: iso) != nil)
        } else {
            Issue.record("created_at 值应为 ISO 字符串")
        }
    }

    @Test func buildCriteriaSkipsEmptyFields() {
        let criteria = buildLibraryCriteria(LibraryFilterState())
        #expect(criteria.conditions.isEmpty)
        var state = LibraryFilterState()
        state.status = "missing"
        state.duplicates = "no"
        let criteria2 = buildLibraryCriteria(state)
        let rules = criteria2.conditions.compactMap { condition -> FilterRule? in
            if case .rule(let rule) = condition { return rule }
            return nil
        }
        // missing → status eq 'missing'；duplicates no → has_duplicates eq false。
        #expect(rules.first { $0.field == "status" }?.operator == .eq)
        #expect(rules.first { $0.field == "has_duplicates" }?.value == .bool(false))
    }

    // ── 加载与分页 ──

    @Test func loadFetchesSessionsAndFirstPage() async {
        let (viewModel, stub) = makeStubVM()
        stub.sessions = [StubLibraryProvider.session("s1"), StubLibraryProvider.session("s2")]
        stub.photos = [StubLibraryProvider.photo("p1"), StubLibraryProvider.photo("p2")]
        stub.total = 2

        await viewModel.load()

        #expect(viewModel.phase == .loaded)
        #expect(viewModel.sessions.count == 2)
        #expect(viewModel.photos.count == 2)
        #expect(viewModel.total == 2)
        // 首页 offset 0、limit PAGE_SIZE。
        #expect(stub.fetchCalls.count == 1)
        #expect(stub.fetchCalls[0].limit == LibraryViewModel.pageSize)
        #expect(stub.fetchCalls[0].offset == 0)
        #expect(stub.fetchCalls[0].sessionId == nil)
        #expect(viewModel.hasNextPage == false)
        #expect(chineseRangeText(viewModel) == "第 1–2 张")
    }

    // 分页：total 驱动页码边界与 offset 语义（TS prevPage/nextPage）。
    @Test func paginationAdvancesOffsetAndClamps() async {
        let (viewModel, stub) = makeStubVM()
        stub.total = 250
        stub.photos = Array(0..<LibraryViewModel.pageSize).map { StubLibraryProvider.photo("p\($0)") }

        await viewModel.load()
        #expect(viewModel.hasNextPage == true)
        #expect(chineseRangeText(viewModel) == "第 1–60 张")

        viewModel.nextPage()
        await viewModel.fetchTask?.value
        #expect(viewModel.page == 1)
        #expect(stub.fetchCalls.last?.offset == LibraryViewModel.pageSize)

        viewModel.nextPage()
        await viewModel.fetchTask?.value
        #expect(viewModel.page == 2)
        #expect(stub.fetchCalls.last?.offset == 2 * LibraryViewModel.pageSize)

        viewModel.nextPage()
        // 第 3 页 (offset 180 < 250) 允许。
        await viewModel.fetchTask?.value
        #expect(viewModel.page == 3)
        viewModel.nextPage()
        // 第 4 页 (offset 240)：TS 按钮禁用条件 (page+1)*PAGE >= total
        // → (3+1)*60=240 < 250 仍可进入；第 5 页 (300 >= 250) 才禁。
        await viewModel.fetchTask?.value
        #expect(viewModel.page == 4)
        viewModel.nextPage()
        // goToPage 的边界守卫是同步早退（不派发取数 Task）：page 不变可立即断言。
        #expect(viewModel.page == 4, "超出 total 的页码不应前进")

        viewModel.prevPage()
        await viewModel.fetchTask?.value
        #expect(viewModel.page == 3)
    }

    // ── 筛选提交与防抖 ──

    // 非防抖字段（rating/label/status/volume/duplicates/recentDays）立即提交。
    @Test func nonDebouncedFilterCommitsImmediately() async {
        let (viewModel, stub) = makeStubVM()
        stub.total = 10
        stub.photos = [StubLibraryProvider.photo("p1")]
        await viewModel.load()

        viewModel.filter.rating = "4"
        viewModel.onFilterChanged()
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.count == 2)
        let call = stub.fetchCalls[1]
        let rules = call.criteria.conditions.compactMap { condition -> FilterRule? in
            if case .rule(let rule) = condition { return rule }
            return nil
        }
        #expect(rules.first { $0.field == "rating" }?.value == .number(4))
        #expect(viewModel.page == 0)
    }

    // 防抖字段（search/keyword/directory/person）延迟 300ms（注入 5ms）后提交。
    @Test func debouncedFilterCommitsAfterDelay() async {
        let (viewModel, stub) = makeStubVM(delay: .milliseconds(5))
        stub.total = 10
        stub.photos = [StubLibraryProvider.photo("p1")]
        await viewModel.load()

        viewModel.filter.search = "DSC"
        viewModel.onFilterChanged()
        // 防抖窗口内不应提交：防抖 Task 与测试同在 MainActor，测试不挂起它就
        // 绝无机会运行 —— 立即断言是确定性的，不需要「睡 2ms 抢窗口」。
        #expect(stub.fetchCalls.count == 1)
        // 窗口过后只提交最后一次输入。
        viewModel.filter.search = "DSC_00"
        viewModel.onFilterChanged()
        await viewModel.debounceTask?.value
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.count == 2)
        let call = stub.fetchCalls[1]
        func findRule(_ field: String, in conditions: [FilterCondition]) -> FilterRule? {
            for condition in conditions {
                switch condition {
                case .rule(let rule):
                    if rule.field == field { return rule }
                case .group(let group):
                    if let hit = findRule(field, in: group.conditions) { return hit }
                }
            }
            return nil
        }
        #expect(findRule("filename", in: call.criteria.conditions)?.value == .string("DSC_00"))
    }

    // 查询条件变更 → 页码归零（TS useEffect setPage(0)）。
    @Test func criteriaChangeResetsPageToZero() async {
        let (viewModel, stub) = makeStubVM()
        stub.total = 250
        stub.photos = Array(0..<LibraryViewModel.pageSize).map { StubLibraryProvider.photo("p\($0)") }
        await viewModel.load()

        viewModel.nextPage()
        await viewModel.fetchTask?.value
        #expect(viewModel.page == 1)

        viewModel.filter.label = "Red"
        viewModel.onFilterChanged()
        // commitFilter 同步归零页码；再等新首页取数落定校验 offset。
        #expect(viewModel.page == 0)
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.last?.offset == 0)
    }

    // 会话筛选：sessionFilter 生效（传 sessionId 且页码归零）。
    @Test func sessionFilterScopesQuery() async {
        let (viewModel, stub) = makeStubVM()
        stub.total = 30
        stub.photos = [StubLibraryProvider.photo("p1")]
        await viewModel.load()

        viewModel.sessionFilter = "s2"
        viewModel.onSessionFilterChanged()
        #expect(viewModel.page == 0)
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.last?.sessionId == "s2")
    }

    // 清除筛选：字段归零并提交。
    @Test func clearFiltersResetsAllFields() async {
        let (viewModel, stub) = makeStubVM()
        stub.total = 30
        stub.photos = [StubLibraryProvider.photo("p1")]
        await viewModel.load()

        viewModel.filter.search = "x"
        viewModel.filter.rating = "5"
        viewModel.filter.duplicates = "yes"
        viewModel.sessionFilter = "s1"
        viewModel.onFilterChanged()
        // activeFilterCount/advancedFilterCount 读草稿态：无需等提交即成立。
        #expect(viewModel.activeFilterCount == 3)
        #expect(viewModel.advancedFilterCount == 1)
        // search 是防抖字段：等它提交，拿到「会话筛选已进入查询」的基线。
        await viewModel.debounceTask?.value
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.count == 2)
        #expect(stub.fetchCalls.last?.sessionId == "s1", "会话筛选必须并入查询")

        viewModel.clearFilters()
        #expect(viewModel.activeFilterCount == 0)
        #expect(viewModel.filter == LibraryFilterState())
        #expect(viewModel.sessionFilter == "")
        // 清除筛选必须真的重新取数一次（而不是沿用上一条结果）。
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.count == 3)
        #expect(stub.fetchCalls.last?.sessionId == nil)
    }

    @Test func firstPageIsUsableBeforeSupportArrives() async throws {
        let (vm, stub) = makeStubVM()
        let gate = AsyncGate()
        stub.sessionsGate = gate
        defer { gate.release() }
        stub.total = 120
        stub.photos = [StubLibraryProvider.photo("first")]
        let loading = Task { await vm.load() }
        try #require(await waitUntilAsync(interval: 0.001) { gate.waitingCount == 1 })
        #expect(vm.phase == .loaded)
        #expect(vm.photos.first?.photoId == "first")
        vm.nextPage()
        await vm.fetchTask?.value
        gate.release()
        await loading.value
        #expect(vm.page == 1)
        #expect(stub.fetchCalls.map(\.offset) == [0, 60])
    }

    @Test func olderLoadCannotReplaceSessionsOrRestartSupportQueries() async throws {
        let (vm, stub) = makeStubVM()
        let gate = AsyncGate()
        stub.sessionsGate = gate
        defer { gate.release() }
        stub.sessions = [StubLibraryProvider.session("old")]
        let old = Task { await vm.load() }
        try #require(await waitUntilAsync(interval: 0.001) { gate.waitingCount == 1 })
        stub.sessions = [StubLibraryProvider.session("new")]
        await vm.load()
        gate.release()
        await old.value
        #expect(vm.sessions.map(\.id) == ["new"])
        #expect(stub.orphanCalls == 1)
        #expect(stub.volumeCalls == 1)
    }

    @Test func cancelledInitialLoadResumesOnlySupportOnReturn() async throws {
        let (vm, stub) = makeStubVM()
        let gate = AsyncGate()
        stub.sessionsGate = gate
        defer { gate.release() }
        stub.sessions = [StubLibraryProvider.session("s")]
        let loading = Task { await vm.loadIfNeeded() }
        try #require(await waitUntilAsync(interval: 0.001) { gate.waitingCount == 1 })
        loading.cancel()
        gate.release()
        await loading.value
        #expect(vm.sessions.isEmpty)
        #expect(stub.orphanCalls == 0)
        await vm.loadIfNeeded()
        await vm.loadIfNeeded()
        #expect(vm.sessions.map(\.id) == ["s"])
        #expect(stub.fetchCalls.count == 1)
        #expect(stub.orphanCalls == 1)
    }

    @Test func lateOrphanReadCannotUndoResolutionOrBlockVolumes() async throws {
        let (vm, stub) = makeStubVM()
        let orphan = b6bOrphan()
        stub.orphans = [orphan]
        let gate = AsyncGate()
        stub.nextOrphanGate = gate
        defer { gate.release() }
        let old = Task { await vm.reloadSupport() }
        try #require(await waitUntilAsync(interval: 0.001) { gate.waitingCount == 1 })
        await vm.resolveOrphan(orphan, action: .keep, confirmed: true)
        gate.release()
        await old.value
        #expect(stub.metadataInputs.count == 1)
        #expect(vm.metadataOrphans.isEmpty)
        #expect(stub.volumeCalls == 1)
    }

    @Test func obsoleteSupportFailureDoesNotShowOrStartMoreRequests() async throws {
        let (vm, stub) = makeStubVM()
        let gate = AsyncGate()
        defer { gate.release() }
        stub.nextAlbumsGate = gate
        stub.listAlbumsError = "OBSOLETE"
        let old = Task { await vm.reloadSupport() }
        try #require(await waitUntilAsync(interval: 0.001) { gate.waitingCount == 1 })
        stub.listAlbumsError = nil
        await vm.reloadSupport()
        gate.release()
        await old.value
        #expect(vm.actionError == nil)
        #expect(stub.orphanCalls == 1)
        #expect(stub.volumeCalls == 1)
    }

    @Test func changingScopeClearsOldResultsEvenOnFailure() async {
        let (vm, stub) = makeStubVM()
        stub.photos = [StubLibraryProvider.photo("old")]
        stub.total = 120
        await vm.load()
        await vm.refreshFacets()
        #expect(!vm.facets.isEmpty)
        stub.photosError = "NEW_SCOPE_FAILED"
        vm.sessionFilter = "new"
        vm.onSessionFilterChanged()
        #expect(vm.photos.isEmpty && vm.total == 0 && vm.facets.isEmpty)
        await vm.fetchTask?.value
        #expect(vm.phase.error?.diagnostic == "NEW_SCOPE_FAILED")
        #expect(!vm.hasNextPage)
    }

    @Test func immediateChangesCommitPendingTextOnce() async {
        let (vm, stub) = makeStubVM(delay: .seconds(60))
        defer { vm.debounceTask?.cancel() }
        vm.filter.search = "DSC"
        vm.onFilterChanged()
        let text = vm.debounceTask
        vm.filter.rating = "4"
        vm.onFilterChanged()
        #expect(text?.isCancelled == true)
        #expect(vm.debounceTask == nil)
        await vm.fetchTask?.value
        #expect(stub.fetchCalls.count == 1)
        #expect(stub.fetchCalls.last?.criteria == buildLibraryCriteria(vm.filter))

        vm.selectAlbum("saved")
        await vm.fetchTask?.value
        vm.filter.keyword = "海边"
        vm.onFilterChanged()
        vm.selectAlbum(nil)
        #expect(vm.debounceTask == nil)
        await vm.fetchTask?.value
        #expect(stub.fetchCalls.count == 2)
        #expect(stub.fetchCalls.last?.criteria == buildLibraryCriteria(vm.filter))
    }

    @Test func supersededPageNeverStartsAndEquivalentFiltersDoNotRefetch() async {
        let (vm, stub) = makeStubVM()
        stub.total = 120
        await vm.load()
        vm.nextPage()
        let queued = vm.fetchTask
        vm.filter.rating = "4"
        vm.onFilterChanged()
        vm.nextPage() // 新筛选尚无 total，不能用旧结果切页。
        await queued?.value
        await vm.fetchTask?.value
        vm.onFilterChanged()
        vm.filter.search = "   "
        vm.onFilterChanged()
        await vm.debounceTask?.value
        await vm.fetchTask?.value
        #expect(stub.fetchCalls.map(\.offset) == [0, 0])
        #expect(vm.page == 0)
        #expect(!vm.isFetching)
    }

    @Test func eventRefreshKeepsPendingPageAndRejectsLateResults() async throws {
        let (vm, stub) = makeStubVM()
        stub.total = 121
        stub.photos = [StubLibraryProvider.photo("old")]
        await vm.load()
        let gate = AsyncGate()
        stub.nextPageGate = gate
        defer { gate.release() }
        vm.nextPage()
        let old = vm.fetchTask
        try #require(await waitUntilAsync(interval: 0.001) { gate.waitingCount == 1 })
        vm.nextPage()
        #expect(vm.fetchTask == old)
        stub.photos = [StubLibraryProvider.photo("new")]
        await vm.refreshOnEvent()
        gate.release()
        await old?.value
        #expect(vm.page == 1)
        #expect(stub.fetchCalls.map(\.offset) == [0, 60, 60])
        #expect(vm.photos.map(\.photoId) == ["new"])
        #expect(!vm.isFetching)
    }

    @Test func shrinkingResultSetMovesToLastValidPage() async {
        let (vm, stub) = makeStubVM()
        stub.total = 121
        await vm.load()
        vm.goToPage(2)
        await vm.fetchTask?.value
        stub.total = 120
        await vm.refreshOnEvent()
        #expect(stub.fetchCalls.map(\.offset) == [0, 120, 120, 60])
        #expect(vm.page == 1)
        stub.total = 0
        await vm.refreshOnEvent()
        #expect(vm.page == 0)
        #expect(stub.fetchCalls.count == 5)
    }

    @Test func facetsUseCommittedQueryAndIgnoreAlbumAndLateResponses() async throws {
        let (vm, stub) = makeStubVM()
        vm.filter.recentDays = "7"
        vm.sessionFilter = "s1"
        vm.onSessionFilterChanged()
        await vm.fetchTask?.value
        let gate = AsyncGate()
        stub.nextFacetGate = gate
        defer { gate.release() }
        let pending = Task { await vm.refreshFacets() }
        try #require(await waitUntilAsync(interval: 0.001) { gate.waitingCount == 1 })
        #expect(stub.facetCalls.first?.criteria == stub.fetchCalls.first?.criteria)
        #expect(stub.facetCalls.first?.sessionId == "s1")

        vm.selectAlbum("a")
        await vm.fetchTask?.value
        vm.filter.rating = "5"
        vm.onFilterChanged()
        await vm.fetchTask?.value
        await vm.refreshFacets()
        gate.release()
        await pending.value
        #expect(stub.facetCalls.count == 1)
        #expect(stub.albumCalls == 1)
        #expect(vm.facets.isEmpty)
        vm.sessionFilter = "s2"
        vm.onSessionFilterChanged(folderRoot: nil)
        await vm.fetchTask?.value
        #expect(vm.selectedAlbumId == nil)
        #expect(stub.fetchCalls.last?.sessionId == "s2")
        #expect(stub.fetchCalls.last?.criteria == vm.committedCriteria)
    }

    @Test func emptyScopedResultsCanAlwaysBeCleared() async {
        let (vm, stub) = makeStubVM()
        await vm.load()
        #expect(!vm.hasActiveFilters)
        vm.sessionFilter = "s"
        #expect(vm.hasActiveFilters)
        vm.sessionFilter = ""
        vm.filter.scene = "海滩"
        #expect(vm.hasActiveFilters)
        vm.filter.scene = ""
        vm.filter.personFacet = "张三"
        #expect(vm.hasActiveFilters)
        vm.onFilterChanged()
        await vm.fetchTask?.value
        vm.filter.person = "张"
        vm.onFilterChanged()
        await vm.debounceTask?.value
        await vm.fetchTask?.value
        #expect(vm.filter.personFacet.isEmpty)
        #expect(stub.fetchCalls.last?.criteria == buildLibraryCriteria(vm.filter))
        vm.clearFilters()
        await vm.fetchTask?.value
        vm.selectAlbum("empty")
        await vm.fetchTask?.value
        #expect(vm.hasActiveFilters)
        let before = stub.fetchCalls.count
        vm.clearFilters()
        await vm.fetchTask?.value
        #expect(!vm.hasActiveFilters)
        #expect(stub.fetchCalls.count == before + 1)
    }

    @Test func successfulFilterRecoversFromFirstPageFailure() async {
        let (vm, stub) = makeStubVM()
        stub.photosError = "FIRST_FAILED"
        await vm.load()
        #expect(vm.phase.error != nil)
        stub.photosError = nil
        stub.photos = [StubLibraryProvider.photo("p")]
        stub.total = 1
        vm.filter.rating = "4"
        vm.onFilterChanged()
        await vm.fetchTask?.value
        #expect(vm.phase == .loaded)
        #expect(vm.photos.map(\.photoId) == ["p"])
    }

    @Test func supportFailureRemainsVisibleAfterPhotoAndFacetSuccess() async {
        let (vm, stub) = makeStubVM()
        stub.listAlbumsError = "ALBUM_FAILED"
        await vm.load()
        await vm.refreshFacets()
        #expect(vm.phase == .loaded)
        #expect(vm.actionError?.diagnostic == "ALBUM_FAILED")
    }

    // ── 错误态 ──

    @Test func firstPageFailureSetsFailedPhase() async throws {
        let (viewModel, stub) = makeStubVM()
        stub.photosError = "FILTER_QUERY_FAILED"
        await viewModel.load()
        // Cut 4 / 4a-3b-2a：phase 只存错误载体（码/诊断）；未映射码在渲染期回退
        // 通用文案，视图仍以"加载照片失败：%@"包装（不再把原始诊断直显）。
        let error = try #require(viewModel.phase.error)
        #expect(error.code.isEmpty)
        #expect(error.diagnostic == "FILTER_QUERY_FAILED")
        let l10n = L10n(language: .zhCN)
        #expect(CommandErrorText.resolve(error, with: l10n) == l10n.errorText("NOT_A_CODE"))
        #expect(viewModel.photos.isEmpty)
    }

    @Test func paginationFailureShowsActionError() async {
        let (viewModel, stub) = makeStubVM()
        stub.total = 250
        stub.photos = [StubLibraryProvider.photo("p1")]
        await viewModel.load()
        #expect(viewModel.phase == .loaded)

        stub.photosError = "PAGE_FAILED"
        viewModel.nextPage()
        await viewModel.fetchTask?.value
        #expect(viewModel.actionError != nil)
        #expect(viewModel.phase == .loaded)
        // P3：非错误码/未映射码不得直显 —— 界面回退通用文案，原始诊断只进诊断位。
        let error = viewModel.actionError
        #expect(error?.code.isEmpty == true)
        #expect(error?.diagnostic.contains("PAGE_FAILED") == true)
        #expect(CommandErrorText.resolve(error!, with: L10n(language: .zhCN)) == L10n(language: .zhCN).errorText("NOT_A_CODE"))
    }

    // 端到端（审查 B）：路由透传的「已知码: 参数」经 Library 漏斗不再被判成散文。
    // 可达：metadata.resolve_orphan → DeliveryError.otherSessionNotConfirmed 的
    // description（"XMP_CONFIRM_OTHER_SESSION_PENDING: <会话>"）→ 路由 errorMessage
    // → APIError.failed(该串)。
    @Test func parameterizedCodeFailureShowsParameterizedText() async throws {
        let (viewModel, stub) = makeStubVM()
        let raw = "XMP_CONFIRM_OTHER_SESSION_PENDING: s1"
        stub.photosThrownError = APIError.failed(raw)
        await viewModel.load()
        // 参数化码原样进载体，渲染期插值不丢参数。
        let error = try #require(viewModel.phase.error)
        #expect(error.code == raw)
        let l10n = L10n(language: .zhCN)
        let expected = CommandErrorText.resolve(error, with: l10n)
        #expect(expected == l10n.errorText(raw))
        #expect(expected.contains("s1"))
        #expect(expected != l10n.errorText("NOT_A_CODE"))
    }

    // 审查 B 回归：码形门槛不得吞掉「已知码 + 单冒号参数」的参数化模板。
    // 可达输入：metadata.resolve_orphan → MetadataSyncCoordinator.confirmSync 抛
    // DeliveryError.otherSessionNotConfirmed(sessionId:)（description 为
    // "XMP_CONFIRM_OTHER_SESSION_PENDING: <会话>"），经路由 errorMessage 透传。
    @Test func userFacingTextTranslatesParameterizedCode() {
        AppLanguageLock.withStableCopy {
            // Cut 4 / 4b-1：文案改为渲染期按 L10n 解析；用固定 zh 语言同时做期望，
            // 避免断言跟随进程级 appLanguage 漂移。
            let l10n = L10n(language: .zhCN)
            let raw = "XMP_CONFIRM_OTHER_SESSION_PENDING: s1"
            #expect(CommandError.isParameterizedErrorCode(raw))
            let text = LibraryViewModel.userFacingText(for: raw, with: l10n)
            // 与 errorText 同一插值语义：参数不丢（旧门槛判为散文 → 通用文案）。
            #expect(text == l10n.errorText(raw))
            #expect(text.contains("s1"))
            // 正例：双冒号参数形照旧走码形分支。
            #expect(LibraryViewModel.userFacingText(for: "FILTER_FIELD_UNKNOWN::rating", with: l10n)
                == l10n.errorText("FILTER_FIELD_UNKNOWN::rating"))
            // 负例：未知码 / 散文仍不猜，回退通用文案（门槛未被放宽成"有冒号就当码"）。
            let generic = l10n.errorText("NOT_A_CODE")
            #expect(LibraryViewModel.userFacingText(for: "UNKNOWN_CODE:limit", with: l10n) == generic)
            #expect(LibraryViewModel.userFacingText(for: "Some prose: detail", with: l10n) == generic)
            #expect(LibraryViewModel.userFacingText(for: "NOT_A_CODE", with: l10n) == generic)
            #expect(LibraryViewModel.userFacingText(for: "", with: l10n) == generic)
        }
    }

    // ── 跨页刷新：库级/元数据写成功后必须广播领域变更（review §4.7）──

    private var candidate: AssetLinkCandidateData {
        AssetLinkCandidateData(
            id: "c1", leftFileId: "f1", rightFileId: "f2",
            leftPath: "/x/a.NEF", rightPath: "/x/a.JPG",
            confidence: 0.9, status: .pending, evidence: [:])
    }

    private func observeLibraryChanges(_ received: NotificationRecorder<GatherApplicationChange>) -> NSObjectProtocol {
        // 其他并行套件也会广播相同领域，按发布者过滤。
        let origin = LibraryViewModel.changeOrigin
        return NotificationCenter.default.addObserver(
            forName: GatherEventCenter.domainChanged, object: nil, queue: nil
        ) { notification in
            guard let change = notification.object as? GatherApplicationChange, change.origin == origin else { return }
            received.append(change)
        }
    }

    @Test func successfulMutationsPublishDomainChanges() async throws {
        let (viewModel, _) = makeStubVM()
        let received = NotificationRecorder<GatherApplicationChange>()
        let token = observeLibraryChanges(received)
        defer { NotificationCenter.default.removeObserver(token) }

        await viewModel.deleteAlbum(id: "album-1", confirmed: true)
        await viewModel.updateCandidate(candidate, accept: true, confirmed: true)
        await viewModel.relinkVolume(root: "/Volumes/A", newRoot: "/Users/me/A", confirmed: true)
        let orphan = MetadataOrphan(
            xmpPath: "/x/a.xmp", photoPath: "/x/a.jpg", status: "pending",
            revision: 1, errorMessage: "", updatedAt: "2026-01-01T00:00:00.000Z"
        )
        await viewModel.resolveOrphan(orphan, action: .restore, confirmed: true)

        #expect(received.values.map { $0.domain } == [.library, .library, .library, .metadata],
            "相册/资产/重链接 → .library；孤立 XMP → .metadata")
        #expect(received.values.allSatisfy { $0.origin == LibraryViewModel.changeOrigin },
            "发布者必须带 origin，监听方才能跳过自己发出的变更")
    }

    @Test func failedMutationsPublishNothing() async {
        let (viewModel, stub) = makeStubVM()
        stub.deleteAlbumError = "DELETE_FAILED"
        let received = NotificationRecorder<GatherApplicationChange>()
        let token = observeLibraryChanges(received)
        defer { NotificationCenter.default.removeObserver(token) }

        await viewModel.deleteAlbum(id: "album-1", confirmed: true)

        #expect(received.count == 0, "写失败不得广播（否则常驻页会白刷一轮）")
        #expect(viewModel.actionError?.diagnostic == "DELETE_FAILED")
    }

    @Test func followUpReadFailuresPreserveChangesAndRefreshPhotos() async {
        let (vm, stub) = makeStubVM()
        let received = NotificationRecorder<GatherApplicationChange>()
        let token = observeLibraryChanges(received)
        defer { NotificationCenter.default.removeObserver(token) }

        stub.listAlbumsError = "ALBUM_FAILED"
        await vm.createAlbum(name: "a")
        #expect(received.count == 1)
        #expect(vm.actionError?.diagnostic == "ALBUM_FAILED")
        vm.selectAlbum("a")
        await vm.fetchTask?.value
        await vm.updateSelectedAlbum()
        #expect(stub.albumCalls == 2)
        #expect(vm.actionError?.diagnostic == "ALBUM_FAILED")
        await vm.deleteAlbum(id: "a", confirmed: true)
        #expect(vm.selectedAlbumId == nil)
        #expect(stub.fetchCalls.count == 1)
        #expect(vm.actionError?.diagnostic == "ALBUM_FAILED")

        stub.listCandidatesError = "CANDIDATES_FAILED"
        await vm.updateCandidate(candidate, accept: true, confirmed: true)
        #expect(stub.volumeCalls == 1)
        #expect(stub.fetchCalls.count == 2)
        #expect(vm.actionError?.diagnostic == "CANDIDATES_FAILED")
        stub.listVolumesError = "VOLUMES_FAILED"
        await vm.relinkVolume(root: "/old", newRoot: "/new", confirmed: true)
        #expect(stub.fetchCalls.count == 3)
        #expect(vm.lastRelink?.newRoot == "/new")
        #expect(vm.actionError?.diagnostic == "VOLUMES_FAILED")
        #expect(received.values.map(\.domain) == Array(repeating: .library, count: 5))
    }

    @Test func successfulWritePublishesBeforeReadAndDiscardsLateAlbumList() async throws {
        let (vm, stub) = makeStubVM()
        let received = NotificationRecorder<GatherApplicationChange>()
        let token = observeLibraryChanges(received)
        defer { NotificationCenter.default.removeObserver(token) }
        let gate = AsyncGate()
        defer { gate.release() }
        stub.nextAlbumsGate = gate
        let write = Task { await vm.createAlbum(name: "initial") }
        try #require(await waitUntilAsync(interval: 0.001) { gate.waitingCount == 1 })
        #expect(received.count == 1)
        _ = try await stub.createAlbum(name: "later", criteria: buildLibraryCriteria(vm.filter))
        await vm.reloadSupport()
        gate.release()
        await write.value
        #expect(vm.albums.map(\.name) == ["initial", "later"])
        #expect(stub.volumeCalls == 1)
        #expect(received.count == 1)
    }

    // ── 真实服务集成 ──

    // 真实库：photos_global 按 rating/label 筛选 + total + 会话名聚合。
    @Test func liveProviderFiltersAndCountsGlobally() async throws {
        let (provider, db) = try makeLiveProvider()
        try insertSessionRow(db, "s1", name: "甲")
        try insertSessionRow(db, "s2", name: "乙")
        try insertPhoto(db, id: "p1", sessionId: "s1", rating: 5, label: "Red")
        try insertPhoto(db, id: "p2", sessionId: "s1", rating: 2)
        try insertPhoto(db, id: "p3", sessionId: "s2", rating: 4)

        let viewModel = LibraryViewModel(provider: provider, debounceDelay: .milliseconds(5))
        await viewModel.load()
        #expect(viewModel.phase == .loaded)
        #expect(viewModel.sessions.count == 2)
        #expect(viewModel.total == 3)

        // rating ≥ 4 → p1（Red）、p3。
        viewModel.filter.rating = "4"
        viewModel.onFilterChanged()
        await viewModel.fetchTask?.value
        #expect(viewModel.total == 2)
        #expect(Set(viewModel.photos.map(\.photoId)) == Set(["p1", "p3"]))
        #expect(viewModel.photos.first { $0.photoId == "p1" }?.label == "Red")

        // 会话筛选：仅 s1 → p1。
        viewModel.sessionFilter = "s1"
        viewModel.onSessionFilterChanged()
        await viewModel.fetchTask?.value
        #expect(viewModel.total == 1)
        #expect(viewModel.photos.map(\.photoId) == ["p1"])
        #expect(viewModel.photos[0].sessionName == "甲")
    }

    // 真实库：status 筛选（missing 离线）与 keywords contains_any。
    @Test func liveProviderFiltersByStatusAndKeywords() async throws {
        let (provider, db) = try makeLiveProvider()
        try insertSessionRow(db, "s1")
        try insertPhoto(db, id: "p1", sessionId: "s1", status: "missing", keywords: "[\"旅行\",\"风景\"]")
        try insertPhoto(db, id: "p2", sessionId: "s1", keywords: "[]")

        let viewModel = LibraryViewModel(provider: provider, debounceDelay: .milliseconds(5))
        await viewModel.load()
        #expect(viewModel.total == 2)

        viewModel.filter.status = "missing"
        viewModel.onFilterChanged()
        await viewModel.fetchTask?.value
        #expect(viewModel.total == 1)
        #expect(viewModel.photos.map(\.photoId) == ["p1"])

        viewModel.filter.status = ""
        viewModel.filter.keyword = "旅行"
        viewModel.onFilterChanged()
        await viewModel.debounceTask?.value
        await viewModel.fetchTask?.value
        #expect(viewModel.photos.map(\.photoId) == ["p1"])
        #expect(viewModel.total == 1)
        #expect(viewModel.photos.first?.keywords == ["旅行", "风景"])
    }

    // 真实库：photo.list 会话下拉数据 + 分页 total 与 photos 一致性。
    @Test func liveProviderPaginationCountsTotal() async throws {
        let (provider, db) = try makeLiveProvider()
        try insertSessionRow(db, "s1")
        for index in 0..<5 {
            try insertPhoto(db, id: "p\(index)", sessionId: "s1", rating: index % 3)
        }

        let viewModel = LibraryViewModel(provider: provider, debounceDelay: .milliseconds(5))
        await viewModel.load()
        #expect(viewModel.phase == .loaded)
        #expect(viewModel.total == 5)
        #expect(viewModel.photos.count == 5)
    }

    // Library 侧栏的真实路由对账：智能相册 CRUD/分页与资产、孤立 XMP、卷列表
    // 均必须可调用，不能只靠 UI stub 通过编译。
    @Test func liveProviderSupportsLibrarySupportCommands() async throws {
        let (provider, db) = try makeLiveProvider()
        try insertSessionRow(db, "s1")
        try insertPhoto(db, id: "p1", sessionId: "s1", rating: 5)

        let criteria = FilterGroup(logic: .and, conditions: [
            .rule(FilterRule(field: "rating", operator: .gte, value: .number(4))),
        ])
        let created = try await provider.createAlbum(name: "高评分", criteria: criteria)
        #expect(created.name == "高评分")
        #expect(try await provider.listAlbums().contains(where: { $0.id == created.id }))

        let page = try await provider.albumPhotos(albumId: created.id, limit: 60, offset: 0)
        #expect(page.total == 1)
        #expect(page.photos.map(\.photoId) == ["p1"])

        try await provider.updateAlbum(albumId: created.id, criteria: FilterGroup(logic: .and, conditions: []))
        try await provider.deleteAlbum(albumId: created.id, confirmed: true)
        #expect(try await provider.listAlbums().contains(where: { $0.id == created.id }) == false)

        _ = try await provider.listAssetCandidates()
        _ = try await provider.listMetadataOrphans()
        _ = try await provider.listAssetVolumes()
    }

    // ── 破坏性命令的确认契约（审查 §4.4「假确认」的回归防线）──
    //
    // 不变量：VM/Provider 绝不把「没有用户确认」伪造成 confirmed=true。
    // confirmed 是显式参数，取消路径根本不发命令（视图层只在确认动作里传 true，
    // 并用 reportActionCancelled 写可见文案）。

    @Test func destructiveCommandsForwardConfirmedVerbatim() async throws {
        let (viewModel, stub) = makeStubVM()

        await viewModel.deleteAlbum(id: "album-1", confirmed: false)
        await viewModel.deleteAlbum(id: "album-1", confirmed: true)

        let candidate = AssetLinkCandidateData(
            id: "c1", leftFileId: "f1", rightFileId: "f2",
            leftPath: "/x/a.NEF", rightPath: "/x/a.JPG",
            confidence: 0.9, status: .pending, evidence: [:]
        )
        await viewModel.updateCandidate(candidate, accept: true, confirmed: false)
        await viewModel.updateCandidate(candidate, accept: false, confirmed: true)

        let orphan = MetadataOrphan(
            xmpPath: "/x/a.xmp", photoPath: "/x/a.jpg", status: "pending",
            revision: 1, errorMessage: "", updatedAt: "2026-01-01T00:00:00.000Z"
        )
        // B6b：MetadataAPI 只接收 Confirmed<T>。未确认时 VM 本地拒绝
        //（METADATA_RESOLVE_ORPHAN_CONFIRM_REQUIRED），不发请求、不伪造确认。
        let callsBeforeOrphan = stub.destructiveCalls.count
        await viewModel.resolveOrphan(orphan, action: .restore, confirmed: false)
        #expect(stub.destructiveCalls.count == callsBeforeOrphan)
        #expect(stub.metadataInputs.isEmpty)
        #expect(viewModel.actionError != nil)

        await viewModel.resolveOrphan(orphan, action: .keep, confirmed: true)
        #expect(stub.metadataInputs.count == 1)
        #expect(stub.metadataInputs.first?.source == .userDialog)
        #expect(stub.metadataInputs.first?.value.action == .keep)
        #expect(stub.metadataInputs.first?.value.xmpPath == orphan.xmpPath)

        await viewModel.relinkVolume(root: "/Volumes/A", newRoot: "/Users/me/A", confirmed: false)
        await viewModel.relinkVolume(root: "/Volumes/A", newRoot: "/Users/me/A", confirmed: true)

        #expect(stub.destructiveCalls.map { $0.command } == [
            "album.delete", "album.delete",
            "assets.accept_candidate", "assets.reject_candidate",
            "metadata.resolve_orphan.keep",
            "assets.relink_root", "assets.relink_root",
        ])
        // 逐条断言：false 进去必须是 false 出来（不得被提升为 true）；
        // 元数据处置的 Confirmed 只从确认分支构造（source = userDialog）。
        #expect(stub.destructiveCalls.map { $0.confirmed } == [
            false, true, false, true, true, false, true,
        ])
    }

    @Test func cancelledDestructiveActionIssuesNoCommandButShowsCopy() async throws {
        let (viewModel, stub) = makeStubVM()
        #expect(stub.destructiveCalls.isEmpty)

        // 视图的取消分支只调用这一个入口：必须留下可见文案且零命令。
        viewModel.reportActionCancelled()

        #expect(stub.destructiveCalls.isEmpty)
        let error = viewModel.actionError
        #expect(error?.origin == .localValidation)
        #expect(CommandErrorText.resolve(error!, with: L10n(language: .zhCN)).isEmpty == false)
    }

    // MARK: - B6b：metadata.orphans / resolve_orphan 迁移

    @Test func reloadSupportLoadsMetadataOrphans() async throws {
        let (viewModel, stub) = makeStubVM()
        let orphan = b6bOrphan()
        stub.orphans = [orphan]

        await viewModel.reloadSupport()

        #expect(stub.orphanCalls == 1, "孤立 XMP 刷新必须走 provider 的异步入口")
        #expect(viewModel.metadataOrphans.map(\.xmpPath) == [orphan.xmpPath])
        #expect(viewModel.actionError == nil)
    }

    @Test func resolveOrphanRefreshesListFromMetadataAPI() async throws {
        let (viewModel, stub) = makeStubVM()
        let orphan = b6bOrphan()
        stub.orphans = [orphan]
        await viewModel.reloadSupport()
        #expect(viewModel.metadataOrphans.count == 1)

        await viewModel.resolveOrphan(orphan, action: .keep, confirmed: true)

        let input = try #require(stub.metadataInputs.first)
        #expect(input.source == .userDialog)
        #expect(input.value.xmpPath == orphan.xmpPath)
        #expect(input.value.action == .keep)
        // 返回的剩余列表直接替换本地状态（stub 返回空 = 已结清）。
        #expect(viewModel.metadataOrphans.isEmpty)
    }

    // MARK: - 物理文件夹树：directory 筛选（Wave5 batch4 / task-18，F1）

    @Test func rootDirectoryPrefixDoesNotAddASecondSlash() async {
        let (vm, stub) = makeStubVM()
        vm.toggleDirectoryFilter("/")
        await vm.fetchTask?.value
        #expect(vm.filter.directory == "/")
        vm.filter.directory = "/photos/"
        vm.sessionFilter = "root"
        vm.onSessionFilterChanged(folderRoot: "/")
        await vm.fetchTask?.value
        #expect(vm.filter.directory == "/photos/")
        #expect(stub.fetchCalls.last?.criteria == buildLibraryCriteria(vm.filter))
        #expect(DirectoryFilterRule.breadcrumb(root: "/", filterPrefix: "/photos/") == "photos")
    }

    @Test func directoryFilterToggleSetsAndClearsPrefix() async {
        let (viewModel, stub) = makeStubVM()
        stub.total = 1
        stub.photos = [StubLibraryProvider.photo("p1")]
        await viewModel.load()
        #expect(viewModel.selectedDirectoryPath == nil)

        viewModel.toggleDirectoryFilter("/tmp/gather-album")
        #expect(viewModel.filter.directory == "/tmp/gather-album/",
                "目录筛选前缀必须补尾斜杠，避免 /tmp/gather-album2 误命中")
        #expect(viewModel.selectedDirectoryPath == "/tmp/gather-album")
        #expect(viewModel.page == 0)
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.count == 2)
        let rules = stub.fetchCalls[1].criteria.conditions.compactMap {
            condition -> FilterRule? in
            if case .rule(let rule) = condition { return rule }
            return nil
        }
        let directoryRule = rules.first { $0.field == "directory" }
        #expect(directoryRule?.operator == .startsWith)
        #expect(directoryRule?.value == .string("/tmp/gather-album/"))

        // 再点同一目录（尾斜杠/空白差异视为同一目录）→ 取消筛选。
        viewModel.toggleDirectoryFilter("/tmp/gather-album/")
        #expect(viewModel.filter.directory == "")
        #expect(viewModel.selectedDirectoryPath == nil)
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.count == 3)
        let clearedRules = stub.fetchCalls[2].criteria.conditions.compactMap {
            condition -> FilterRule? in
            if case .rule(let rule) = condition { return rule }
            return nil
        }
        #expect(!clearedRules.contains { $0.field == "directory" })
    }

    @Test func directoryFilterCombinesWithExistingConditions() async {
        let (viewModel, stub) = makeStubVM()
        stub.total = 1
        stub.photos = [StubLibraryProvider.photo("p1")]
        await viewModel.load()

        viewModel.filter.rating = "4"
        viewModel.onFilterChanged()
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.count == 2)
        viewModel.toggleDirectoryFilter("/tmp/gather-album")
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.count == 3)

        let criteria = stub.fetchCalls[2].criteria
        #expect(criteria.logic == .and)
        let rules = criteria.conditions.compactMap { condition -> FilterRule? in
            if case .rule(let rule) = condition { return rule }
            return nil
        }
        #expect(rules.contains {
            $0.field == "rating" && $0.operator == .gte && $0.value == .number(4)
        })
        #expect(rules.contains {
            $0.field == "directory" && $0.value == .string("/tmp/gather-album/")
        })
    }

    @Test func sessionChangeClearsForeignDirectoryFilter() async {
        let (viewModel, stub) = makeStubVM()
        stub.sessions = [
            StubLibraryProvider.session("s1", sourcePath: "/tmp/gather-ws-a"),
            StubLibraryProvider.session("s2", sourcePath: "/tmp/gather-ws-b"),
        ]
        stub.total = 1
        stub.photos = [StubLibraryProvider.photo("p1")]
        await viewModel.load()

        viewModel.sessionFilter = "s1"
        viewModel.onSessionFilterChanged(folderRoot: "/tmp/gather-ws-a")
        viewModel.toggleDirectoryFilter("/tmp/gather-ws-a/DCIM")
        #expect(viewModel.filter.directory == "/tmp/gather-ws-a/DCIM/")

        viewModel.sessionFilter = "s2"
        viewModel.onSessionFilterChanged(folderRoot: "/tmp/gather-ws-b")
        #expect(viewModel.filter.directory == "",
                "切到别的工作区后旧根目录前缀必须清掉，否则结果是 0 张")
        await viewModel.fetchTask?.value
        #expect(stub.fetchCalls.last?.sessionId == "s2")
        let rules = stub.fetchCalls.last?.criteria.conditions.compactMap {
            condition -> FilterRule? in
            if case .rule(let rule) = condition { return rule }
            return nil
        } ?? []
        #expect(!rules.contains { $0.field == "directory" })
    }

    @Test func directoryNavigationExitsAlbumView() async {
        let (viewModel, stub) = makeStubVM()
        stub.total = 1
        stub.photos = [StubLibraryProvider.photo("p1")]
        await viewModel.load()

        viewModel.selectAlbum("album-1")
        #expect(viewModel.selectedAlbumId == "album-1")
        // 智能相册 fetchPage 走 albumPhotos（绕过 filters）：目录导航必须先退出
        // 相册视图，否则点击目录后网格看起来没反应。
        viewModel.toggleDirectoryFilter("/tmp/gather-album")
        #expect(viewModel.selectedAlbumId == nil)
        #expect(viewModel.filter.directory == "/tmp/gather-album/")
    }
}
