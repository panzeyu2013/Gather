// desktop/native/gather-app/Tests/GatherAppTests/CullingNavigationViewTests.swift
// Wave5 batch4（50-ai-similarity §2 P1-6/P1-7）：场景/连拍最佳帧视图 + 人物筛选。
//
// 覆盖：
// 1. 组视图把当前页收窄到该组 photoIds，lead 必在首、其余按 quality 降序；
// 2. 当前照片定位到 lead；退出组视图恢复进入前的服务端页；
// 3. 人物精确匹配（Ann 不得命中 Anna）+ 与服务端筛选 AND + 清除后恢复；
// 4. 一键保留最佳的目标集合（keep=lead，reject=组内其余）与两次批量提交；
// 5. 网格折叠计数（photoId -> 组员数）。
//
// 纯 VM 级测试：stub CullingAPI 只记录入参/回显页，不建库、不跑真解码。
import Foundation
import Observation
import Testing
import GatherProtocol
import GatherTestSupport
@testable import GatherUI

private func navViewGroup(
    id: String = "g1",
    type: NavigationGroupType = .burst,
    photoIds: [String],
    lead: String?
) -> NavigationGroup {
    NavigationGroup(
        id: id,
        type: type,
        photoIds: photoIds,
        startAt: "2026-01-01T00:00:00.000Z",
        endAt: "2026-01-01T00:00:02.000Z",
        leadPhotoId: lead,
        explanation: "NAV_RECOMMEND_QUALITY",
        source: .automatic)
}

@Suite("挑片页：场景/连拍组视图（Wave5 batch4）")
@MainActor
struct CullingNavigationViewTests {
    @Test("组视图：lead 置顶 + 组内按 quality 降序 + 当前照片定位到 lead")
    func groupViewOrdersLeadFirstThenQuality() async {
        let vm = makeCullingTestModel()
        // 页内顺序 p1/p2/p3；lead=p3（质量最低也必须置顶）；p1 质量 > p2。
        let assets = [
            b8CullingAsset("p1", qualityScore: 0.9),
            b8CullingAsset("p2", qualityScore: 0.5),
            b8CullingAsset("p3", qualityScore: 0.1),
            b8CullingAsset("p4", qualityScore: 0.99),
        ]
        vm.page = b8CullingPage(assets)
        vm.pageVersion += 1
        vm.navigationGroups = [
            navViewGroup(photoIds: ["p1", "p2", "p3"], lead: "p3")
        ]
        vm.selectedNavigationGroupId = "g1"

        await vm.enterNavigationGroupViewForGroup("g1")

        #expect(vm.isNavigationGroupViewActive)
        #expect(vm.page?.assets.map(\.photo.id) == ["p3", "p1", "p2"])
        #expect(vm.currentPhotoId == "p3")
        #expect(vm.page?.total == 3)
        #expect(vm.hasMore == false)
    }

    @Test("退出组视图恢复进入前的服务端页与当前照片")
    func exitGroupViewRestoresBasePage() async {
        let vm = makeCullingTestModel()
        let base = [
            b8CullingAsset("p1", qualityScore: 0.9),
            b8CullingAsset("p2", qualityScore: 0.5),
            b8CullingAsset("p3", qualityScore: 0.1),
        ]
        vm.page = b8CullingPage(base)
        vm.pageVersion += 1
        vm.currentPhotoId = "p2"
        vm.navigationGroups = [navViewGroup(photoIds: ["p1", "p2", "p3"], lead: "p3")]

        await vm.enterNavigationGroupViewForGroup("g1")
        #expect(vm.page?.assets.map(\.photo.id) == ["p3", "p1", "p2"])

        await vm.exitNavigationGroupView()
        #expect(!vm.isNavigationGroupViewActive)
        #expect(vm.page?.assets.map(\.photo.id) == ["p1", "p2", "p3"])
    }

