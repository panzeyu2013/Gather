// 元数据和模板共用交付状态。C1 回执只解除确认门禁，不会把 written 变为 synced。
import SwiftUI
import GatherProtocol

/// 只依据服务返回的快照决定下一步，无需在前端猜测是否安装了 Capture One。
struct MetadataSyncControls {
    let needsReload: Bool
    let canConfirm: Bool
    let canFinalize: Bool
    let canClean: Bool

    init(_ state: MetadataDeliveryState) {
        let blocked = state.pending > 0 || state.failed > 0 || state.conflict > 0
        needsReload = state.requiresReloadAck && (state.written > 0 || state.synced > 0)
        canConfirm = state.written > 0 && !blocked && !state.requiresReloadAck
        canFinalize = state.synced > 0 && !state.requiresReloadAck
        // 用户明确选择立即清理时允许略过重载，仅处理已确认记录。
        canClean = state.synced > 0
    }
}

/// 对话框显示期间同一批次可能被替换。复核行和时间戳，不能只比较总数。
struct MetadataRemovalRequest {
    enum Action { case finalize, cleanup }
    let action: Action
    let snapshot: MetadataDeliveryState

    func isCurrent(_ latest: MetadataDeliveryState) -> Bool {
        let controls = MetadataSyncControls(latest)
        guard action == .cleanup ? controls.canClean : controls.canFinalize else { return false }
        return latest.batch == snapshot.batch && latest.synced == snapshot.synced && latest.rows == snapshot.rows
    }
}

/// 旧读取不能覆盖后发的命令。命令期间的事件合并为一次补读。
struct MetadataSyncRequests {
    private(set) var isBusy = false
    private var generation = 0
    private var queued = false

    mutating func beginRead() -> Int? {
        guard !isBusy else {
            queued = true
            return nil
        }
        generation &+= 1
        return generation
    }

    func accepts(_ token: Int) -> Bool { token == generation }

    mutating func beginAction() -> Bool {
        guard !isBusy else { return false }
        generation &+= 1
        isBusy = true
        return true
    }

    mutating func endAction() -> Bool {
        isBusy = false
        defer { queued = false }
        return queued
    }
}

struct MetadataSyncBarC1Actions {
    let reload: @MainActor (DeliveryBatch?) async throws -> Void
    let acknowledgeManualLoad: @MainActor (DeliveryBatch?) async throws -> Void
    let setTarget: @MainActor (DeliveryBatch.Target) async throws -> Void
}

extension MetadataSyncBarC1Actions {
    @MainActor init(culling: CullingViewModel) {
        self.init(reload: culling.reloadCaptureOneThrowing,
                  acknowledgeManualLoad: culling.acknowledgeManualReloadThrowing,
                  setTarget: culling.changeDeliveryTarget)
    }
}

struct DeliveryTargetPicker: View {
    let batch: DeliveryBatch
    let change: @MainActor (DeliveryBatch.Target) async -> Void
    @Environment(\.languageStore) private var languageStore
    private var l10n: L10n { languageStore?.l10n ?? L10n(language: .zhCN) }

    var body: some View {
        Picker(l10n("工作区交付目标"), selection: Binding(
            get: { batch.target },
            set: { target in
                guard target != batch.target else { return }
                Task { await change(target) }
            }
        )) {
            Text(l10n("自动（按 Capture One 安装状态）")).tag(DeliveryBatch.Target.automatic)
            Text(l10n("仅文件夹")).tag(DeliveryBatch.Target.folder)
            Text(verbatim: "Capture One").tag(DeliveryBatch.Target.captureOne)
        }
        .pickerStyle(.menu)
        .controlSize(.small)
    }
}

struct KeywordReloadMenu: View {
    let canRunScript: Bool
    let reload: @MainActor (_ acknowledgeOnly: Bool) async -> Void
    @Environment(\.languageStore) private var languageStore
    private var l10n: L10n { languageStore?.l10n ?? L10n(language: .zhCN) }

    var body: some View {
        Menu(l10n("Capture One 重新加载")) {
            if canRunScript {
                Button(l10n("在 Capture One 中加载元数据")) { Task { await reload(false) } }
            }
            Button(l10n("我已在 Capture One 手动加载元数据")) { Task { await reload(true) } }
        }
        .fixedSize()
    }
}

struct MetadataSyncBar: View {
    let sessionId: String
    let api: any MetadataAPI
    let c1Actions: MetadataSyncBarC1Actions?
    @Environment(\.sessionWorkspace) private var workspace

    init(sessionId: String, api: any MetadataAPI, c1Actions: MetadataSyncBarC1Actions? = nil) {
        self.sessionId = sessionId
        self.api = api
        self.c1Actions = c1Actions
    }

    @MainActor var c1ActionsAvailable: Bool { effectiveC1Actions != nil }

    @MainActor private var effectiveC1Actions: MetadataSyncBarC1Actions? {
        if let c1Actions { return c1Actions }
        guard let culling = workspace?.culling, culling.sessionId == sessionId else { return nil }
        return MetadataSyncBarC1Actions(culling: culling)
    }

