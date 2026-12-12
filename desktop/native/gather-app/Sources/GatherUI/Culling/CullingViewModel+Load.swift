// desktop/native/gather-app/Sources/GatherUI/Culling/CullingViewModel+Load.swift
// Cut 4 / 4c-2a：整页加载 / 快照刷新 / 组合筛选（原 CullingView.swift 671-1037 行）。
// 纯搬移：方法是原实现逐字复制，只有 `private` -> internal（跨文件调用）。
import Foundation
import GatherProtocol

extension CullingViewModel {
    public func loadMore() async {
        guard !isLoading, hasMore else { return }
        await loadPage(reset: false)
    }

    /// 静默刷新可安全重取的页大小；nil = 已加载超过单次上限（service pageLimitMax），
    /// 此时跳过页刷新、只刷新摘要等辅助数据，避免折叠页面与选择。
    nonisolated static func silentRefreshPageLimit(pageLimit: Int, loadedCount: Int) -> Int? {
        guard loadedCount <= 2_000 else { return nil }
        return min(2_000, max(pageLimit, loadedCount))
    }

    private struct RefreshSnapshot: Sendable {
        var page: CullingPage?
        var summary: CullingSummary?
        var groups: [CullingGroup]?
        var syncStatus: MetadataSyncSummary?
        /// 耐久 reload-ack（sessions.reload_acked_at）；reloadAckResolved 区分
        /// 「未查询」与「查询到 nil」。
        var reloadAckedAt: String?
        var reloadAckResolved = false
        var history: [CullingHistoryOperation]?
        var conflicts: [MetadataConflict]?
        var conflictError: CommandError?
        var pageError: CommandError?
        var auxError: CommandError?
    }

    /// 历史栈可见窗口：仓库 list 的 clamp 上限 = 路由器 culling.history 的 limit 上限
    ///（500）。读取方据此保证栈顶在窗口内（服务端还会补栈顶，见 CullingService.getHistory）。
    nonisolated private static let historyWindow = 500

    func refreshSilently(forcePage: Bool = false) {
        refreshTask?.cancel()
        guard page != nil else { return }
        let version = pageVersion
        conflictRefreshGeneration &+= 1
        let conflictGeneration = conflictRefreshGeneration
        let api = cullingAPI
        let metadata = metadataAPI
        let sessionId = self.sessionId
        let scope = currentAPIScope
        let filters = filtersForCurrentState()
        let groupId = selectedSimilarityGroupId
        let sort = sortMode
        // 决策后的本地状态已由 applyDecisionStates 更新：无筛选且不是 rating/T0 排序时，
        // 页不需要重取；只刷 summary/aux。这样深翻/大页不会每次 P/X 重建整页。
        let pageOrderDependsOnDecision = sort == .ratingDesc || sort == .triageConfidenceAsc
        let needsPage = forcePage || filters?.hasAnyFilter == true || pageOrderDependsOnDecision
        // 保留已加载范围：静默刷新不得把多页翻页折叠成首页（会导致当前照片跨页丢失、
        // 选择变为“不可见”，进而让 P/X 误伤当前照片）。
        let loaded = page?.assets.count ?? 0
        let limit = needsPage
            ? Self.silentRefreshPageLimit(pageLimit: pageLimit, loadedCount: loaded)
            : nil
        let windowStart = gridWindowStartPhotoId
        refreshTask = Task.detached { [api, metadata, sessionId, scope, filters, groupId, sort, limit, version, windowStart] in
            let snapshot = await Self.fetchSnapshot(
                api: api,
                metadata: metadata,
                sessionId: sessionId,
                scope: scope,
                filters: filters,
                groupId: groupId,
                sort: sort,
                limit: limit,
                windowStart: windowStart
            )
            let cancelled = Task.isCancelled
            await MainActor.run {
                guard !cancelled else { return }
                self.applySnapshot(snapshot, version: version, conflictGeneration: conflictGeneration)
            }
        }
    }