    @Test("人物筛选：精确匹配（Ann 不命中 Anna）+ 与服务端筛选 AND + 清除恢复")
    func personFilterPreciseAndCombinesWithServerFilter() async {
        let stub = B8CullingAPIStub()
        let vm = makeCullingTestModel(culling: stub)
        let assets = [
            b8CullingAsset("p1", people: ["Ann"]),
            b8CullingAsset("p2", people: ["Ann", "Bob"]),
            b8CullingAsset("p3", people: ["Bob"]),
            b8CullingAsset("p4", people: ["Anna"]),
        ]
        vm.page = b8CullingPage(assets)
        vm.pageVersion += 1
        stub.pageResult = b8CullingPage(assets)

        await vm.setPersonFilter("Ann")
        #expect(vm.personFilter == "Ann")
        #expect(vm.page?.assets.map(\.photo.id) == ["p1", "p2"])

        // 服务端筛选（未处理）变化：保留人物投影并重放到新服务端页上 => AND。
        stub.pageResult = b8CullingPage([assets[0], assets[2]])
        await vm.setFilterState { $0.unreviewedOnly = true }
        #expect(vm.filterState.unreviewedOnly)
        #expect(vm.personFilter == "Ann")
        #expect(vm.page?.assets.map(\.photo.id) == ["p1"])

        // 清除人物：恢复服务端基准页（不再按人物收窄）。
        await vm.clearPersonFilter()
        #expect(vm.personFilter == nil)
        #expect(vm.page?.assets.map(\.photo.id) == ["p1", "p3"])
    }

    @Test("没有推荐帧时按质量稳定选取，指定的跨页最佳帧仍优先")
    func groupPlanRespectsVisibleQualityAndOffPageLead() throws {
        let vm = makeCullingTestModel()
        vm.page = b8CullingPage([b8CullingAsset("a", qualityScore: 0.7), b8CullingAsset("b"),
                                b8CullingAsset("c", qualityScore: 0.7)])
        let ids = ["hidden", "b", "c", "a"]
        for lead in [nil, "hidden"] as [String?] {
            vm.navigationGroups = [navViewGroup(photoIds: ids, lead: lead)]
            let plan = try #require(vm.prepareNavigationGroupDecision(groupId: "g1"))
            #expect(plan.keepPhotoId == (lead ?? "c"))
            #expect(plan.visibleCount == 3)
            #expect(!plan.rejectPhotoIds.contains(plan.keepPhotoId))
        }
    }

    @Test("一键保留最佳：计划 keep=lead / reject=组内其余；执行两次批量提交")
    func keepBestDecisionTargets() async throws {
        let stub = B8CullingAPIStub()
        stub.pickVariants = [:]
        let vm = makeCullingTestModel(culling: stub)
        vm.page = b8CullingPage([
            b8CullingAsset("p1", qualityScore: 0.9),
            b8CullingAsset("p2", qualityScore: 0.5),
            b8CullingAsset("p3", qualityScore: 0.1),
        ])
        vm.pageVersion += 1
        vm.navigationGroups = [
            navViewGroup(photoIds: ["p2", "p1", "p3"], lead: "p3")
        ]

        let plan = try #require(vm.prepareNavigationGroupDecision(groupId: "g1"))
        #expect(plan.groupType == .burst)
        #expect(plan.keepPhotoId == "p3")
        #expect(plan.rejectPhotoIds == ["p2", "p1"])
        #expect(plan.totalCount == 3)
        #expect(plan.visibleCount == 3)

        await vm.performNavigationGroupDecision(Confirmed(plan, source: .userDialog))

        #expect(stub.batchUpdateInputs.count == 2)
        let keep = stub.batchUpdateInputs.first
        #expect(keep?.photoIds == ["p3"])
        #expect(keep?.patch.pickState?.rawValue == "picked")
        let reject = stub.batchUpdateInputs.last
        #expect(reject?.photoIds == ["p1", "p2"])  // 提交端按 id 排序
        #expect(reject?.patch.pickState?.rawValue == "rejected")
    }

    @Test("最佳帧的关联变体不能进入第二批淘汰，即使它不在当前页", arguments: [true, false])
    func keepBestProtectsVariants(hasOther: Bool) async throws {
        let api = B8CullingAPIStub()
        api.pickVariants = ["raw": ["raw", "jpeg"]]
        let vm = makeCullingTestModel(culling: api)
        vm.page = b8CullingPage([b8CullingAsset("raw")])
        let ids = ["raw", "jpeg"] + (hasOther ? ["other"] : [])
        vm.navigationGroups = [navViewGroup(photoIds: ids, lead: "raw")]
        let plan = try #require(vm.prepareNavigationGroupDecision(groupId: "g1"))
        await vm.performNavigationGroupDecision(Confirmed(plan, source: .userDialog))
        let rejected = api.batchUpdateInputs.filter { $0.patch.pickState == .rejected }
        #expect(rejected.flatMap(\.photoIds) == (hasOther ? ["other"] : []))
        #expect(api.summaryCalls.count == 1 && api.pageQueries.count == 1)
        #expect(vm.notice == CullingNotice("已保留最佳帧、淘汰其余 %lld 张", params: [hasOther ? "1" : "0"]))
    }

