// desktop/native/gather-app/Tests/GatherAppTests/CullingGridInteractionTests.swift
// P0 / G0：网格交互的纯逻辑测试（键盘映射 + 选择模型），不依赖 NSView。
import AppKit
import Foundation
import Observation
import Testing
import GatherProtocol
@testable import GatherUI

@MainActor
private func makeCullingVMWithStub() -> (vm: CullingViewModel, api: B8CullingAPIStub) {
    let api = B8CullingAPIStub()
    let vm = makeCullingTestModel(culling: api)
    return (vm, api)
}

@MainActor
@Suite("G0 网格交互")
struct CullingGridInteractionTests {
    @Test("网格行缓存按实际间距、容器宽度和行高更新")
    func layoutCacheUsesExactMetrics() {
        let vm = makeCullingTestModel()
        let assets = (1...7).map { b8CullingAsset("p\($0)") }
        vm.page = b8CullingPage(assets)
        let cache = CullingGridLayoutCache()
        let source = Array(repeating: GalleryAspectItem(width: 100, height: 100), count: assets.count)
        for (width, height, gap) in [(500.0, 200.0, 8.0), (500, 200, 16), (500.5, 200, 16), (500.5, 200.5, 16)] {
            let rows = cache.rows(
                geometry: vm.gridGeometry, containerWidth: width, targetRowHeight: height, gap: gap)
            let expected = layoutJustifiedRows(
                source: source, containerWidth: width, targetRowHeight: height, gap: gap)
            #expect(rows.map(\.height) == expected.map(\.height))
            #expect(rows.map(\.items) == expected.map(\.items))
        }
    }

    @Test("打分沿用网格尺寸，换序和人物筛选使用新页的尺寸")
    func gridGeometryFollowsVisibleWindow() async {
        let vm = makeCullingTestModel()
        var wide = b8CullingAsset("wide", people: ["Ann"])
        wide.photo.width = 300
        var tall = b8CullingAsset("tall")
        tall.photo.width = 0
        vm.page = b8CullingPage([wide, tall])
        let original = vm.gridGeometry
        #expect(original.items.map(\.width) == [300, 1])
        vm.applyDecisionStates([b8CullingState("wide", revision: 2, rating: 5)])
        #expect(vm.gridGeometry === original)
        #expect(vm.currentAsset?.state.rating == 5)
        let changed = LockedFlag()
        withObservationTracking {
            _ = vm.gridGeometry
        } onChange: {
            changed.set()
        }
        vm.page?.assets.reverse()
        #expect(changed.isSet, "命中缓存后仍需观察下一次换页")
        #expect(vm.gridGeometry.items.map(\.width) == [1, 300])
        await vm.setPersonFilter("Ann")
        #expect(vm.gridGeometry.items.map(\.width) == [300])
        await vm.clearPersonFilter()
        #expect(vm.gridGeometry.items.map(\.width) == [1, 300])
    }

    @Test("Semantic jump makes one anchored request, then continues with the returned cursor")
    func semanticJumpUsesAnchoredPageAndContinuesForward() async {
        let (vm, api) = makeCullingVMWithStub()
        vm.page = CullingPage(assets: [b8CullingAsset("first")], total: 50_000)
        vm.currentPhotoId = "first"
        vm.scopeMode = .filtered
        vm.filterState.rating = 4
        let cursor = CullingPageCursor(sort: .importOrder, rowId: 40_001)
        api.pageResult = CullingPage(
            assets: [b8CullingAsset("raw-anchor"), b8CullingAsset("after")],
            total: 50_000, nextCursor: cursor, startRepresentativeId: "raw-anchor")
        #expect(await vm.locateSemanticHit("jpeg-variant") == .located)
        #expect(api.pageQueries.map(\.startAtPhotoId) == ["jpeg-variant"])
        #expect(api.pageQueries.last?.filters?.ratings == [4])
        #expect(vm.currentPhotoId == "raw-anchor")
        #expect(vm.selectedPhotoIds == ["raw-anchor"])
        #expect(vm.gridWindowStartPhotoId == "jpeg-variant")
        api.pageResult = CullingPage(assets: [b8CullingAsset("next")], total: 50_000)
        await vm.loadMore()
        #expect(api.pageQueries.last?.cursor == cursor)
        #expect(api.pageQueries.last?.startAtPhotoId == nil)
        #expect(vm.page?.assets.map(\.photo.id) == ["raw-anchor", "after", "next"])
        api.pageResult = CullingPage(assets: [b8CullingAsset("first")], total: 50_000)
        await vm.returnToGridStart()
        #expect(vm.gridWindowStartPhotoId == nil)
        #expect(vm.currentPhotoId == "first")
    }