    private func applySnapshot(_ snapshot: RefreshSnapshot, version: Int, conflictGeneration: Int) {
        guard !isShutdown else { return }
        let hasLatestConflicts = conflictGeneration == conflictRefreshGeneration
        if hasLatestConflicts, let conflicts = snapshot.conflicts { self.conflicts = conflicts }
        let conflictError = hasLatestConflicts ? snapshot.conflictError : nil
        // These are session-wide. A grid append does not invalidate them.
        if let conflictError { lastSyncError = conflictError }
        guard version == pageVersion else { return }
        lastSyncError = snapshot.auxError ?? snapshot.pageError ?? conflictError
        if let page = snapshot.page {
            if page.startRepresentativeId == nil { gridWindowStartPhotoId = nil }
            let ids = Set(page.assets.map(\.photo.id))
            loadedPhotoIds = ids
            // P0 / A1：不再按"当前页"裁剪选择集——跨页选择必须保留到提交时；
            // 提交端按 10k 分块写完整选择集（batchUpdate），或走服务端 updateSelection。
            // 内容版本：网格布局缓存/在途 conflicts 守卫都据此判断“页已变”。
            pageVersion += 1
            self.page = page
            logQualityFailures(page)
            if let current = currentPhotoId, !page.assets.contains(where: { $0.photo.id == current }) {
                currentPhotoId = page.assets.first?.photo.id
            }
            if currentPhotoId == nil {
                currentPhotoId = page.assets.first?.photo.id
            }
            errorMessage = nil
        }
        if let summary = snapshot.summary { self.summary = summary }
        if let groups = snapshot.groups { similarityGroups = groups }
        if !similarityGroups.contains(where: { $0.groupId == selectedSimilarityGroupId }) {
            selectedSimilarityGroupId = ""
        }
        if let syncStatus = snapshot.syncStatus { applySyncStatus(syncStatus) }
        if snapshot.reloadAckResolved { reloadAcked = snapshot.reloadAckedAt != nil }
        if let history = snapshot.history { self.history = history }
    }

    nonisolated private static func fetchSnapshot(
        api: any CullingAPI,
        metadata: any MetadataAPI,
        sessionId: String,
        scope: CullingScope,
        filters: CullingFilters?,
        groupId: String,
        sort: CullingSort,
        limit: Int?,
        windowStart: String?
    ) async -> RefreshSnapshot {
        var snapshot = RefreshSnapshot()
        if let limit {
            do {
                let query = try CullingPageQuery(
                    sessionId: sessionId,
                    scope: scope,
                    filters: scope == .filtered ? filters : nil,
                    groupId: scope == .similarityGroup && !groupId.isEmpty ? groupId : nil,
                    sort: sort,
                    limit: limit,
                    startAtPhotoId: windowStart
                )
                snapshot.page = try await fetchPage(api, query: query)
            } catch {
                snapshot.pageError = CommandError(error)
            }
        }
        guard !Task.isCancelled else { return snapshot }
        do {
            snapshot.summary = try await api.summary(sessionId)
        } catch {
            snapshot.auxError = snapshot.auxError ?? CommandError(error)
        }
        guard !Task.isCancelled else { return snapshot }
        // 相似度分组只在相似度范围需要；默认网格每次决策刷新不应全量读 groups。
        if scope == .similarityGroup {
            do {
                snapshot.groups = try await api.groups(sessionId)
            } catch {
                snapshot.auxError = snapshot.auxError ?? CommandError(error)
            }
        }
        guard !Task.isCancelled else { return snapshot }
        do {
            let status = try await api.syncStatus(sessionId)
            snapshot.syncStatus = status.summary
            snapshot.reloadAckedAt = status.reloadAckedAt
            snapshot.reloadAckResolved = true
        } catch {
            snapshot.auxError = snapshot.auxError ?? CommandError(error)
        }
        guard !Task.isCancelled else { return snapshot }
        do {
            let query = try CullingHistoryQuery(sessionId: sessionId, limit: Self.historyWindow)
            snapshot.history = try await api.history(query)
        } catch {
            snapshot.auxError = snapshot.auxError ?? CommandError(error)
        }
        guard !Task.isCancelled else { return snapshot }
        do {
            snapshot.conflicts = try await metadata.conflicts(sessionId)
        } catch {
            snapshot.conflictError = CommandError(error)
        }
        return snapshot
    }
    var currentAPIScope: CullingScope {
        switch scopeMode {
        case .all: return .all
        case .filtered: return .filtered
        case .similarityGroup: return .similarityGroup
        }
    }

