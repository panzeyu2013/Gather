// The handoff preview lets the photographer verify the destination and select exact C1 variants.
import SwiftUI
import GatherProtocol

struct CaptureOneHandoffSheet: View {
    enum Mode: String, Identifiable {
        case judgements
        case keptAlbum

        var id: Self { self }
    }

    let viewModel: CullingViewModel
    let bridge: any CaptureOneHandoffBridging
    let mode: Mode

    @AppStorage private var storedDocumentID: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.languageStore) private var languageStore
    @State private var documents: [CaptureOneHandoffDocument] = []
    @State private var documentID: String?
    @State private var photos: [C1VariantWritebackItem] = []
    @State private var preview: CaptureOneHandoffPreview?
    @State private var choices: [Int: String] = [:]
    @State private var allowPartial = false
    @State private var albumName = ""
    @State private var isBusy = false
    @State private var isWriting = false
    @State private var result: CaptureOneHandoffResult?
    @State private var error: CommandError?

    init(viewModel: CullingViewModel, bridge: any CaptureOneHandoffBridging, mode: Mode) {
        self.viewModel = viewModel
        self.bridge = bridge
        self.mode = mode
        _storedDocumentID = AppStorage(CaptureOneHandoffDocument.bindingKey(sessionId: viewModel.sessionId))
    }

    private var l10n: L10n { languageStore?.l10n ?? L10n(language: .zhCN) }
    private var document: CaptureOneHandoffDocument? { documents.first { $0.id == documentID } }
    private var targets: [CaptureOneHandoffTarget] { preview?.targets(for: photos, choices: choices) ?? [] }
    private var action: CaptureOneHandoffAction {
        mode == .keptAlbum
            ? .createAlbum(name: albumName.trimmingCharacters(in: .whitespacesAndNewlines))
            : .writeJudgements
    }

    var body: some View {
        let targetCount = targets.count
        VStack(alignment: .leading, spacing: GatherMetrics.Space.m) {
            Text(mode == .keptAlbum
                 ? l10n("交接保留项到 Capture One")
                 : l10n("写回 Capture One 变体"))
                .font(GatherFont.cardTitle)
            HStack {
                Picker(l10n("目标文档"), selection: $documentID) {
                    Text(l10n("选择 Capture One 文档")).tag(nil as String?)
                    ForEach(documents) { document in
                        Text(document.name + " (" + document.path + ")").tag(Optional(document.id))
                    }
                }
                Button(l10n("刷新文档")) { Task { await refreshDocuments() } }
                    .gatherButton(.secondary)
            }
            .disabled(isBusy)

            if mode == .keptAlbum {
                LabeledContent(l10n("相册名称")) {
                    TextField(l10n("相册名称"), text: $albumName)
                        .labelsHidden()
                }
                .disabled(isBusy || result != nil)
                Text(l10n("范围为整个工作区的保留照片。相册添加的是 Capture One 变体引用。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let preview {
                previewContent(preview, targetCount: targetCount)
            }
            if let error {
                Text(CommandErrorText.resolve(error, with: l10n))
                    .foregroundStyle(GatherTheme.error)
                    .textSelection(.enabled)
            }
            if let result {
                resultContent(result)
            }

            HStack {
                if isBusy {
                    ProgressView().controlSize(.small)
                }
                Button(l10n("预检变体")) { Task { await prepare() } }
                    .gatherButton(.secondary)
                    .disabled(isBusy || document == nil)
                Spacer()
                Button(l10n("关闭")) { dismiss() }
                    .gatherButton(.secondary)
                    .disabled(isWriting)
                Button(mode == .keptAlbum ? l10n("创建相册并选中") : l10n("写回判断")) {
                    Task { await apply() }
                }
                .gatherButton(.primary)
                .disabled(!canApply(targetCount: targetCount))
            }
        }
        .padding(GatherMetrics.Space.l)
        .frame(minWidth: 660, idealWidth: 720)
        .interactiveDismissDisabled(isWriting)
        .onChange(of: documentID) { _, _ in clearPreview() }
        .task {
            albumName = l10n("Gather 选片")
            await refreshDocuments()
        }
    }

    private func canApply(targetCount: Int) -> Bool {
        guard !isBusy, preview != nil, result == nil, document != nil else { return false }
        if case .createAlbum(let name) = action, name.isEmpty { return false }
        return targetCount > 0 && (allowPartial || targetCount == photos.count)
    }

    private func previewContent(_ preview: CaptureOneHandoffPreview, targetCount: Int) -> some View {
        let missing = preview.variants.count { $0.isEmpty }
        let unresolved = preview.variants.indices.count { index in
            preview.variants[index].count > 1 && choices[index] == nil
        }
        return VStack(alignment: .leading, spacing: GatherMetrics.Space.s) {
            Text(l10n.format("Capture One 集合「%@」中可交接 %lld/%lld 张", preview.collectionName, targetCount, photos.count))
                .font(.headline)
            if missing > 0 {
                Text(l10n.format("%lld 张不在目标集合中。可在 Capture One 切换集合后重新预检。", missing))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if unresolved > 0 {
                Text(l10n.format("%lld 张照片需要选择具体的 Capture One 变体。", unresolved))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: GatherMetrics.Space.s) {
                    ForEach(photos.indices, id: \.self) { index in
                        variantRow(index: index, variants: preview.variants[index])
                    }
                }
            }
            .frame(minHeight: 84, idealHeight: 270, maxHeight: 315)
            .disabled(isBusy || result != nil)
            if missing + unresolved > 0 {
                Toggle(l10n("仅交接已确定变体的照片"), isOn: $allowPartial)
                    .disabled(isBusy || result != nil)
            }
        }
    }

    private func variantRow(index: Int, variants: [CaptureOneHandoffVariant]) -> some View {
        let photo = photos[index]
        return HStack {
            VStack(alignment: .leading) {
                Text(URL(fileURLWithPath: photo.photoPath).lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(photo.photoPath)
                if mode == .judgements {
                    let color = C1ColorTagMapping.label(for: photo.colorTag) ?? .none
                    HStack {
                        Text(l10n.format("写回 %lld 星 · %@", photo.rating, CullingDisplayFormat.title(color, with: l10n)))
                        if photo.pick == true { Text(l10n("保留")) }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: GatherMetrics.Space.m)
            if variants.count > 1 {
                Picker(l10n("Capture One 变体"), selection: $choices[index]) {
                    Text(l10n("选择变体")).tag(nil as String?)
                    ForEach(variants) { variant in
                        Text(variantLabel(variant)).tag(Optional(variant.id))
                    }
                }
                .labelsHidden()
                .accessibilityLabel(l10n("Capture One 变体"))
            } else if let variant = variants.first {
                Text(variantLabel(variant)).foregroundStyle(.secondary)
            } else {
                Text(l10n("未找到")).foregroundStyle(.secondary)
            }
        }
    }

    private func variantLabel(_ variant: CaptureOneHandoffVariant) -> String {
        let label = C1ColorTagMapping.label(for: variant.colorTag) ?? .none
        return l10n.format("变体 %lld · %lld 星 · %@", variant.position, variant.rating, CullingDisplayFormat.title(label, with: l10n))
    }

    @ViewBuilder
    private func resultContent(_ result: CaptureOneHandoffResult) -> some View {
        switch result {
        case .judgements(let written, let unconfirmed):
            Text(l10n.format("已核验 %lld 个判断写回，%lld 个未确认。", written, unconfirmed.count))
            if !unconfirmed.isEmpty {
                Text(unconfirmed.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "\n"))
                    .font(.caption)
                    .lineLimit(4)
                    .textSelection(.enabled)
                    .help(unconfirmed.joined(separator: "\n"))
            }
        case .album(let name, let matched, let companions, let selectionConfirmed):
            Text(selectionConfirmed
                 ? l10n.format("已在 Capture One 相册「%@」中选中 %lld 个目标变体。", name, matched)
                 : l10n.format("相册「%@」中匹配到 %lld 个目标变体。请在 Capture One 检查选中状态。", name, matched))
            if selectionConfirmed, companions > 0 {
                Text(l10n.format("相册还包含 %lld 个同组变体，当前选中的是本次交接目标。", companions))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func clearPreview() {
        preview = nil
        photos = []
        choices = [:]
        allowPartial = false
        result = nil
    }

    private func refreshDocuments() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        error = nil
        clearPreview()
        documents = []
        do {
            documents = try await bridge.handoffDocuments()
            let saved = storedDocumentID
            documentID = documents.first { $0.id == saved }?.id
            if documentID == nil, saved == nil, documents.count == 1 {
                documentID = documents.first?.id
            }
            if documents.isEmpty {
                error = .localized("请先在 Capture One 打开目标 Session 或 Catalog。")
            } else if saved != nil, documentID == nil {
                error = .localized("上次绑定的 Capture One 文档未打开，请打开它或选择新的目标。")
            }
        } catch {
            documentID = nil
            self.error = (error as? CommandError) ?? CommandError(error)
        }
    }

    private func prepare() async {
        guard !isBusy, let document else { return }
        isBusy = true
        defer { isBusy = false }
        error = nil
        clearPreview()
        do {
            let items = try await viewModel.captureOneHandoffItems(keptOnly: mode == .keptAlbum)
            guard !items.isEmpty else {
                error = .localized("当前范围没有可交接的照片。")
                return
            }
            let snapshot = try await bridge.previewHandoff(document: document, paths: items.map(\.photoPath))
            storedDocumentID = document.id
            photos = items
            preview = snapshot
        } catch {
            self.error = (error as? CommandError) ?? CommandError(error)
        }
    }

    private func apply() async {
        let targets = self.targets
        guard canApply(targetCount: targets.count), let document, let preview else { return }
        let action = self.action
        isBusy = true
        isWriting = true
        defer {
            isBusy = false
            isWriting = false
        }
        error = nil
        do {
            result = try await bridge.performHandoff(
                document: document, collectionID: preview.collectionID, targets: targets, action: action)
        } catch {
            self.error = (error as? CommandError) ?? CommandError(error)
            self.preview = nil
        }
    }
}
