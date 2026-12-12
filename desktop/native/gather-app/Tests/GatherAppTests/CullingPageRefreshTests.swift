// 挑片分页、局部筛选与后台刷新之间的时序和请求次数。
import Testing
import GatherProtocol
import GatherTestSupport
@testable import GatherUI

@Suite("挑片页加载与刷新")
@MainActor
struct CullingPageRefreshTests {
    @Test("清除筛选失败后保持原查询范围，全选仍然只包含屏幕上的人物")
    func failedResetKeepsSelectionScope() async {
        let api = B8CullingAPIStub()
        let vm = makeCullingTestModel(culling: api)
        api.pageResult = b8CullingPage([b8CullingAsset("a", people: ["Ann"]), b8CullingAsset("b")])
        await vm.setFilterState { $0.unreviewedOnly = true }
        await vm.setPersonFilter("Ann")
        api.pageError = CommandError.localized("读取失败")
        await vm.resetFilters()
        #expect(vm.errorMessage != nil && vm.canResetFilters)
        #expect(vm.filterState.unreviewedOnly && vm.personFilter == "Ann" && vm.scopeMode == .filtered)
        await vm.selectAllInScope()
        #expect(vm.selectedPhotoIds == ["a"] && api.selectionQueries.isEmpty)
    }

    @Test("静默刷新期间切换人物，返回时按新人物过滤并更新原页")
    func projectionDuringRefresh() async {
        let api = B8CullingAPIStub()
        let vm = makeCullingTestModel(culling: api)
        vm.page = b8CullingPage([b8CullingAsset("old")])
        let gate = AsyncGate()
        defer { gate.release() }
        api.pageGate = gate
        api.pageResult = b8CullingPage([b8CullingAsset("new", people: ["Ann"]), b8CullingAsset("other")])
        vm.refreshSilently(forcePage: true)
        #expect(await waitUntilAsync { gate.waitingCount == 1 })
        await vm.setPersonFilter("Ann")
        gate.release()
        await vm.refreshTask?.value
        #expect(vm.loadedPhotoIds == ["new"] && vm.summary != nil)
        await vm.clearPersonFilter()
        #expect(vm.loadedPhotoIds == ["new", "other"])
    }

    @Test("快速翻片合并同一轮读取，清空照片后旧元数据不得回填")
    func staleMetadataIsDiscarded() async {
        let metadata = B6bMetadataAPIStub()
        let vm = makeCullingTestModel(metadata: metadata)
        let gate = AsyncGate()
        defer { gate.release() }
        metadata.detailGate = gate
        vm.page = b8CullingPage([b8CullingAsset("a"), b8CullingAsset("b")])
        for id in ["a", "b"] {
            vm.currentPhotoId = id
            vm.loadMetadataDetail()
        }
        let request = vm.metadataDetailTask
        #expect(await waitUntilAsync { gate.waitingCount == 1 })
        #expect(metadata.detailCalls == ["b"])
        await vm.setPersonFilter("missing")
        vm.loadMetadataDetail()
        gate.release()
        await request?.value
        #expect(vm.metadataDetail == nil)
    }

    @Test("续页不重复查询工作区信息，排序键变化时去掉重复项")
    func appendDoesNotReloadSession() async {
        let api = B8CullingAPIStub()
        let metadata = B6bMetadataAPIStub()
        let vm = makeCullingTestModel(culling: api, metadata: metadata)
        let cursor = CullingPageCursor(sort: .importOrder, rowId: 1)
        api.pageResult = CullingPage(assets: [b8CullingAsset("a")], total: 2, nextCursor: cursor)
        await vm.loadPage(reset: true)
        await vm.conflictsTask?.value
        api.pageResult = b8CullingPage([b8CullingAsset("a"), b8CullingAsset("b"), b8CullingAsset("b")])
        await vm.loadMore()
        await vm.conflictsTask?.value
        #expect(vm.page?.assets.map(\.photo.id) == ["a", "b"])
        #expect(!vm.hasMore && api.pageQueries.count == 2)
        #expect(api.syncStatusCalls == ["s1"] && api.summaryCalls == ["s1"])
        #expect(metadata.conflictCalls == ["s1"])
    }

    @Test("加载期间的多次变更只补刷一次，关闭后丢弃晚到的页", arguments: [true, false])
    func changeDuringLoad(close: Bool) async {
        let api = B8CullingAPIStub()
        let vm = makeCullingTestModel(culling: api)
        vm.setVisible(true)
        api.pageResult = b8CullingPage([b8CullingAsset("old")])
        let gate = AsyncGate()
        defer { gate.release() }
        api.pageGate = gate
        let initial = Task { await vm.loadPage(reset: true) }
        #expect(await waitUntilAsync { gate.waitingCount == 1 })
        api.pageResult = b8CullingPage([b8CullingAsset("new")])
        for _ in 0..<3 { vm.handleDomainChange(GatherApplicationChange(domain: .library)) }
        if close { vm.shutdown() }
        gate.release()
        await initial.value
        await vm.refreshTask?.value
        #expect(!vm.isLoading)
        if close {
            #expect(vm.page == nil && api.summaryCalls.isEmpty)
        } else {
            #expect(api.pageQueries.count == 2 && !vm.pendingDomainRefresh)
            #expect(vm.currentPhotoId == "new")
        }
    }
}
