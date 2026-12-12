// desktop/native/gather-app/Sources/GatherUI/Library/LibraryView.swift
// Phase 3.2 Library（全局图库）：SwiftUI 页面（宿主内经 GatherProtocol 端口访问）。
// TS 源: desktop/src/renderer/pages/Library/index.tsx（筛选面板/工具栏/卡片网格/分页）
//
// 原生化改造（仅视图层）：
// - 删除内容区自绘头部（eyebrow + 26pt 大标题 + 副标题）：标题/副标题交给窗口 chrome；
// - 搜索、工作区筛选、清除/刷新全部收进内容区的筛选 surface（不进窗口 toolbar，
//   否则右侧 inspector 打开时会横跨内容列与检查器）；
// - 「更多筛选」手搓展开 → 系统 DisclosureGroup；筛选字段走 LabeledContent 标签列；
// - 自绘卡片底 / 描边 / 悬停态 → .gatherCard() 分组容器；
// - 空态 / 无结果 / 加载失败 → GatherEmptyState（品牌空态）+ 重试/清除筛选出口；
// - 排版走系统文本样式（计数、文件名、状态不再是 10pt footnote），
//   颜色一律语义色（去掉自造 hex 星级色与红底白字离线角标）。
//
// Cut 4 / 4c-2j：940 行 -> 6 文件（行为不变）。本文件只保留页面壳：8 个 @State
// （高级筛选展开、相册名、4 个破坏性确认目标、重新关联、jobProgress 去抖 Task）
// + @SceneStorage（检查器可见性）+ 嵌套 PendingRelink + 页面装配/接线 + #Preview。
// 筛选/搜索面板在 +Filters，右侧支持能力检查器在 +Support，
// 状态行/内容/网格/分页在 +Content，照片卡在 LibraryCardView。接线顺序
// （onChange search -> onChange sessionFilter -> inspector -> task
// -> onReceive domainChanged/jobTerminal/jobProgress）保持不变。
import SwiftUI
import AppKit
import GatherProtocol