    @Test("第一步没返回最佳帧状态就不能继续淘汰")
    func unconfirmedKeepStopsRejection() async throws {
        let api = B8CullingAPIStub()
        let vm = makeCullingTestModel(culling: api)
        vm.navigationGroups = [navViewGroup(photoIds: ["a", "b"], lead: "a")]
        let plan = try #require(vm.prepareNavigationGroupDecision(groupId: "g1"))
        await vm.performNavigationGroupDecision(Confirmed(plan, source: .userDialog))
        #expect(api.batchUpdateInputs.count == 1)
        #expect(vm.errorMessage != nil && vm.notice == nil)
    }

    @Test("保留请求已发出后取消，不再发起淘汰")
    func cancelStopsRejection() async throws {
        let api = B8CullingAPIStub()
        api.pickVariants = [:]
        let vm = makeCullingTestModel(culling: api)
        vm.navigationGroups = [navViewGroup(photoIds: ["a", "b"], lead: "a")]
        let plan = try #require(vm.prepareNavigationGroupDecision(groupId: "g1"))
        let gate = AsyncGate()
        defer { gate.release() }
        api.batchUpdateGate = gate
        let task = Task { await vm.performNavigationGroupDecision(Confirmed(plan, source: .userDialog)) }
        #expect(await waitUntilAsync { gate.waitingCount == 1 })
        task.cancel()
        gate.release()
        await task.value
        #expect(api.batchUpdateInputs.map(\.photoIds) == [["a"]])
        #expect(api.pageQueries.isEmpty && !vm.isNavigationBusy)
    }

    @Test("保留或淘汰失败时中止，不整页重载或显示成功", arguments: [1, 2])
    func groupDecisionStopsAtFailure(step: Int) async throws {
        let api = B8CullingAPIStub()
        api.pickVariants = [:]
        api.batchFailureOnCall = step
        api.batchUpdateError = CommandError.localized("写入失败")
        let vm = makeCullingTestModel(culling: api)
        vm.page = b8CullingPage([b8CullingAsset("a"), b8CullingAsset("b")])
        vm.navigationGroups = [navViewGroup(photoIds: ["a", "b"], lead: "a")]
        let plan = try #require(vm.prepareNavigationGroupDecision(groupId: "g1"))
        await vm.performNavigationGroupDecision(Confirmed(plan, source: .userDialog))
        #expect(api.batchUpdateInputs.count == step)
        #expect(api.batchUpdateInputs.first?.patch.pickState == .picked)
        #expect(api.pageQueries.isEmpty && api.summaryCalls.isEmpty)
        #expect(vm.errorMessage != nil && vm.notice == nil)
    }

    @Test("同一工作区的不同窗口各自保存原页，人物与组视图可叠加、切换再退出")
    func independentWindowsAndNestedFilters() async {
        let left = makeCullingTestModel()
        let right = makeCullingTestModel()
        let original = b8CullingPage([
            b8CullingAsset("a", people: ["Ann"]), b8CullingAsset("b", people: ["Ann"]), b8CullingAsset("c")
        ])
        left.page = original
        right.page = b8CullingPage([b8CullingAsset("d")])
        left.navigationGroups = [
            navViewGroup(id: "one", photoIds: ["a", "c"], lead: "c"),
            navViewGroup(id: "two", photoIds: ["b", "c"], lead: "b")
        ]
        await left.setPersonFilter("Ann")
        await right.setPersonFilter("Ann")
        await left.enterNavigationGroupViewForGroup("one")
        #expect(left.page?.assets.map(\.photo.id) == ["a"])
        await left.enterNavigationGroupViewForGroup("two")
        #expect(left.page?.assets.map(\.photo.id) == ["b"])
        await left.exitNavigationGroupView()
        #expect(left.page?.assets.map(\.photo.id) == ["a", "b"])
        await left.clearPersonFilter()
        #expect(left.page == original)
        #expect(right.canResetFilters && right.visibleFilterCount == 1)
        #expect(right.currentPhotoId == nil && right.page?.assets.isEmpty == true)
        await right.resetFilters()
        #expect(right.currentPhotoId == "d" && !right.canResetFilters)
    }