    var body: some View {
        MetadataSyncPanel(sessionId: sessionId, api: api, c1Actions: effectiveC1Actions)
            .id(sessionId)  // 会话切换时丢弃旧读请求、结果和未确认的弹窗。
    }
}

private struct MetadataSyncPanel: View {
    let sessionId: String
    let api: any MetadataAPI
    let c1Actions: MetadataSyncBarC1Actions?

    @Environment(\.languageStore) private var languageStore
    private var l10n: L10n { languageStore?.l10n ?? L10n(language: .zhCN) }

    @State private var state: MetadataDeliveryState?
    @State private var requests = MetadataSyncRequests()
    @State private var pending: MetadataRemovalRequest?
    @State private var errorText: String?
    @State private var resultText: String?
    @State private var readError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: GatherMetrics.Space.xs) {
            HStack(spacing: GatherMetrics.Space.s) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                Text(l10n("同步与备份"))
                Spacer()
                if let state, MetadataSyncControls(state).canClean {
                    Menu {
                        Button(l10n("立即清理已确认备份"), role: .destructive) {
                            pending = MetadataRemovalRequest(action: .cleanup, snapshot: state)
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(l10n("删除已确认交付的备份与交付记录；XMP 文件保留"))
                    .accessibilityLabel(l10n("清理备份"))
                }
                Button {
                    errorText = nil
                    resultText = nil
                    Task { await refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help(l10n("刷新同步状态"))
                .accessibilityLabel(l10n("刷新同步状态"))
            }
            .font(GatherFont.label)
            .disabled(requests.isBusy)
            if let state {
                if let batch = state.batch, let c1Actions {
                    DeliveryTargetPicker(batch: batch) { target in
                        await perform(readAfter: true) { try await c1Actions.setTarget(target) }
                    }
                    .disabled(requests.isBusy)
                }
                Text(summary(state))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                commands(for: state)
                    .disabled(requests.isBusy)
            } else if readError == nil {
                Text(l10n("读取中…")).font(.caption)
            }
            if let error = readError ?? errorText {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(GatherTheme.errorText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let resultText, readError == nil {
                Text(resultText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            C1PendingJudgementNotice(sessionId: sessionId)
        }
        .padding(.horizontal, GatherMetrics.Space.m)
        .padding(.vertical, GatherMetrics.Space.s)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(GatherTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(GatherTheme.hairline, lineWidth: 1))
        .task { await refresh() }
        .onReceive(GatherEventChannel.c1SyncStatus.publisher) { event in
            guard event == sessionId else { return }
            Task { await refresh() }
        }
        .gatherDestructiveConfirm(
            pending: $pending,
            title: pending?.action == .cleanup ? l10n("清理备份") : l10n("结束同步？"),
            confirmLabel: { $0.action == .cleanup ? l10n("立即清理已确认备份") : l10n("结束并删除备份") },
            confirmRole: { _ in .destructive },
            message: { request in
                if request.action == .cleanup {
                    return l10n.format(
                        "本工作区有 %lld 项已确认交付。将跳过 Capture One 重载检查，立即清理符合条件的交付记录和备份。保留照片和 XMP，备份删除后无法恢复。",
                        request.snapshot.synced)
                }
                return l10n.format(
                    "将结束本工作区的 %lld 项已确认交付并删除相应备份。保留照片、XMP 和其他模块仍在使用的备份。删除后无法恢复。",
                    request.snapshot.synced)
            },
            onConfirm: { request in Task { await remove(request) } },
            onCancel: { _ in resultText = l10n("未确认，已取消清理") })
    }

    @ViewBuilder
    private func commands(for state: MetadataDeliveryState) -> some View {
        let controls = MetadataSyncControls(state)
        if state.failed > 0 || state.conflict > 0 {
            Text(l10n.format("写回失败 %lld 项，冲突 %lld 项。处理后再确认同步。", state.failed, state.conflict))
                .font(.caption)
                .foregroundStyle(GatherTheme.warningText)
                .fixedSize(horizontal: false, vertical: true)
        }
        if controls.needsReload {
            Text(l10n("待 C1 重载"))
                .font(.caption)
                .foregroundStyle(GatherTheme.warningText)
            if let c1Actions {
                if state.batch?.reloadable != false {
                    Button(l10n("在 Capture One 中加载元数据")) {
                        Task { await load(state, c1Actions.reload) }
                    }
                    .gatherButton(.secondary, size: .small)
                    .help(l10n("在 Capture One 当前集合中加载本次写回的照片"))
                }
                Button(l10n("我已在 Capture One 手动加载元数据")) {
                    Task { await load(state, c1Actions.acknowledgeManualLoad) }
                }
                .gatherButton(.secondary, size: .small)
                .help(l10n("在 Capture One 手动执行 Load Metadata 后点击；记录重载确认，解除确认/结束同步的门禁"))
            }
        }
        if controls.canConfirm {
            Button(l10n("确认同步")) { Task { await confirm(state) } }
                .gatherButton(.secondary, size: .small)
        }
        if controls.canFinalize {
            Button(l10n("结束同步")) {
                pending = MetadataRemovalRequest(action: .finalize, snapshot: state)
            }
            .gatherButton(.destructive, size: .small)
            .help(l10n("删除本次写回的备份与交付记录；XMP 文件保留，不会还原"))
        }
    }

    private func summary(_ state: MetadataDeliveryState) -> String {
        let bytes = state.backupBytes
        let size = bytes > 0 ? DisplayDateFormatters.shared.fileSize(bytes) : l10n("0 KB")
        return l10n.format(
            "待写回 %lld · 待确认 %lld · 已确认 %lld · 备份 %@",
            state.pending, state.written, state.synced, size)
    }

    private func refresh() async {
        guard let token = requests.beginRead() else { return }
        do {
            let fetched = try await api.syncState(sessionId)
            guard !Task.isCancelled, requests.accepts(token) else { return }
            if let state, resultText != nil,
               state.batch != fetched.batch || state.requiresReloadAck != fetched.requiresReloadAck || state.rows != fetched.rows {
                resultText = nil
            }
            state = fetched
            readError = nil
            if let first = fetched.notices.first { resultText = noticeText(fetched.notices, first: first) }
        } catch {
            guard !Task.isCancelled, requests.accepts(token) else { return }
            state = nil
            readError = APIErrorPresentation.message(for: error, with: l10n)
        }
    }

    private func perform(readAfter: Bool, _ action: () async throws -> Void) async {
        guard requests.beginAction() else { return }
        errorText = nil
        resultText = nil
        do {
            try await action()
        } catch {
            if let command = error as? CommandError {
                errorText = CommandErrorText.resolve(command, with: l10n)
            } else {
                errorText = APIErrorPresentation.message(for: error, with: l10n)
            }
        }
        if readAfter || errorText != nil { state = nil }
        if requests.endAction() || readAfter || errorText != nil { await refresh() }
    }

    private func load(_ snapshot: MetadataDeliveryState, _ action: @MainActor (DeliveryBatch?) async throws -> Void) async {
        guard MetadataSyncControls(snapshot).needsReload else { return }
        await perform(readAfter: true) { try await action(snapshot.batch) }
    }

    private func confirm(_ snapshot: MetadataDeliveryState) async {
        guard MetadataSyncControls(snapshot).canConfirm else { return }
        await perform(readAfter: false) {
            let reference = try SessionReference(sessionId: sessionId, batch: snapshot.batch)
            let updated = try await api.confirmSync(Confirmed(reference, source: .userDialog))
            postMetadataChange()
            self.state = updated
            if let first = updated.notices.first {
                resultText = noticeText(updated.notices, first: first)
            } else if updated.written == 0 {
                resultText = l10n("已确认同步")
            } else {
                resultText = l10n.format(
                    "仍有 %lld 个文件未结束（共享文件或待确认项），稍后可重试。", updated.written)
            }
        }
    }

    private func remove(_ request: MetadataRemovalRequest) async {
        await perform(readAfter: request.action == .cleanup) {
            let latest = try await api.syncState(sessionId)
            state = latest
            guard request.isCurrent(latest) else {
                resultText = l10n("交付状态已变化。已取消清理，请核对最新状态后重试。")
                return
            }
            switch request.action {
            case .cleanup:
                let summary = try await api.cleanupRetention(Confirmed(
                    MetadataCleanupInput(sessionId: sessionId, ignoreReloadAck: true, batch: request.snapshot.batch), source: .userDialog))
                postMetadataChange()
                resultText = counts(summary.deleted, summary.retained, summary.skipped)
                if let first = summary.errors.first {
                    errorText = l10n.errorText(first)
                    GatherLogger.log("metadata.cleanup errors: \(summary.errors.joined(separator: " | "))", level: .warn)
                }
            case .finalize:
                let reference = try SessionReference(sessionId: sessionId, batch: request.snapshot.batch)
                let updated = try await api.finalizeSync(Confirmed(reference, source: .userDialog))
                postMetadataChange()
                state = updated
                if let first = updated.notices.first {
                    resultText = noticeText(updated.notices, first: first)
                } else if let deleted = updated.finalizedDeleted,
                          let retained = updated.finalizedRetained,
                          let skipped = updated.finalizedSkipped {
                    resultText = counts(deleted, retained, skipped)
                } else if updated.synced == 0 && updated.written == 0 {
                    resultText = l10n("已结束同步（XMP 保留）")
                } else {
                    resultText = l10n.format(
                        "仍有 %lld 个文件未结束（共享文件或待确认项），稍后可重试。", updated.synced + updated.written)
                }
            }
        }
    }

    private func postMetadataChange() {
        GatherEventCenter.postDomainChange(.metadata, sessionId: sessionId, origin: "metadata-sync-bar")
    }

    private func counts(_ deleted: Int, _ retained: Int, _ skipped: Int) -> String {
        l10n.format("已清理 %lld 份交付，保留 %lld，跳过 %lld", deleted, retained, skipped)
    }

    private func noticeText(_ notices: [String], first: String) -> String {
        guard notices.count > 1 else { return first }
        return l10n.format("%@（另有 %lld 条）", first, notices.count - 1)
    }
}
