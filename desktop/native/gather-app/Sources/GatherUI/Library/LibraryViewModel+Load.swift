// desktop/native/gather-app/Sources/GatherUI/Library/LibraryViewModel+Load.swift
import Foundation
import AppKit
import GatherProtocol

extension LibraryViewModel {

    // MARK: 加载

    func loadIfNeeded() async {
        guard !Task.isCancelled else { return }
        if phase == .loading, !isFetching {
            await load()
        } else if needsInitialSupport {
            // 导航离开可能在照片已显示后取消 SwiftUI 的 .task。返回时只补支持数据。
            await loadSupport(request: beginSupportRead(includeSessions: true))
        }
    }

    func load() async {
        guard !Task.isCancelled else { return }
        let request = beginSupportRead(includeSessions: true)
        if photos.isEmpty { phase = .loading }
        // 先展示照片，避免首屏等待五个辅助查询，也避免它们完成后强制跳回首页。
        await refreshPage(0)
        await loadSupport(request: request)
    }

    private func loadSupport(request: UUID) async {
        await read(\.sessions, request: request) { try await provider.listSessions() }
        await reloadSupport(request: request)
        if !Task.isCancelled, supportReads[\.sessions] == request {
            needsInitialSupport = false
        }
    }

    /// 先登记本轮要读的列表。上一轮即使还卡在照片查询，也不能在稍后覆盖新数据。
    func beginSupportRead(includeSessions: Bool = false) -> UUID {
        let request = beginSupportRead([\.albums, \.assetCandidates, \.metadataOrphans, \.assetVolumes])
        if includeSessions { supportReads[\.sessions] = request }
        return request
    }

    private func beginSupportRead(_ fields: [PartialKeyPath<LibraryViewModel>]) -> UUID {
        let request = UUID()
        for field in fields { supportReads[field] = request }
        return request
    }

    public func reloadSupport() async {
        guard !Task.isCancelled else { return }
        await reloadSupport(request: beginSupportRead())
    }

    func reloadSupport(request: UUID) async {
        await read(\.albums, request: request) { try await provider.listAlbums() }
        await read(\.assetCandidates, request: request) { try await provider.listAssetCandidates() }
        await read(\.metadataOrphans, request: request) { try await provider.listMetadataOrphans() }
        await read(\.assetVolumes, request: request) { try await provider.listAssetVolumes() }
    }

    private func read<Value: Sendable>(
        _ field: ReferenceWritableKeyPath<LibraryViewModel, Value>, request: UUID,
        fetch: () async throws -> Value
    ) async {
        guard !Task.isCancelled, supportReads[field] == request else { return }
        do {
            let result = try await fetch()
            guard !Task.isCancelled, supportReads[field] == request else { return }
            self[keyPath: field] = result
        } catch {
            guard !Task.isCancelled, supportReads[field] == request else { return }
            actionError = CommandError(error)
        }
    }

    /// 智能相册选择沿用 TS 的页码归零和 query key 语义。
    public func selectAlbum(_ albumId: String?) {
        guard selectedAlbumId != albumId else { return }
        guard let albumId else {
            // 退出相册时立即应用正在编辑的草稿，避免先查询一次旧条件。
            commitFilter(exitAlbum: true)
            return
        }
        selectedAlbumId = albumId
        requestNewScope()
    }

    public func createAlbum(name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await performSupportMutation {
            _ = try await self.provider.createAlbum(
                name: trimmed,
                criteria: buildLibraryCriteria(self.filter)
            )
            let request = self.postLibraryChange(\.albums)
            await self.reloadSupport(request: request)
        }
    }

    public func updateSelectedAlbum() async {
        guard let albumId = selectedAlbumId else { return }
        await performSupportMutation {
            try await self.provider.updateAlbum(
                albumId: albumId,
                criteria: buildLibraryCriteria(self.filter)
            )
            let request = self.postLibraryChange(\.albums)
            if self.selectedAlbumId == albumId { await self.refreshPage(0) }
            await self.reloadSupport(request: request)
        }
    }

    /// 删除智能相册（破坏性：删除相册规则本身，不删除照片文件）。
    /// confirmed 由视图确认弹窗注入：true 只能从确认分支到达（见 LibraryView
    /// 的 pendingDeleteAlbum + gatherDestructiveConfirm）。
    public func deleteAlbum(id: String, confirmed: Bool) async {
        await performSupportMutation {
            try await self.provider.deleteAlbum(albumId: id, confirmed: confirmed)
            let request = self.postLibraryChange(\.albums)
            if self.selectedAlbumId == id {
                self.selectAlbum(nil)
                await self.fetchTask?.value
            }
            await self.reloadSupport(request: request)
        }
    }