    @Test("An unavailable hit leaves the current selection and page in place")
    func missingSemanticResultDoesNotSelectFallback() async {
        let (vm, api) = makeCullingVMWithStub()
        vm.page = CullingPage(assets: [b8CullingAsset("selected")], total: 1)
        vm.currentPhotoId = "selected"
        vm.selectedPhotoIds = ["selected"]
        api.pageResult = CullingPage(assets: [b8CullingAsset("wrong-page")], total: 1)
        #expect(await vm.locateSemanticHit("missing") == .outsideScope)
        #expect(vm.currentAsset?.photo.id == "selected")
        #expect(vm.selectedPhotoIds == ["selected"])
        #expect(vm.gridWindowStartPhotoId == nil)
    }

    @Test("人物筛选下切布局与静默刷新保留语义定位，锚点消失后只回退一次")
    func semanticWindowSurvivesProjectionAndRefresh() async {
        let (vm, api) = makeCullingVMWithStub()
        api.pageResult = CullingPage(
            assets: [b8CullingAsset("raw", people: ["Ann"]), b8CullingAsset("other")],
            total: 5000, startRepresentativeId: "raw")
        #expect(await vm.locateSemanticHit("jpeg") == .located)
        await vm.setPersonFilter("Ann")
        #expect(await vm.locateSemanticHit("other") == .outsideScope)
        await vm.setPageLimit(750)
        #expect(vm.loadedPhotoIds == ["raw"] && vm.gridWindowStartPhotoId == "jpeg")
        #expect(api.pageQueries.map(\.startAtPhotoId) == ["jpeg", "jpeg"])

        api.pageResult = b8CullingPage([b8CullingAsset("first"), b8CullingAsset("next", people: ["Ann"])])
        vm.refreshSilently(forcePage: true)
        await vm.refreshTask?.value
        #expect(api.pageQueries.map(\.startAtPhotoId) == ["jpeg", "jpeg", "jpeg", nil])
        #expect(vm.gridWindowStartPhotoId == nil && vm.loadedPhotoIds == ["next"])
        await vm.clearPersonFilter()
        #expect(vm.page?.assets.map(\.photo.id) == ["first", "next"])
    }

    @Test("键盘映射：评分/决策/色标/全选")
    func keyMapper() {
        #expect(CullingGridKeyMapper.action(characters: "0", command: false, option: false) == .rating(0))
        #expect(CullingGridKeyMapper.action(characters: "5", command: false, option: false) == .rating(5))
        #expect(CullingGridKeyMapper.action(characters: "p", command: false, option: false) == .pick(.picked))
        #expect(CullingGridKeyMapper.action(characters: "x", command: false, option: false) == .pick(.rejected))
        #expect(CullingGridKeyMapper.action(characters: "u", command: false, option: false) == .pick(.unreviewed))
        #expect(CullingGridKeyMapper.action(characters: "1", command: false, option: true) == .color(.red))
        #expect(CullingGridKeyMapper.action(characters: "7", command: false, option: true) == .color(.purple))
        #expect(CullingGridKeyMapper.action(characters: "a", command: true, option: false) == .selectAll)
        #expect(CullingGridKeyMapper.action(characters: " ", command: false, option: false) == .keep)
        #expect(CullingGridKeyMapper.action(characters: "z", command: false, option: false) == nil)
        #expect(CullingGridKeyMapper.action(characters: "8", command: false, option: true) == nil)
        // 裸 6–9 = 红/黄/绿/蓝（与查看器同一口径，不触发自动前进）。
        #expect(CullingGridKeyMapper.action(characters: "6", command: false, option: false) == .color(.red))
        #expect(CullingGridKeyMapper.action(characters: "7", command: false, option: false) == .color(.yellow))
        #expect(CullingGridKeyMapper.action(characters: "8", command: false, option: false) == .color(.green))
        #expect(CullingGridKeyMapper.action(characters: "9", command: false, option: false) == .color(.blue))
    }