    @Test("人物筛选自动补页只显示命中项，清除时保留游标和最新决策")
    func personFilterRestoresUpdatedBase() async throws {
        let api = B8CullingAPIStub()
        let vm = makeCullingTestModel(culling: api)
        let cursor = CullingPageCursor(sort: .importOrder, rowId: 1)
        vm.page = CullingPage(assets: [b8CullingAsset("a")], total: 2, nextCursor: cursor)
        api.pageResult = b8CullingPage([b8CullingAsset("b", people: ["Ann"])])
        await vm.setPersonFilter("Ann")
        #expect(api.pageQueries.map(\.cursor) == [cursor])
        #expect(vm.currentPhotoId == "b" && vm.loadedPhotoIds == ["b"])
        let asset = try #require(vm.currentAsset)
        api.updateResult = CullingUpdateResult(
            states: [b8CullingState("b", revision: 2, pickState: .picked)], xmpPath: "", syncStatus: .clean)
        await vm.update(asset, patch: CullingUpdatePatch(pickState: .picked))
        await vm.refreshTask?.value
        await vm.resetFilters()
        #expect(vm.page?.assets.map(\.photo.id) == ["a", "b"])
        #expect(vm.currentAsset?.state.revision == 2 && vm.currentAsset?.state.pickState == .picked)
        #expect(api.pageQueries.count == 1)
    }

    enum SelectionChange { case filter, click, cancel }

    @Test("全选请求晚到，不能覆盖点选、人物筛选或取消", arguments: [SelectionChange.filter, .click, .cancel])
    func staleSelectAll(_ change: SelectionChange) async {
        let api = B8CullingAPIStub()
        let vm = makeCullingTestModel(culling: api)
        vm.page = b8CullingPage([b8CullingAsset("a", people: ["Ann"]), b8CullingAsset("b")])
        let gate = AsyncGate()
        defer { gate.release() }
        api.selectionGate = gate
        api.selectionResult = CullingSelectionIds(ids: ["a", "b"], idsHash: "old")
        let all = Task { await vm.selectAllInScope() }
        #expect(await waitUntilAsync { gate.waitingCount == 1 })
        switch change {
        case .filter:
            await vm.setPersonFilter("Ann")
            await vm.selectAllInScope()
        case .click: vm.gridClick("a", modifiers: [])
        case .cancel: all.cancel()
        }
        gate.release()
        await all.value
        #expect(vm.selectedPhotoIds == (change == .cancel ? [] : ["a"]) && vm.selectionSnapshot == nil)
    }

    @Test("混合已分析和缺分成员按稳定顺序展示，重复组员不复制照片")
    func mixedScores() {
        let assets = [b8CullingAsset("a", qualityScore: 0.1), b8CullingAsset("b"),
                      b8CullingAsset("c", qualityScore: 0.8), b8CullingAsset("d")]
        let group = navViewGroup(photoIds: ["a", "b", "a", "c", "d"], lead: "d")
        let projected = CullingClientProjection.project(assets: assets, person: nil, group: group)
        #expect(projected.map(\.photo.id) == ["d", "c", "a", "b"])
    }

    @Test("网格折叠计数：photoId -> 所属导航组组员数（只收 >=2 的组）")
    func groupSizeByPhotoID() {
        let vm = makeCullingTestModel()
        vm.navigationGroups = [
            navViewGroup(id: "g1", photoIds: ["p1", "p2"], lead: "p1"),
            navViewGroup(id: "g2", type: .scene, photoIds: ["p3"], lead: "p3"),
        ]
        #expect(vm.navigationIndex.size(for: "p1") == 2)
        #expect(vm.navigationIndex.size(for: "p2") == 2)
        #expect(vm.navigationIndex.size(for: "p3") == nil)
        struct Probe { var value = false }
        let invalidated = LockedBox(Probe())
        withObservationTracking {
            _ = vm.navigationGroup(forPhotoId: "p1")
        } onChange: {
            invalidated.lock.withLock { invalidated.value = true }
        }
        vm.navigationGroups = [navViewGroup(id: "new", photoIds: ["p2", "p3"], lead: "p2")]
        #expect(invalidated.lock.withLock { invalidated.value })
        #expect(vm.navigationIndex.size(for: "p1") == nil)
        #expect(vm.navigationGroup(forPhotoId: "p3")?.id == "new")
    }
}
