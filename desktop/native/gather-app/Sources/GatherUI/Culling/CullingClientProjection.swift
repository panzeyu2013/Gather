// desktop/native/gather-app/Sources/GatherUI/Culling/CullingClientProjection.swift
// 每个工作台独立保存服务端窗口。载入、静默刷新与本地筛选都在发布前完成投影。
import Foundation
import GatherProtocol

enum CullingClientProjection {
    static func qualityScore(_ asset: CullingAsset) -> Double? {
        guard let quality = asset.quality, quality.status == .succeeded, quality.score.isFinite else { return nil }
        return quality.score
    }

    /// 组内最佳帧置顶。其余有评分的按质量降序，缺分和同分按组内原序。
    static func project(
        assets: [CullingAsset], person: String?, group: NavigationGroup?
    ) -> [CullingAsset] {
        guard let group else {
            guard let person, !person.isEmpty else { return assets }
            return assets.filter { $0.people.contains(person) }
        }
        var order: [String: Int] = [:]
        order.reserveCapacity(group.photoIds.count)
        for (index, id) in group.photoIds.enumerated() where order[id] == nil {
            order[id] = index
        }
        // 只对命中的下标排序，避免在比较器中重复查表和搬移整份资产。
        let members = assets.indices.compactMap { index -> (index: Int, lead: Bool, score: Double?, order: Int)? in
            let asset = assets[index]
            guard let rank = order[asset.photo.id] else { return nil }
            if let person, !person.isEmpty, !asset.people.contains(person) { return nil }
            return (index, asset.photo.id == group.leadPhotoId, qualityScore(asset), rank)
        }
        return members.sorted { lhs, rhs in
            if lhs.lead != rhs.lead { return lhs.lead }
            switch (lhs.score, rhs.score) {
            case let (a?, b?) where a != b: return a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.order < rhs.order
            }
        }.map { assets[$0.index] }
    }
}

extension CullingViewModel {
    /// 当前人物筛选（nil = 未启用）。
    var personFilter: String? { filterState.person }

    /// 当前是否处于客户端投影（人物筛选或组视图任一开启）。
    var isClientProjectionActive: Bool {
        filterState.person != nil || filterState.navigationGroupViewId != nil
    }

    /// 人物候选（服务端 person facet；未接线 PhotoAPI 时退回已加载页的 people 并集）。
    func personFilterNames() async -> [String] {
        guard let photoAPI else {
            return localPersonNames()
        }
        do {
            let input = try PhotoFacetInput(
                sessionId: sessionId,
                criteria: FilterGroup(logic: .and, conditions: []),
                dimensions: ["person"],
                limit: 60
            )
            let groups = try await photoAPI.facets(input)
            let names = groups.first { $0.dimension == "person" }?
                .buckets.map(\.value) ?? []
            if !names.isEmpty { return names }
        } catch {
            // facet 失败不阻断：退回已加载页并集（人物筛选只是消费端投影）。
            GatherLogger.log("culling person facet failed: \(error)", level: .warn)
        }
        return localPersonNames()
    }

    /// 设置/清除人物筛选（nil/空 = 清除）。服务端无 person 条件，因此只作用于
    /// **已加载窗口**：首次开启会先追加最多 4 页（约 800 张）再在客户端精确匹配。
    func setPersonFilter(_ person: String?) async {
        let trimmed = (person ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.isEmpty ? nil : trimmed
        guard filterState.person != normalized else { return }
        let shouldExpand = normalized != nil && projectionBase == nil
        filterState.person = normalized
        clearSelection()
        updateProjection()
        guard shouldExpand else { return }
        // 先展示已有命中，再补页。基准页持有游标，投影本身不暴露未筛选的续页。
        for _ in 0..<4 {
            guard !isLoading, !isShutdown, !Task.isCancelled, personFilter == normalized,
                  let base = projectionBase, base.assets.count < 800, let cursor = base.nextCursor else { break }
            let generation = loadGeneration
            await loadPage(reset: false)
            guard loadGeneration == generation &+ 1, !loadMoreFailed,
                  projectionBase?.nextCursor != cursor else { break }
        }
    }

    func clearPersonFilter() async {
        await setPersonFilter(nil)
    }

    func localPersonNames() -> [String] {
        var names = Set<String>()
        for asset in unfilteredPage?.assets ?? [] { names.formUnion(asset.people) }
        return names.sorted()
    }

    /// 仅去掉人物/组视图限制。服务端的范围、排序与所有筛选都保留。
    var unfilteredPage: CullingPage? { projectionBase ?? page }

    func updateProjection(focusLead: Bool = false) {
        guard let base = unfilteredPage else { return }
        // 正在等待的服务端查询可能失败。本地切换只更新屏幕上确已生效的两个条件。
        displayedQuery?.filters.person = personFilter
        displayedQuery?.filters.navigationGroupViewId = filterState.navigationGroupViewId
        displayPage(base, focusLead: focusLead)
    }

    /// 同一次 MainActor 更新内同步可见照片、选择与当前目标。只有开着投影才保留原页。
    func displayPage(_ base: CullingPage, focusLead: Bool = false) {
        let group = navigationGroupViewGroup
        if isClientProjectionActive {
            projectionBase = base
            let assets = CullingClientProjection.project(
                assets: base.assets, person: personFilter, group: group)
            page = CullingPage(assets: assets, total: assets.count)
            loadedPhotoIds = Set(assets.lazy.map(\.photo.id))
            if !selectedPhotoIds.isSubset(of: loadedPhotoIds) {
                selectedPhotoIds.formIntersection(loadedPhotoIds)
                invalidateSelectionSnapshot()
            }
            if let anchor = selectionAnchorId, !loadedPhotoIds.contains(anchor) { selectionAnchorId = nil }
            if focusLead, let group, assets.isEmpty {
                notice = CullingNotice(
                    "当前已加载页没有该组成员（%@ · %lld 张）；可先加载更多照片",
                    params: [group.type == .burst ? "连拍组" : "场景组", "\(group.photoIds.count)"])
            }
        } else {
            projectionBase = nil
            page = base
            loadedPhotoIds = Set(base.assets.lazy.map(\.photo.id))
        }
        pageVersion &+= 1
        if focusLead, let lead = group?.leadPhotoId, loadedPhotoIds.contains(lead) {
            currentPhotoId = lead
        } else if currentPhotoId.map(loadedPhotoIds.contains) != true {
            currentPhotoId = page?.assets.first?.photo.id
        }
    }
}