    /// 整页加载。
    ///
    /// - Parameter initialLimit: 重取首页时临时使用的页大小（nil = 用 pageLimit）。
    ///   B2 用它做「切布局续页」：键集分页只有首页/下一页两种请求，要保住当前
    ///   照片只能把首页请求放大到覆盖它的整页（见 CullingPageContinuation）；
    ///   后续 loadMore 仍按 pageLimit 走。
    func loadPage(reset: Bool, initialLimit: Int? = nil, preserveWindowStart: Bool = false) async {
        guard !sessionId.isEmpty else {
            // 无会话 = 清空页；pageVersion 同样要前进（审计：这是唯一没有显式
            // bump 的 page 赋值路径），保证 currentAsset 索引与在途守卫一起失效。
            pageVersion += 1
            page = nil
            gridWindowStartPhotoId = nil
            summary = nil
            return
        }
        loadGeneration &+= 1
        let generation = loadGeneration
        if reset { loadMoreFailed = false }
        isLoading = true
        defer {
            if generation == loadGeneration { isLoading = false }
        }
        do {
            let scope = currentAPIScope
            let cursor = reset ? nil : page?.nextCursor
            let query = try CullingPageQuery(
                sessionId: sessionId,
                scope: scope,
                filters: scope == .filtered ? filtersForCurrentState() : nil,
                groupId: scope == .similarityGroup && !selectedSimilarityGroupId.isEmpty
                    ? selectedSimilarityGroupId : nil,
                sort: sortMode,
                cursor: cursor,
                limit: reset ? (initialLimit ?? pageLimit) : pageLimit,
                startAtPhotoId: reset && preserveWindowStart ? gridWindowStartPhotoId : nil
            )
            let nextPage = try await Self.fetchPage(cullingAPI, query: query)
            guard generation == loadGeneration else { return }
            let newIds = Set(nextPage.assets.map { $0.photo.id })
            pageVersion += 1
            if reset || page == nil {
                // P0 / A1：整页刷新不再丢弃"不在当前页"的选择。筛选/scope/排序变化
                // 都有显式 removeAll；这里保留跨页选择，提交时再按可见性收窄。
                loadedPhotoIds = newIds
                if nextPage.startRepresentativeId == nil { gridWindowStartPhotoId = nil }
                page = nextPage
                // 页集合整体换掉：宿主侧预取记录随之失效，新邻张才能重新预热。
                hostPreloadedPaths.removeAll(keepingCapacity: true)
                if let current = currentPhotoId, !newIds.contains(current) {
                    currentPhotoId = nextPage.assets.first?.photo.id
                }
                if currentPhotoId == nil {
                    currentPhotoId = nextPage.assets.first?.photo.id
                }
            } else if let oldPage = page {
                page = CullingPage(
                    assets: oldPage.assets + nextPage.assets,
                    total: nextPage.total,
                    nextCursor: nextPage.nextCursor
                )
                loadedPhotoIds.formUnion(newIds)
            }
            // 翻页只追加页数据；session-wide 辅助数据不随页变化，
            // 避免 20k 会话每 loadMore 都做 O(session) 查询。
            if reset {
                let fetchedSummary = try await cullingAPI.summary(sessionId)
                guard generation == loadGeneration else { return }
                summary = fetchedSummary
                // 以下为辅助查询：失败保持降级（空结果）但不静默，写入 lastSyncError 由 UI 提示。
                lastSyncError = nil
                // 相似度分组只在相似度范围需要；默认网格/翻页不拉全量 groups。
                if scopeMode == .similarityGroup, similarityGroups.isEmpty {
                    do {
                        similarityGroups = try await cullingAPI.groups(sessionId)
                    } catch {
                        guard generation == loadGeneration else { return }
                        similarityGroups = []
                        lastSyncError = CommandError(error)
                    }
                }
                guard generation == loadGeneration else { return }
                // 对齐 TS：不自动选中第一组；未显式选组时保持空选，
                // 请求服务端全部相似组照片。
                if !similarityGroups.contains(where: { $0.groupId == selectedSimilarityGroupId }) {
                    selectedSimilarityGroupId = ""
                }
                do {
                    let status = try await cullingAPI.syncStatus(sessionId)
                    guard generation == loadGeneration else { return }
                    applySyncStatus(status.summary)
                    reloadAcked = status.reloadAckedAt != nil
                } catch {
                    guard generation == loadGeneration else { return }
                    applySyncStatus(nil)
                    lastSyncError = CommandError(error)
                }
                do {
                    let historyQuery = try CullingHistoryQuery(
                        sessionId: sessionId, limit: Self.historyWindow)
                    let fetchedHistory = try await cullingAPI.history(historyQuery)
                    guard generation == loadGeneration else { return }
                    history = fetchedHistory
                } catch {
                    guard generation == loadGeneration else { return }
                    history = []
                    lastSyncError = CommandError(error)
                }
                refreshConflictsAfterReset()
            }
            logQualityFailures(nextPage)
            loadMoreFailed = false
            errorMessage = nil
            flushDeferredDomainRefresh()
        } catch {
            guard generation == loadGeneration else { return }
            // 续页失败要留重试入口：sentinel 已出现不会再 onAppear。
            if !reset { loadMoreFailed = true }
            errorMessage = CommandError(error)
        }
        // P0-4：加载结束（isLoading 必须**先**显式复位，flush 里的 performCommit
        // 才会真正执行）后补执行加载期间排队的那一拍。generation 被更新的加载
        // 超越时保持 isLoading，由新的那次加载负责补执行。
        if generation == loadGeneration {
            isLoading = false
            await flushPendingCommit()
        }
    }