package struct LibraryView: View {
    @Bindable var viewModel: LibraryViewModel
    /// Cut 4 / 4a-2c：删除 isActive——页面按目的地条件构建，存在即可见；
    /// 隐藏页不再存在，事件刷新无需二次门控。
    let onOpenSession: (String) -> Void
    /// 打开具体照片（N07）：点击卡片必须打开**那张照片**，而不是只打开它所属
    /// 工作区的控制中心——跨工作区搜索命中一张照片后，目标本身才是用户要的。
    let onOpenPhoto: (String, String) -> Void
    /// 文件夹树右键「用此目录新建工作区…」：传当前目录绝对路径。默认 no-op，
    /// 便于预览/独立测试；生产由 RootView 注入（切工作台 + 预填新建表单目录）。
    let onCreateWorkspace: @MainActor (String) -> Void
    /// 文件夹树右键「摄取到此工作区…」（确认后触发）：传
    /// (sessionId, 工作区 sourcePath, 要摄取的目录绝对路径)。默认 no-op。
    let onIngestFolder: @MainActor (String, String, String) -> Void

    package init(
        viewModel: LibraryViewModel,
        onOpenSession: @escaping (String) -> Void = { _ in },
        onOpenPhoto: @escaping (String, String) -> Void = { _, _ in },
        onCreateWorkspace: @escaping @MainActor (String) -> Void = { _ in },
        onIngestFolder: @escaping @MainActor (String, String, String) -> Void = { _, _, _ in }
    ) {
        self.viewModel = viewModel
        self.onOpenSession = onOpenSession
        self.onOpenPhoto = onOpenPhoto
        self.onCreateWorkspace = onCreateWorkspace
        self.onIngestFolder = onIngestFolder
    }

    /// Cut 4 / 4a-3b-2b：语言源由外壳经 environment 下发（RootView）。
    @Environment(\.languageStore) private var languageStore
    var l10n: L10n { languageStore?.l10n ?? L10n(language: .zhCN) }

    /// 需要刷新本页支持数据（相册/关联候选/孤立 XMP/离线卷）的域。
    private static let refreshDomains: Set<GatherChangeDomain> = [
        .duplicates, .metadata, .culling, .library,
    ]

    @State var showAdvancedFilters = false
    /// 右侧「资料库」检查器（相册 / 资产关联 / 孤立 XMP / 离线卷）。
    ///
    /// 这四块是**目录级管理功能**，和「浏览照片」不是同一件事。参考 Bridge 的
    /// 右栏（Collections / Metadata）与 Capture One 的 Library 工具页：
    /// 内容永远留在中央，管理选项进侧面板。旧版把它们做成四张横向卡片压在
    /// 网格上方，既占掉三分之一屏高，又和照片浏览混在一条视线上。
    ///
    /// macOS 14 起 `.inspector` 是系统 API，工具栏的显示/隐藏按钮由系统提供，
    /// 宽度由系统记忆；可见性用 @SceneStorage 按页记忆——跨导航重建 / 新窗口
    /// 都保持（参考 darktable 各视图独立存储面板可见性）。
    @SceneStorage("library.inspectorVisible") private var showInspector = true
    @State var albumName = ""
    /// 破坏性动作的待确认项（非空即弹确认；取消不发命令）。
    @State var pendingDeleteAlbum: SmartAlbumData?
    @State var pendingAcceptCandidate: AssetLinkCandidateData?
    @State var pendingRejectCandidate: AssetLinkCandidateData?
    @State var pendingRelink: PendingRelink?
    /// 「恢复原片」确认的目标（不可逆覆盖操作）。
    @State var pendingRestoreOrphan: MetadataOrphan?
    /// 「摄取到此工作区」的待确认目标（非空即弹确认；取消不发命令）。
    @State var pendingIngestFolder: PendingIngestFolder?

    /// 待确认的重新关联：oldRoot → newRoot 由用户选目录后填充。
    struct PendingRelink: Equatable {
        let oldRoot: String
        let newRoot: String
    }

    /// 「摄取到此工作区」确认项：确认后才把目录交给外壳执行摄取。
    /// 张数在摄取计划阶段才知道，确认文案只描述"复制/登记、不改源目录"。
    struct PendingIngestFolder: Equatable {
        let sessionId: String
        let sessionSourcePath: String
        let workspaceName: String
        let folderPath: String
        let folderName: String
    }
    /// jobProgress 去抖 Task 保留在 View（Cut 4 / 4c-2j 显式决策）：它只服务
    /// 本页这一处事件接线，生命周期与页面一致；VM 的 scheduleEventRefresh 已有
    /// 500ms 合并窗口，搬进 VM 会叠成两层去抖，且 viewModel 替换/页面销毁时的
    /// 取消语义需要重建。保持 @State 所有权 = 现有隔离与取消语义不变。
    @State private var jobProgressDebounceTask: Task<Void, Never>?

    let columns = [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: GatherMetrics.Space.m)]

    /// 空库且没有筛选条件时，不显示筛选 / 状态条，让空态成为首屏唯一焦点。
    private var showsBrowseChrome: Bool {
        !(viewModel.phase == .loaded
          && viewModel.photos.isEmpty
          && !viewModel.isFetching && !viewModel.hasActiveFilters)
    }

    /// 卷重连结果文案：0 个匹配是**需要用户注意**的结果（多为一根目录选错），
    /// 不能和成功混为一句话。
    private func relinkNoticeText(_ relink: LibraryRelinkOutcome) -> String {
        if relink.fileCount > 0 {
            return l10n.format(
                "已重新关联 %lld 个文件：%@",
                relink.fileCount,
                "\(relink.oldRoot) → \(relink.newRoot)")
        }
        return l10n.format(
            "已更新根目录映射，但新目录下没有匹配到文件：%@",
            "\(relink.oldRoot) → \(relink.newRoot)")
    }

    // MARK: - 物理文件夹树（Wave5 batch4 / task-18，F1）

    /// 目录树的根 = 当前筛选工作区的 sourcePath。
    ///
    /// 全局图库没有"当前会话"；用户通过既有的「工作区」筛选选中一个工作区后，
    /// 左栏的文件夹树才有唯一根。未选工作区 / 历史空根会话 → nil（面板给空态）。
    var folderTreeRootPath: String? {
        guard !viewModel.sessionFilter.isEmpty,
              let session = viewModel.sessions.first(where: { $0.id == viewModel.sessionFilter }),
              !session.sourcePath.isEmpty else { return nil }
        return session.sourcePath
    }

    /// 目录树头部显示的会话名（可选）。
    var folderTreeSessionName: String? {
        guard !viewModel.sessionFilter.isEmpty else { return nil }
        return viewModel.sessions.first { $0.id == viewModel.sessionFilter }?.name
    }

    /// 纯映射（测试直接驱动）：目录右键 → 待确认的摄取上下文。
    ///
    /// 未选工作区 / 空路径 / 目录就是工作区根 → nil（不弹确认、不发请求）。
    static func pendingIngestFolder(
        sessionId: String,
        workspaceRoot: String?,
        workspaceName: String?,
        folderPath: String
    ) -> PendingIngestFolder? {
        let id = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, let workspaceRoot else { return nil }
        let root = DirectoryFilterRule.normalizedPath(workspaceRoot)
        let folder = DirectoryFilterRule.normalizedPath(folderPath)
        guard !root.isEmpty, !folder.isEmpty, folder != root else { return nil }
        let fallbackName = (root as NSString).lastPathComponent
        let folderName = (folder as NSString).lastPathComponent
        let name = (workspaceName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return PendingIngestFolder(
            sessionId: id,
            sessionSourcePath: root,
            workspaceName: name.isEmpty ? fallbackName : name,
            folderPath: folder,
            folderName: folderName.isEmpty ? folder : folderName)
    }

    /// 面板发起「摄取到此工作区…」：解析当前工作区并弹确认（真正执行在外壳）。
    /// internal（非 private）：+Content 的 host 装配在另一个文件里调用。
    func requestIngestFolder(_ folderPath: String) {
        let workspaceName = viewModel.sessions
            .first { $0.id == viewModel.sessionFilter }?.name
        guard let pending = Self.pendingIngestFolder(
            sessionId: viewModel.sessionFilter,
            workspaceRoot: folderTreeRootPath,
            workspaceName: workspaceName,
            folderPath: folderPath
        ) else {
            viewModel.actionError = CommandError.localized(l10n("无法摄取：目录或工作区无效"))
            return
        }
        pendingIngestFolder = pending
    }

    /// 窗口副标题：加载完成后显示库存摘要，避免固定营销句占满标题栏。
    private var browseSubtitle: String {
        guard viewModel.phase == .loaded else {
            return l10n("以同一逻辑照片为单位，跨工作区浏览、筛选和管理。")
        }
        return l10n.format(
            "%lld 张逻辑照片 · %lld 个工作区",
            viewModel.total,
            viewModel.sessions.count
        )
    }

    package var body: some View {
        VStack(spacing: 0) {
            if let error = viewModel.actionError {
                NativeBanner(
                    text: l10n.format("操作失败：%@", CommandErrorText.resolve(error, with: l10n)),
                    onDismiss: { viewModel.actionError = nil }
                )
                    .padding(.horizontal, GatherMetrics.Layout.pageGutter)
                    .padding(.top, GatherMetrics.Space.m)
                    .transition(.opacity)
            }
            // Wave1：卷重连结果（成功）单独一条语义色横幅；错误仍走上面的
            // actionError 通道，两条不抢同一行。
            if let relink = viewModel.lastRelink {
                NativeBanner(
                    text: relinkNoticeText(relink),
                    color: GatherTheme.success,
                    onDismiss: { viewModel.lastRelink = nil }
                )
                .padding(.horizontal, GatherMetrics.Layout.pageGutter)
                .padding(.top, GatherMetrics.Space.m)
                .transition(.opacity)
            }
            // 空库且无筛选时，筛选条 / 状态条不占首屏：只留一个整页空态。
            if showsBrowseChrome {
                filterBar
                Divider()
                statusBar
            }
            content
        }
        .gatherAnimatePresence(viewModel.actionError != nil || viewModel.lastRelink != nil)
        // 页面 chrome：frame / 表面 / 标题 / 副标题统一由 GatherPage 骨架提供。
        .gatherPage(title: l10n("全局图库"), subtitle: browseSubtitle)
        // Wave5 batch8（task-32）：文件夹树「摄取到此工作区」的确认弹窗。
        // 摄取会复制/登记照片到工作区（不改源目录），确认后才交给外壳执行。
        .gatherDestructiveConfirm(
            pending: $pendingIngestFolder,
            title: l10n("摄取到此工作区"),
            confirmLabel: { _ in l10n("开始摄取") },
            message: { pending in
                l10n.format(
                    "将把「%@」中的照片复制并登记到工作区「%@」；不改动源目录中的文件。",
                    pending.folderName,
                    pending.workspaceName)
            },
            onConfirm: { pending in
                // 落到 MainActor 上执行（确认弹窗回调本身不是 @Sendable 契约）。
                let sessionId = pending.sessionId
                let sourcePath = pending.sessionSourcePath
                let folder = pending.folderPath
                Task { @MainActor in
                    onIngestFolder(sessionId, sourcePath, folder)
                }
            },
            onCancel: { _ in }
        )
        // 文件名搜索：内容区搜索框（不用 .searchable toolbar 形态）。
        // 打开右侧 inspector 时，系统 toolbar search 会横跨内容列 + 检查器；
        // 搜索属于照片内容，必须留在内容列内，和筛选项待在同一个 surface 里。
        .onChange(of: viewModel.filter.search) { _, _ in viewModel.onFilterChanged() }
        .onChange(of: viewModel.sessionFilter) { _, _ in
            // Wave5 batch4：切换工作区时清掉不属于新根的目录前缀（否则切过去 0 张）。
            viewModel.onSessionFilterChanged(folderRoot: folderTreeRootPath)
        }
        // 右侧检查器：目录级管理功能。内容区回到「筛选 + 网格」两件事。
        .inspector(isPresented: $showInspector) {
            libraryInspector
                // 与 Culling/Gallery 对齐（A3）：理想列宽会计入承载视图最小宽度，
                // 320 会在最小窗口下挤压主内容区。
                .inspectorColumnWidth(min: GatherChromeMetrics.inspectorMinWidth, ideal: GatherChromeMetrics.inspectorIdealWidth, max: GatherChromeMetrics.inspectorWideMaxWidth)
        }
        .task {
            if viewModel.phase == .loading {
                await viewModel.load()
            }
        }
        .refreshOnDomainEvents(
            Self.refreshDomains,
            excludingOrigin: LibraryViewModel.changeOrigin,
            debounce: .zero
        ) {
            // 只刷新本次变更可能影响的支持子域 + 当前页（不重置筛选/页码）。
            viewModel.scheduleEventRefresh()
        }
        .refreshOnJobTerminal(debounce: .zero) {
            // 终态已包含最后一帧的进度，取消排队中的进度刷新。
            jobProgressDebounceTask?.cancel()
            viewModel.scheduleEventRefresh()
        }
        .onDisappear { jobProgressDebounceTask?.cancel() }
        .onReceive(GatherEventChannel.jobProgress.publisher) { event in
            guard event.job.type == .metadataScan else { return }
            let viewModel = viewModel
            jobProgressDebounceTask?.cancel()
            jobProgressDebounceTask = Task { [weak viewModel] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                viewModel?.scheduleEventRefresh()
            }
        }
    }
}

#if DEBUG
#Preview("Library · 全局图库") {
    PreviewFactory.libraryPage()
}
#endif