    @Test("页大小约束在 50...1000")
    func pageLimitClamp() {
        let vm = makeCullingTestModel()
        vm.applyPageLimit(10)
        #expect(vm.pageLimit == 50)
        vm.applyPageLimit(5_000)
        #expect(vm.pageLimit == 1_000)
    }

    @Test("选择：全选已加载 / ⇧ 范围 / ⌘ 切换 / 单击清空")
    func selectionModel() {
        let vm = makeCullingTestModel()
        vm.page = CullingPage(assets: (1...3).map { b8CullingAsset("p\($0)") }, total: 3)
        vm.loadedPhotoIds = ["p1", "p2", "p3"]
        vm.currentPhotoId = "p1"

        vm.selectAllLoaded()
        #expect(vm.selectedPhotoIds == ["p1", "p2", "p3"])

        vm.clearSelection()
        vm.currentPhotoId = "p1"
        vm.gridClick("p3", modifiers: [.shift])
        #expect(vm.selectedPhotoIds == ["p1", "p2", "p3"])

        vm.gridClick("p2", modifiers: [.command])
        #expect(vm.selectedPhotoIds == ["p1", "p3"])

        vm.gridClick("p2", modifiers: [])
        #expect(vm.selectedPhotoIds == ["p2"])
        #expect(vm.currentPhotoId == "p2")
    }

    @Test("筛选变化清空选择；即使旧选择被塞回，也只提交该选择、不回退当前照片")
    func filterClearsHiddenSelection() async throws {
        let (vm, api) = makeCullingVMWithStub()
        vm.page = CullingPage(assets: [b8CullingAsset("p1"), b8CullingAsset("p2")], total: 2)
        vm.loadedPhotoIds = ["p1", "p2"]
        vm.selectedPhotoIds = ["p1"]
        vm.currentPhotoId = "p1"

        api.pageResult = CullingPage(assets: [b8CullingAsset("p2")], total: 1)
        await vm.setFilterState { $0.rating = 5 }
        #expect(vm.selectedPhotoIds.isEmpty)
        #expect(vm.currentPhotoId == "p2")

        // 旧选择若被某条路径重新塞回：跨页写入必须先确认（p1 不在当前页），
        // 绝不回退到“当前照片” p2，也不在确认前写库。
        vm.selectedPhotoIds = ["p1"]
        vm.currentPhotoId = "p2"
        await vm.commit(patch: CullingUpdatePatch(pickState: .picked))
        #expect(api.updateInputs.isEmpty)
        #expect(api.batchUpdateInputs.isEmpty)
        let plan = try #require(vm.pendingCrossPageBatch)
        #expect(plan.totalCount == 1)
        #expect(plan.visibleCount == 0)

        await vm.performCrossPageBatch(plan, onlyVisible: false)
        #expect(api.batchUpdateInputs.last?.photoIds == ["p1"])
        #expect(vm.errorMessage == nil)
    }

    @Test("从全部范围直接选相似组会强制加载 groups")
    func selectGroupFromAllLoadsGroups() async {
        let (vm, api) = makeCullingVMWithStub()
        api.groupsResult = [b8CullingGroup(groupId: "g1")]
        await vm.selectSimilarityGroup("g1")
        #expect(vm.scopeMode == .similarityGroup)
        #expect(vm.selectedSimilarityGroupId == "g1")
    }