    private func refreshConflictsAfterReset() {
        conflictRefreshGeneration &+= 1
        let generation = conflictRefreshGeneration
        let metadata = metadataAPI
        let sessionId = self.sessionId
        Task { [weak self] in
            do {
                let fetched = try await metadata.conflicts(sessionId)
                guard let self, !isShutdown, generation == conflictRefreshGeneration else { return }
                conflicts = fetched
            } catch {
                guard let self, !isShutdown, generation == conflictRefreshGeneration else { return }
                conflicts = []
                lastSyncError = CommandError(error)
            }
        }
    }

    nonisolated private static func fetchPage(
        _ api: any CullingAPI, query: CullingPageQuery
    ) async throws -> CullingPage {
        let page = try await api.page(query)
        guard query.startAtPhotoId != nil, page.startRepresentativeId == nil else { return page }
        try Task.checkCancellation()
        return try await api.page(CullingPageQuery(
            sessionId: query.sessionId, scope: query.scope, filters: query.filters,
            groupId: query.groupId, sort: query.sort, limit: query.limit))
    }

    func filtersForCurrentState() -> CullingFilters? {
        var filters = CullingFilters()
        var active = false
        if filterState.unreviewedOnly { filters.unreviewedOnly = true; active = true }
        if let state = filterState.pickState { filters.pickStates = [state]; active = true }
        if let rating = filterState.rating { filters.ratings = [Double(rating)]; active = true }
        if let label = filterState.colorLabel { filters.colorLabels = [label]; active = true }
        if let quality = filterState.qualityStatus { filters.qualityStatus = quality; active = true }
        if filterState.metadataConflictOnly { filters.metadataConflictOnly = true; active = true }
        if let verdicts = filterState.triageVerdicts, !verdicts.isEmpty {
            filters.triageVerdicts = verdicts
            active = true
        }
        return active ? filters : nil
    }

