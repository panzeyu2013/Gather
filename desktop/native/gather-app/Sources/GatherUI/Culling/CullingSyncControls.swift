import SwiftUI
import GatherProtocol

struct CullingSyncControls: View {
    let viewModel: CullingViewModel
    let isBusy: Bool
    @Binding var pendingAction: PendingCullingAction?
    /// 紧凑工具栏只画图标，避免挤掉范围/布局控件。
    var compact = false

    /// Wave5 batch6 / R6：淘汰红标的确认弹窗（覆盖色标属于有影响的写入，必须显式确认）。
    @State private var showRejectedColorTagConfirm = false
    @State private var handoffMode: CaptureOneHandoffSheet.Mode?

    @Environment(\.languageStore) private var languageStore
    private var l10n: L10n { languageStore?.l10n ?? L10n(language: .zhCN) }

    var body: some View {
        let batch = viewModel.deliveryBatch
        Menu {
            if let batch {
                DeliveryTargetPicker(batch: batch) { target in
                    await viewModel.setDeliveryTarget(target)
                }
                .disabled(isBusy || viewModel.changingDeliveryTarget)
                Divider()
            }
            Button(l10n("立即写入 XMP")) { Task { await viewModel.flush() } }
                .disabled(isBusy)
            Menu {
                Button(l10n("评分")) { pendingAction = .writeback(.rating) }
                Button(l10n("颜色标签")) { pendingAction = .writeback(.colorLabel) }
                // Wave5 / N6：删除「挑片关键词」入口 —— 挑片判断不再用 culling:keep /
                // culling:reject 关键词承载（C1 Load Metadata 会把它吸进自己的词库）。
                // 判断的在线通道是下面的「在 Capture One 中写回判断（变体级）」。
            } label: {
                Label(l10n("写回 XMP…"), systemImage: "square.and.arrow.up")
            }
            .disabled(!hasDecisions || isBusy)
            .help(l10n("把已决策照片的当前评分/色标写回 XMP（挑片关键词不写 XMP，避免污染 C1 词库）"))
            Divider()
            // G10：selectVariants 早已实现（API 有 / UI 无），这里给出唯一 UI 入口。
            // 放在同步菜单里：回 C1 看大图/调色是写回之后的下一步动作。
            Button(l10n("在 Capture One 中显示")) { Task { await viewModel.showInCaptureOne() } }
                .disabled(isBusy)
                .help(l10n("在 Capture One 中选中这些照片；只改变选中，不导入"))
            if viewModel.captureOne is any CaptureOneHandoffBridging {
                Button(l10n("在 Capture One 中写回判断（变体级）…")) { handoffMode = .judgements }
                    .disabled(isBusy || !viewModel.captureOne.c1Installed)
                Button(l10n("交接保留项到 Capture One…")) { handoffMode = .keptAlbum }
                    .disabled(isBusy || !viewModel.captureOne.c1Installed)
            } else {
                Button(l10n("在 Capture One 中写回判断（变体级）")) {
                    Task { await viewModel.writeVariantJudgementsToCaptureOne() }
                }
                .disabled(isBusy)
                .help(l10n("写回星级/色标/保留（keep）到 C1 当前页；C1 无淘汰位（淘汰不写回），跨页请分批"))
            }
            // Wave5 batch6 / R6：C1 没有 reject 位，淘汰用**显式红标约定**表达
            // （只改色标=红，覆盖原色标；不写星级/关键词/pick）。
            Button(l10n(C1RejectedColorTagCopy.menuTitle)) {
                showRejectedColorTagConfirm = true
            }
            .disabled(!hasRejectedPhotos || isBusy)
            .help(hasRejectedPhotos
                  ? l10n("把这些淘汰照片在 C1 里的色标改为红色（覆盖原色标）；不写星级、关键词与 pick")
                  : l10n(C1RejectedColorTagCopy.emptyHint))
            if viewModel.needsReloadAck, (viewModel.syncStatus?.written ?? 0) + (viewModel.syncStatus?.synced ?? 0) > 0 {
                if batch?.reloadable != false {
                    Button(l10n("在 Capture One 中加载元数据")) {
                        Task { await viewModel.reloadCaptureOne(batch: batch) }
                    }
                    .disabled(!viewModel.canLoadMetadata || isBusy)
                    .help(syncLoadHint)
                }
                Button(l10n("我已在 Capture One 手动加载元数据")) {
                    Task { await viewModel.acknowledgeManualReload(batch: batch) }
                }
                .disabled(isBusy)
                .help(l10n("在 Capture One 手动执行 Load Metadata 后点击；记录重载确认，解除确认/结束同步的门禁"))
            }
            if (viewModel.syncStatus?.written ?? 0) > 0 {
                Button(l10n("确认同步")) { Task { await viewModel.confirmSync(batch: batch) } }
                    .disabled(!viewModel.canConfirmSync || isBusy)
                    .help(syncConfirmHint)
            }
            if (viewModel.syncStatus?.failed ?? 0) > 0 {
                Button(l10n("重试失败项")) { pendingAction = .retryFailedWriteback }
                    .disabled(isBusy)
            }
            if (viewModel.syncStatus?.synced ?? 0) > 0 {
                Button(l10n("保留 XMP 并结束")) { pendingAction = .finalizeSync(batch) }
                    .disabled(isBusy || viewModel.needsReloadAck)
                Button(l10n("恢复原 XMP"), role: .destructive) { pendingAction = .cleanup(batch) }
                    .disabled(isBusy || !viewModel.canCleanup || viewModel.needsReloadAck)
                    .help(syncCleanupHint)
            }
            Divider()
            Button(l10n("重置挑片"), role: .destructive) { pendingAction = .reset }
                .disabled(isBusy)
        } label: {
            if compact {
                Image(systemName: "arrow.triangle.2.circlepath")
            } else {
                Label(l10n("同步…"), systemImage: "arrow.triangle.2.circlepath")
            }
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
        .help(viewModel.needsReloadAck ? l10n("先在 Capture One 中 Load Metadata，再返回 Gather 确认同步") : l10n("同步与写回"))
        .accessibilityLabel(l10n("同步与写回"))
        .sheet(item: $handoffMode) { mode in
            if let bridge = viewModel.captureOne as? any CaptureOneHandoffBridging {
                CaptureOneHandoffSheet(viewModel: viewModel, bridge: bridge, mode: mode)
            }
        }
        // 覆盖语义在弹窗正文里写清；标题带张数（用户确认的是"影响多少张"）。
        .confirmationDialog(
            l10n.format(
                C1RejectedColorTagCopy.confirmTitleTemplate,
                max(0, viewModel.rejectedPhotoCount)),
            isPresented: $showRejectedColorTagConfirm,
            titleVisibility: .visible
        ) {
            Button(l10n(C1RejectedColorTagCopy.confirmAction)) {
                Task { await viewModel.markRejectedInCaptureOne() }
            }
            Button(l10n("取消"), role: .cancel) {}
        } message: {
            Text(l10n(C1RejectedColorTagCopy.confirmMessage))
        }
    }

    /// 有淘汰照片才有可写的红标目标（0 时入口禁用并给提示，不让用户点出一个空报告）。
    private var hasRejectedPhotos: Bool {
        viewModel.rejectedPhotoCount > 0
    }

    /// 写回入口可用性：没有已决策照片就没有可写回的计划（服务端会抛 CULLING_NO_DECISIONS）。
    private var hasDecisions: Bool {
        viewModel.decidedPhotoCount > 0
    }

    /// 逐按钮禁用 hint（对齐旧版 c1-sync-controls.ts 的独立 title 提示粒度）。
    private var syncLoadHint: String {
        if viewModel.canLoadMetadata { return l10n("在 Capture One 当前集合中加载本次写回的照片") }
        switch viewModel.syncFlowState() {
        case .synced: return l10n("已完成同步，无需再次加载元数据")
        case .failed: return l10n("存在写入失败项，请先重试")
        case .conflict: return l10n("存在 XMP 冲突，请先裁决")
        default: return l10n("没有可加载的已写入元数据")
        }
    }

    private var syncConfirmHint: String {
        if viewModel.canConfirmSync { return l10n("确认同步") }
        switch viewModel.syncFlowState() {
        case .synced: return l10n("已完成同步")
        default:
            return !viewModel.needsReloadAck
                ? l10n("请先等待写入完成或处理失败项")
                : l10n("请先在 Capture One 中加载元数据，再确认同步")
        }
    }

    private var syncCleanupHint: String {
        viewModel.syncFlowState() == .synced
            ? l10n("已完成清理")
            : l10n("请先加载元数据并确认同步，再执行清理")
    }
}