    @Test("批量 commit 提交完整选择集，跨页成员不被静默丢弃")
    func batchCommitUsesFullSelection() async throws {
        let (vm, api) = makeCullingVMWithStub()
        vm.page = CullingPage(
            assets: [b8CullingAsset("p1"), b8CullingAsset("p2")], total: 2)
        vm.loadedPhotoIds = ["p1", "p2"]
        vm.selectedPhotoIds = ["p1", "p2", "p3"]
        vm.currentPhotoId = "p1"

        await vm.commit(patch: CullingUpdatePatch(pickState: .picked))
        // p3 不在已加载页 → 先确认；确认后提交完整选择集。
        #expect(api.batchUpdateInputs.isEmpty)
        let plan = try #require(vm.pendingCrossPageBatch)
        await vm.performCrossPageBatch(plan, onlyVisible: false)
        let input = try #require(api.batchUpdateInputs.last)
        #expect(input.photoIds == ["p1", "p2", "p3"])
    }

    @Test("方向键移动时同步单选，避免决策落到旧照片")
    func arrowSyncsSelection() {
        let vm = makeCullingTestModel()
        vm.page = CullingPage(
            assets: [b8CullingAsset("p1"), b8CullingAsset("p2"), b8CullingAsset("p3")],
            total: 3)
        vm.currentPhotoId = "p1"
        vm.selectedPhotoIds = ["p1", "p3"]

        vm.advanceCurrent()
        #expect(vm.currentPhotoId == "p2")
        #expect(vm.selectedPhotoIds == ["p2"])

        vm.retreatCurrent()
        #expect(vm.currentPhotoId == "p1")
        #expect(vm.selectedPhotoIds == ["p1"])
    }

    @Test("hasMore：只有 nextCursor 存在才还有下一页")
    func hasMoreUsesNextCursor() {
        let vm = makeCullingTestModel()
        vm.page = CullingPage(
            assets: [b8CullingAsset("p1")],
            total: 1,
            nextCursor: CullingPageCursor(sort: .captureDesc, dateKey: "2026-01-01", rowId: 1)
        )
        #expect(vm.hasMore)

        vm.page = CullingPage(assets: [b8CullingAsset("p1")], total: 1)
        #expect(!vm.hasMore)
    }

    @Test("排序/页大小/nextCursor 真正进入 CullingPageQuery")
    func sortAndCursorQuery() async throws {
        let (vm, api) = makeCullingVMWithStub()
        let cursor = CullingPageCursor(sort: .importOrder, rowId: 7)
        api.pageResult = CullingPage(
            assets: [b8CullingAsset("p1")],
            total: 1,
            nextCursor: cursor
        )

        vm.applyPageLimit(200)
        await vm.loadPage(reset: true)
        let first = try #require(api.pageQueries.last)
        #expect(first.sort == .importOrder)
        #expect(first.limit == 200)
        #expect(first.cursor == nil)

        await vm.loadMore()
        let more = try #require(api.pageQueries.last)
        #expect(more.cursor == cursor)
        #expect(more.limit == 200)

        await vm.setSort(.captureDesc)
        let sorted = try #require(api.pageQueries.last)
        #expect(vm.sortMode == .captureDesc)
        #expect(sorted.sort == .captureDesc)
        #expect(sorted.cursor == nil)
    }

    @Test("静默刷新页上限：超过 2000 已加载时跳过页刷新，避免折叠选择")
    func silentRefreshLimitBoundaries() {
        #expect(CullingViewModel.silentRefreshPageLimit(pageLimit: 200, loadedCount: 200) == 200)
        #expect(CullingViewModel.silentRefreshPageLimit(pageLimit: 200, loadedCount: 1_000) == 1_000)
        #expect(CullingViewModel.silentRefreshPageLimit(pageLimit: 200, loadedCount: 2_000) == 2_000)
        #expect(CullingViewModel.silentRefreshPageLimit(pageLimit: 200, loadedCount: 2_001) == nil)
    }
}