    /// 任意维度变化入口：更新组合筛选状态并整页刷新；
    /// 无活跃筛选时回到"全部"范围（与原 all → scope .all 行为一致）。
    public func setFilterState(_ mutate: (inout FilterState) -> Void) async {
        mutate(&filterState)
        scopeMode = filterState.isActive ? .filtered : .all
        // P0：筛选变化后旧选择可能不可见；提交前必须清空。
        selectedPhotoIds.removeAll()
        await loadPage(reset: true)
    }

    /// TS FilterControls 重置（setFilters({})）。
    public func resetFilters() async {
        guard filterState.isActive || scopeMode != .all else { return }
        filterState = FilterState()
        scopeMode = .all
        selectedPhotoIds.removeAll()
        await loadPage(reset: true)
    }

    public func setScope(_ scope: ScopeMode) async {
        guard scopeMode != scope else { return }
        let hadFilters = filterState.isActive
        scopeMode = scope
        selectedPhotoIds.removeAll()
        invalidateSelectionSnapshot()
        // P2-4：筛选只在“按筛选”范围生效；离开该范围时清空，避免检查器
        // 仍显示 N 项筛选、空态却没有任何可清除的入口。
        if scope != .filtered, hadFilters {
            filterState = FilterState()
            notice = CullingNotice("已清除筛选条件")
        }
        await loadPage(reset: true)
    }

    /// 相似度分组是 O(session) 查询；只在进入相似度范围/需要选组时加载。
    /// force 用于“从全部范围直接选组”：此时 scope 还不是 similarityGroup。
    public func loadSimilarityGroupsIfNeeded(force: Bool = false) async {
        guard (force || scopeMode == .similarityGroup), similarityGroups.isEmpty else { return }
        do {
            similarityGroups = try await cullingAPI.groups(sessionId)
        } catch {
            similarityGroups = []
            lastSyncError = CommandError(error)
        }
    }

    /// P1-8：仅用于“显示完整组员数”的首次加载；已加载则零请求。
    public func ensureSimilarityGroupsLoaded() async {
        guard similarityGroups.isEmpty else { return }
        await loadSimilarityGroupsIfNeeded(force: true)
    }

    /// P1-8：决策前强制刷新完整组员数，避免用旧缓存生成影响面。
    public func refreshSimilarityGroups() async {
        do {
            similarityGroups = try await cullingAPI.groups(sessionId)
        } catch {
            similarityGroups = []
            errorMessage = CommandError(error)
        }
    }

    public func selectSimilarityGroup(_ groupId: String) async {
        await loadSimilarityGroupsIfNeeded(force: true)
        guard similarityGroups.contains(where: { $0.groupId == groupId }) else { return }
        selectedSimilarityGroupId = groupId
        scopeMode = .similarityGroup
        selectedPhotoIds.removeAll()
        selectionAnchorId = nil
        invalidateSelectionSnapshot()
        await loadPage(reset: true)
    }
}
// MARK: - Wave3 / G6：C1 Session 三目录标注

extension CullingViewModel {
    /// 读取会话源路径并识别 C1 Session（Capture/Selects/Trash）。
    ///
    /// 只做标注：扫描根重定向在宿主 chooseImportFolder 阶段完成（C1SessionDirectoryImport），
    /// 这里不改导入范围、不移动文件、不触发任何写入。sessionAPI 未接线时保持 nil。
    func loadCaptureOneSessionLayout() async {
        guard let sessionAPI else { return }
        do {
            let session = try await sessionAPI.get(sessionId)
            sessionSourcePath = session.sourcePath.isEmpty ? nil : session.sourcePath
        } catch {
            sessionSourcePath = nil
        }
        captureOneSessionLayout = sessionSourcePath.flatMap {
            C1SessionDirectoryResolver.detect(root: $0)
        }
        // A5：扫描根是否就是 Capture（重定向后为 true；Session 根为 false，UI 不得宣称
        // "仅导入 Capture"，否则会掩盖 Trash 被历史导入扫进图库的事实）。
        if let layout = captureOneSessionLayout, let source = sessionSourcePath {
            captureOneSessionScanIsCaptureOnly =
                ScanPath.canonical(layout.scanRoot) == ScanPath.canonical(source)
        } else {
            captureOneSessionScanIsCaptureOnly = false
        }
    }
}
