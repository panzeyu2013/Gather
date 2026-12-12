// desktop/native/gather-app/Sources/GatherUI/Library/LibraryViewModel+Filter.swift
import Foundation
import GatherProtocol

extension LibraryViewModel {
    /// 自由文本和规则编辑器防抖，其余字段立即提交。
    public func onFilterChanged() {
        debounceTask?.cancel()
        debounceTask = nil
        guard filter != committed else { return }

        // 文本输入尚在防抖窗口内时，点击星级或分面仍应立即提交整个草稿。
        var immediate = filter
        for field in LibraryFilterState.debouncedFields {
            immediate[keyPath: field] = committed[keyPath: field]
        }
        immediate.rules = committed.rules
        // 手动输入人物时解除此前选中的精确姓名，否则文本条件会被忽略。
        if filter.person != committed.person, !filter.person.trimmingCharacters(in: .whitespaces).isEmpty {
            if !filter.personFacet.isEmpty { filter.personFacet = "" }
            immediate.personFacet = committed.personFacet
        }
        if immediate == committed {
            debounceTask = Task { [weak self] in
                try? await Task.sleep(for: self?.debounceDelay ?? .milliseconds(300))
                guard !Task.isCancelled else { return }
                self?.debounceTask = nil
                self?.commitFilter()
            }
        } else {
            commitFilter()
        }
    }

    /// 会话筛选变更（TS select onChange → 立即生效 + 页码归零）。
    public func onSessionFilterChanged() {
        onSessionFilterChanged(folderRoot: nil)
    }

    public func clearFilters() {
        filter = LibraryFilterState()
        sessionFilter = ""
        commitFilter(exitAlbum: true)
    }

    // MARK: - 物理文件夹树（Wave5 batch4 / task-18，F1）

    /// 当前 directory 筛选对应的目录（去掉末尾 "/"；nil = 未按目录筛选）。
    public var selectedDirectoryPath: String? {
        DirectoryFilterRule.normalizedFilterPath(filter.directory)
    }

    /// 点击目录树：选中 → 应用 directory 前缀；再次点击同一目录 → 取消筛选。
    ///
    /// 目录点击是明确动作，**立即提交**（directory 属防抖字段，不能等 300ms）；
    /// 前缀由 DirectoryFilterRule 生成（末尾 "/"，避免兄弟目录前缀误命中）。
    public func toggleDirectoryFilter(_ path: String) {
        let normalized = DirectoryFilterRule.normalizedPath(path)
        guard !normalized.isEmpty else { return }
        if DirectoryFilterRule.isSelected(path: normalized, filterPrefix: filter.directory) {
            filter.directory = ""
        } else {
            filter.directory = DirectoryFilterRule.prefix(for: normalized)
        }
        commitFilter(exitAlbum: true)
    }

    /// 清除目录筛选（面包屑的 xmark / 状态条出口）。
    public func clearDirectoryFilter() {
        guard !filter.directory.isEmpty else { return }
        filter.directory = ""
        commitFilter()
    }

    /// 会话筛选变更（复用目录树时）：切到别的工作区后，旧工作区根的目录前缀
    /// 会让结果为 0 张——先清掉不属于新根的前缀，再提交一次查询。
    public func onSessionFilterChanged(folderRoot: String?) {
        if let folderRoot {
            let rootPrefix = DirectoryFilterRule.prefix(for: folderRoot)
            let current = filter.directory.trimmingCharacters(in: .whitespaces)
            if !current.isEmpty, !current.hasPrefix(rootPrefix),
               !DirectoryFilterRule.isSelected(path: folderRoot, filterPrefix: current) {
                filter.directory = ""
            }
        }
        // 相册接口无法应用工作区范围，显式切换工作区时回到按条件查询。
        commitFilter(exitAlbum: true)
    }

    /// 会话和相册不计入高级筛选数字，但无结果时仍需保留清除入口。
    var hasActiveFilters: Bool {
        !sessionFilter.isEmpty || selectedAlbumId != nil || activeFilterCount > 0
    }

    public var activeFilterCount: Int {
        countValues([filter.search, filter.rating, filter.label, filter.status]) + advancedFilterCount
    }

    public var advancedFilterCount: Int {
        countValues([
            filter.keyword, filter.directory, filter.volume, filter.person, filter.personFacet,
            filter.duplicates, filter.recentDays, filter.scene,
            filter.camera, filter.lens, filter.iso, filter.year,
        ]) + (filter.rules.conditions.isEmpty ? 0 : 1)
    }

    private func countValues(_ values: [String]) -> Int {
        values.count { !$0.isEmpty && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    func commitFilter(exitAlbum: Bool = false) {
        debounceTask?.cancel()
        debounceTask = nil
        let leavingAlbum = exitAlbum && selectedAlbumId != nil
        let sessionID = sessionFilter.isEmpty ? nil : sessionFilter
        guard leavingAlbum || filter != committed || sessionID != committedSessionID else { return }
        let criteria = buildLibraryCriteria(filter)
        committed = filter
        guard leavingAlbum || criteria != committedCriteria || sessionID != committedSessionID else { return }
        committedCriteria = criteria
        committedSessionID = sessionID
        // 编辑智能相册规则时只更新草稿，保存后才需要重新查询相册。
        if leavingAlbum { selectedAlbumId = nil }
        guard selectedAlbumId == nil else { return }
        requestNewScope()
    }
}
