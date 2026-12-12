// desktop/native/gather-app/Sources/GatherUI/Library/LibraryViewModel+Fetch.swift
import Foundation
import GatherProtocol

extension LibraryViewModel {
    /// 旧范围的照片、页数和分面不能继续在新条件下显示，尤其是新查询失败时。
    /// 同范围的刷新和翻页依然保留可用结果。
    func requestNewScope() {
        page = 0
        total = 0
        photos = []
        facets = []
        phase = .loading
        requestPage(0, refreshFacets: true)
    }

    /// 明确刷新才滚动「最近 N 天」的起点，普通翻页复用原有快照。
    func refreshPage(_ target: Int) async {
        if !committed.recentDays.isEmpty, selectedAlbumId == nil {
            committedCriteria = buildLibraryCriteria(committed)
        }
        await requestPage(target, refreshFacets: true).value
    }

    /// 在用户操作时分配序号。任务可能尚未开始，已发出的请求也可能不响应取消。
    @discardableResult
    func requestPage(_ target: Int, refreshFacets: Bool = false) -> Task<Void, Never> {
        latestRequestID &+= 1
        let id = latestRequestID
        fetchTask?.cancel()
        pendingPage = target
        actionError = nil
        if refreshFacets { facetRevision = nil }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.fetchPage(target, requestID: id)
        }
        fetchTask = task
        return task
    }

    private func fetchPage(_ target: Int, requestID: Int) async {
        defer { if requestID == latestRequestID { pendingPage = nil } }
        guard requestID == latestRequestID, !Task.isCancelled else { return }
        do {
            var index = target
            while true {
                let result = try await queryPage(index)
                guard requestID == latestRequestID, !Task.isCancelled else { return }
                // 其他页面删除照片后，原末页可能已不存在。只向前修正，空库无需再查。
                let last = max(0, result.total - 1) / Self.pageSize
                if index > last, result.total > 0 {
                    index = last
                    pendingPage = index
                    continue
                }
                photos = result.photos
                total = result.total
                page = min(index, last)
                phase = .loaded
                if selectedAlbumId == nil, facetRevision == nil { facetRevision = requestID }
                return
            }
        } catch {
            guard requestID == latestRequestID, !Task.isCancelled else { return }
            if photos.isEmpty && phase != .loaded {
                phase = .failed(CommandError(error))
            } else {
                phase = .loaded
                actionError = CommandError(error)
            }
        }
    }

    private func queryPage(_ index: Int) async throws -> (photos: [GlobalPhotoResult], total: Int) {
        let offset = index * Self.pageSize
        if let selectedAlbumId {
            return try await provider.albumPhotos(albumId: selectedAlbumId, limit: Self.pageSize, offset: offset)
        }
        return try await provider.globalPhotos(
            criteria: committedCriteria, sessionId: committedSessionID, limit: Self.pageSize, offset: offset
        )
    }
}