    /// 关联候选决策（accept = 合并为一个资产；reject = 拒绝/拆分）。
    /// 两者都在命令层受 confirmed 门控，故同样由确认动作注入。
    public func updateCandidate(
        _ candidate: AssetLinkCandidateData,
        accept: Bool,
        confirmed: Bool
    ) async {
        await performSupportMutation {
            try await self.provider.updateAssetCandidate(
                candidateId: candidate.id,
                accept: accept,
                confirmed: confirmed
            )
            let request = self.postLibraryChange(\.assetCandidates, \.assetVolumes)
            await self.refreshPage(0)
            await self.reloadSupport(request: request)
        }
    }

    /// 孤立 XMP 处置。restore（恢复原片）会用备份覆盖照片文件、不可撤销 →
    /// 必须来自确认弹窗；retry/keep 是可逆决策，按下的按钮本身就是用户决定。
    ///
    /// B6b：MetadataAPI 只接收 Confirmed<T>；未确认时在 VM 本地以
    /// METADATA_RESOLVE_ORPHAN_CONFIRM_REQUIRED 拒绝（与旧路由门禁同码），
    /// 不发任何请求、也不伪造确认来源。
    public func resolveOrphan(
        _ orphan: MetadataOrphan,
        action: MetadataOrphanAction,
        confirmed: Bool
    ) async {
        await performSupportMutation {
            guard confirmed else {
                throw GatherError(code: .METADATA_RESOLVE_ORPHAN_CONFIRM_REQUIRED)
            }
            let input = try MetadataResolveOrphanInput(xmpPath: orphan.xmpPath, action: action)
            let remaining = try await self.provider.resolveMetadataOrphan(
                Confirmed(input, source: .userDialog)
            )
            self.supportReads[\.metadataOrphans] = nil
            self.metadataOrphans = remaining
            Self.postMetadataChange()
        }
    }

    /// 只负责让用户选新根目录并返回结果，**不发命令**：调用方拿到新旧根后再弹
    /// 确认（确认文案需要同时写清 oldRoot → newRoot 与影响范围）。
    /// Cut 4 / 4b-2d：VM 没有语言源，面板文案由调用方（带 environment 的页面）
    /// 以显式 l10n 传入——不在 VM 里读进程级语言，也不做 allowlist 例外。
    public func chooseRelinkRoot(with l10n: L10n) async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = l10n("选择新目录")
        // 第三轮审计 F：runModal 会阻塞主线程并开嵌套 runloop（同库其它面板
        // 早已改成 begin）。这里用 async 版本，等待期间界面保持响应。
        let response = await panel.begin()
        guard response == .OK, let url = panel.url else { return nil }
        return url.path
    }

    /// 重新关联存储卷根（破坏性：改写该根下全部文件的路径记录）。
    ///
    /// Wave1：把服务端返回的改写文件数落进 `lastRelink`，页面顶部据此显示
    /// 「已重新关联 N 个文件」/「0 个匹配」——原实现丢弃返回值，用户点完确认
    /// 只能靠"离线计数有没有变"猜结果。
    public func relinkVolume(root oldRoot: String, newRoot: String, confirmed: Bool) async {
        await performSupportMutation {
            let rewritten = try await self.provider.relinkAssetRoot(
                oldRoot: oldRoot,
                newRoot: newRoot,
                confirmed: confirmed
            )
            self.lastRelink = LibraryRelinkOutcome(
                oldRoot: oldRoot, newRoot: newRoot, fileCount: rewritten)
            let request = self.postLibraryChange(\.assetVolumes)
            await self.refreshPage(0)
            await self.reloadSupport(request: request)
        }
    }

    /// 本页发出的事件标识：监听方据此跳过自己触发的刷新（避免自触发重查）。
    public static let changeOrigin = "library"

    /// 写入成功就广播。提前登记需刷新的列表，后续读失败或迟到不影响已完成的写入。
    private func postLibraryChange(_ fields: PartialKeyPath<LibraryViewModel>...) -> UUID {
        let request = beginSupportRead(fields)
        GatherEventCenter.postDomainChange(.library, sessionId: nil, origin: Self.changeOrigin)
        return request
    }

    /// 元数据写成功后的广播（孤立 XMP 处置等 XMP 写回族）。
    private static func postMetadataChange() {
        GatherEventCenter.postDomainChange(.metadata, sessionId: nil, origin: Self.changeOrigin)
    }

    /// 用户取消破坏性操作：写可见文案（不静默 return），且**不发任何命令**。
    public func reportActionCancelled() {
        actionError = CommandError.localized("已取消：未执行任何破坏性操作。")
    }

    private func performSupportMutation(_ operation: @escaping () async throws -> Void) async {
        guard !isSupportBusy else { return }
        isSupportBusy = true
        actionError = nil
        defer { isSupportBusy = false }
        do {
            try await operation()
        } catch {
            actionError = CommandError(error)
        }
    }
}
