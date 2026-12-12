// desktop/native/gather-core/Sources/GatherApplication/Services/Export/ExportService+Plan.swift
// P1-4 收口：ExportService 按角色拆分（纯移动——方法体/错误/事务边界/顺序逐字未改）。
// 角色：输出计划/预览/命名/路径校验/范围过滤/交付指纹（预览与执行共用同一份计划）。
import Foundation
import GatherAnalysis
import GatherPersistence
import GatherProtocol
#if canImport(ImageIO)
import ImageIO
import CoreGraphics
import CoreText
#endif

extension ExportService {

    /// 计划项（内部）：照片 + 解析后的输出名 + 目标 URL + 诊断。
    struct PlannedOutput {
        var photo: PhotoProjectionRow
        /// 相对输出名（含子目录，如 "客户A/2026-11-11/IMG_1.jpg"）：
        /// 预览清单与断点续跑状态都用它。
        var name: String
        var url: URL
        var includesXmp: Bool
        var issue: String?
        /// 文件仍在且有完成记录时，预览可显示它等待续跑校验。
        var willSkip: Bool = false
    }

    /// 计划构建（唯一实现，D09）：预览与执行都调用它，命名规则不可能漂移。
    ///
    /// - Parameters:
    ///   - resumedNames: 断点续跑已确定的目标名（photoId -> **相对路径**，可含子目录）。
    ///   - completedPhotoIds: 已完成的照片（供预览标记，执行仍校验文件内容）。
    ///   - onPlanned: 新确定名字时回调（执行路径借此写入 checkpoint）。
    /// - Returns: 计划项（顺序 = 照片顺序）。
    func buildPlan(
        photos: [PhotoProjectionRow],
        options: ExportOptions,
        sessionName: String,
        destination: URL,
        resumedNames: [String: String],
        completedPhotoIds: Set<String>,
        inspectSources: Bool = true,
        onPlanned: ((String, String) -> Void)? = nil
    ) -> [PlannedOutput] {
        var usedNames = Set<String>()
        var resolved: [String: String] = [:]
        var items: [PlannedOutput] = []
        // Reserve all frozen paths before planning new entries. A clock-based
        // subdirectory or a missing target cannot change an existing assignment.
        for photo in photos {
            guard let name = resumedNames[photo.id], Self.isRelativeOutputName(name),
                  usedNames.insert(Self.outputNameKey(name)).inserted else { continue }
            resolved[photo.id] = name
        }
        // Wave2：一次计划只取一个「现在」——{yyyy}/{MM}/{dd} 与命名 {date}/{time} 同源，
        // 跨午夜执行同一批也不会被拆到两个日期目录。
        let now = Date()
        // P2-12（审计 3）：目标目录**按需枚举一次**建集合，代替逐张照片的多次 fileExists。
        // 无子目录时只枚举顶层 destination（与升级前完全一致）；有子目录时每个出现过的
        // 相对目录各枚举一次，而不是每张照片一次。
        var targetSnapshots: [String: Set<String>] = [:]
        func existingTargets(in subdirectory: String) -> Set<String> {
            if let cached = targetSnapshots[subdirectory] { return cached }
            let directoryURL = subdirectory.isEmpty
                ? destination
                : destination.appendingPathComponent(subdirectory, isDirectory: true)
            let names = Set(
                ((try? FileManager.default.contentsOfDirectory(atPath: directoryURL.path)) ?? [])
                    .map(Self.outputNameKey)
            )
            targetSnapshots[subdirectory] = names
            return names
        }
        // E-3：每次计划一份时间 formatter（循环内复用，不跨线程共享）。
        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "HH-mm-ss"
        for (index, photo) in photos.enumerated() {
            // Wave2：子目录按照片解析（{orig} 是逐张 token）；无规则/解析为空 → ""。
            let resumedName = resolved[photo.id]
            let subdirectory = resumedName.map { ($0 as NSString).deletingLastPathComponent }
                ?? options.subdirectory?.resolved(originalFilename: photo.filename, date: now)
                ?? ""
            let directoryURL = subdirectory.isEmpty
                ? destination
                : destination.appendingPathComponent(subdirectory, isDirectory: true)
            let existingTargets = existingTargets(in: subdirectory)
            let bareName: String
            if let resumedName {
                bareName = (resumedName as NSString).lastPathComponent
            } else {
                let plannedName = resolveName(
                    photo: photo,
                    options: options,
                    counter: (options.naming.counterStart ?? 1) + index,
                    sessionName: sessionName,
                    timeFormatter: timeFormatter, now: now
                )
                bareName = uniqueName(
                    plannedName,
                    usedNames: &usedNames,
                    keyPrefix: subdirectory,
                    directory: directoryURL,
                    existingTargets: existingTargets
                )
            }
            let outputName = subdirectory.isEmpty ? bareName : subdirectory + "/" + bareName
            if outputName != resumedNames[photo.id] { onPlanned?(photo.id, outputName) }
            let outputURL = destination.appendingPathComponent(outputName)
            // Identical shared sidecars can be reused. A different sidecar is a
            // conflict even when the primary filenames have different extensions.
            var includesXmp = false
            var issue = inspectSources ? sourceIssue(for: photo.filepath) : nil
            if inspectSources, options.includeXmp, sidecarExists(forSource: photo.filepath) {
                switch destinationSidecarState(sourcePath: photo.filepath, outputURL: outputURL) {
                case .absent:
                    includesXmp = issue == nil
                case .identical:
                    break
                case .conflicting:
                    issue = issue ?? ExportServiceError.xmpConflict.description
                }
            }
            items.append(PlannedOutput(
                photo: photo,
                name: outputName,
                url: outputURL,
                includesXmp: includesXmp,
                issue: issue,
                // P2-2（审计 3）：已完成且文件仍在的续跑项会被跳过并计成功，
                // 不能标成「导出时会失败」。
                willSkip: issue == nil && resumedName != nil && completedPhotoIds.contains(photo.id)
                    && existingTargets.contains(Self.outputNameKey(bareName))
            ))
        }
        return items
    }

    /// 源文件可执行性诊断（D09/P2-9 审计 3）：nil = 可正常导出。
    /// 用错误码枚举的 description，而不是裸字符串——改名/删码能被编译器发现。
    private func sourceIssue(for path: String) -> String? {
        guard FileManager.default.fileExists(atPath: path) else {
            return ExportServiceError.sourceMissing(path).description
        }
        guard FileManager.default.isReadableFile(atPath: path) else {
            return ExportServiceError.sourceUnreadable(path).description
        }
        return nil
    }

    /// 目标同名 .xmp 的状态（P1-3 审计 3）。
    private enum SidecarState {
        case absent
        case identical
        case conflicting
    }

    private func destinationSidecarState(sourcePath: String, outputURL: URL) -> SidecarState {
        let sourceSidecar = sidecarURL(forSource: sourcePath)
        let destinationSidecar = outputURL.deletingPathExtension().appendingPathExtension("xmp")
        do {
            guard try FileVersion.existing(at: destinationSidecar.path) != nil else { return .absent }
            let data = try Data(contentsOf: sourceSidecar)
            return try Self.matchesExportSidecar(data, at: destinationSidecar) ? .identical : .absent
        } catch {
            return .conflicting
        }
    }

    func sidecarURL(forSource path: String) -> URL {
        URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("xmp")
    }

    /// 统一输出计划（D09）：预览与执行必须描述同一份产物。
    ///
    /// 命名完全复用执行路径的同一套规则（resolveName + 重名后缀），因此这里的
    /// outputName 就是执行时会写出的名字；sidecar 只按源侧真实存在计数（与
    /// copyXMPIfPresent 的判定一致）；源文件不可读时给出逐项诊断而不是静默 0 字节。
    public func outputPlan(
        sessionId: String,
        options: ExportOptions,
        resumedNames: [String: String] = [:],
        completedPhotoIds: Set<String> = []
    ) throws -> [ExportPreviewFile] {
        let photos = try filteredPhotos(sessionId: sessionId, options: options)
        let sessionName = try sessionRepo.get(id: sessionId)?.name ?? sessionId
        let destination = URL(fileURLWithPath: options.destination).standardizedFileURL
        // 与 execute 调用同一个 buildPlan：名字、sidecar 判定、诊断三项都不会漂移。
        let built = buildPlan(
            photos: photos,
            options: options,
            sessionName: sessionName,
            destination: destination,
            resumedNames: resumedNames,
            completedPhotoIds: completedPhotoIds
        )
        return built.map { item in
            let sourceURL = URL(fileURLWithPath: item.photo.filepath)
            let size = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)
                .map { Int($0.int64Value) } ?? 0
            return ExportPreviewFile(
                photoId: item.photo.id,
                filename: item.photo.filename,
                fileSize: size,
                outputName: item.name,
                format: options.format.rawValue,
                includesXmp: item.includesXmp,
                issue: item.issue,
                // 转码输出（jpeg/tiff）无法在不解码的情况下精确预测体积：按估算标注。
                isSizeEstimate: options.format != .original,
                willSkip: item.willSkip
            )
        }
    }

    /// 预览（D09）。
    ///
    /// - Parameters:
    ///   - resumedNames / completedPhotoIds: 断点续跑基线。传入后预览展示的就是
    ///     续跑执行**实际会写**的名字（否则只能按"全新交付"计算，遇到已存在的
    ///     目标文件会显示改名后缀，而真正的续跑会复用旧名）。
    public func preview(
        sessionId: String,
        options: ExportOptions,
        resumedNames: [String: String] = [:],
        completedPhotoIds: Set<String> = []
    ) throws -> ExportPreview {
        try validate(options)
        try assertDestinationOutsideSource(sessionId: sessionId, destination: options.destination)
        // D09：计划描述输出（目标名/格式/sidecar/逐项诊断），不再是源文件清单。
        let files = try outputPlan(
            sessionId: sessionId,
            options: options,
            resumedNames: resumedNames,
            completedPhotoIds: completedPhotoIds
        )
        let total = files.reduce(0) { $0 + $1.fileSize }
        // P1-2（审计 3）：按**目标 sidecar 路径去重**计数。
        // RAW/JPEG 兄弟变体共享同一个 c.xmp：两个输出名不同、sidecar 目标却是同一个，
        // 旧实现直接 filter{includesXmp}.count 会把物理文件数多算一个。
        let sidecarTargets = Set(
            files.filter { $0.includesXmp }.map { file in
                URL(fileURLWithPath: file.outputName).deletingPathExtension().path
            }
        )
        let sidecars = sidecarTargets.count
        return ExportPreview(
            totalFiles: files.count,
            totalSizeBytes: total,
            freeSpaceBytes: freeSpace(at: options.destination),
            files: files,
            photoCount: files.count,
            sidecarCount: sidecars,
            physicalFileCount: files.count + sidecars,
            issueCount: files.filter { $0.issue != nil }.count
        )
    }

    /// 源侧是否存在与照片同名的 sidecar（与 copyXMPIfPresent 的判定保持一致）。
    /// sidecar 版本（问题 1）：不存在 = "none"；存在 = 毫秒 mtime + size。
    /// 只做一次 stat，但足以让「改了 XMP」变成新交付。
    func sidecarVersion(forSource path: String) -> String {
        let sidecar = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("xmp")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: sidecar.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let mtime = attributes[.modificationDate] as? Date else { return "none" }
        return "\(Int64(mtime.timeIntervalSince1970 * 1000)):\(size)"
    }

    // MARK: - Validation and planning

    func validate(_ options: ExportOptions) throws {
        guard !options.destination.isEmpty else { throw ExportServiceError.destinationInvalid }
        guard options.destination.hasPrefix("/") else { throw ExportServiceError.destinationAbsoluteRequired }
        let destination = URL(fileURLWithPath: options.destination).standardizedFileURL.path
        guard destination != "/" else { throw ExportServiceError.destinationRootForbidden }
        guard ExportFormat.allCases.contains(options.format) else { throw ExportServiceError.formatInvalid }
        if let policy = options.variantPolicy, !ExportVariantPolicy.allCases.contains(policy) {
            throw ExportServiceError.variantPolicyInvalid
        }
        if options.format == .original, options.maxDimension != nil || options.watermark != nil {
            throw ExportServiceError.originalTransformNotAllowed
        }
        // P0-5 / Wave1：色彩空间/DPI/输出锐化同样要求重编码 —— 「保持原格式」
        // 是字节复制，不能同时携带这些转换。参数面用 EXPORT_PARAMS_INVALID
        //（原码文案只提到尺寸/水印，避免给用户一条与操作不符的提示）。
        if options.format == .original,
           options.colorSpace != nil || options.dpi != nil || options.sharpening != nil {
            throw GatherError(code: .EXPORT_PARAMS_INVALID, params: ["field": "outputSpec"])
        }
        if let dpi = options.dpi, dpi < 1 || dpi > 2400 {
            throw GatherError(code: .EXPORT_PARAMS_INVALID, params: ["field": "dpi"])
        }
        if let sharpening = options.sharpening {
            // 半径/强度都必须有限且落在可实现区间：NaN/Inf 会让模糊窗口计算崩。
            guard sharpening.radius.isFinite, sharpening.radius >= 0.1, sharpening.radius <= 10,
                  sharpening.intensity.isFinite,
                  sharpening.intensity >= 0, sharpening.intensity <= 2 else {
                throw GatherError(code: .EXPORT_PARAMS_INVALID, params: ["field": "sharpening"])
            }
        }
        guard !options.naming.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ExportServiceError.namingEmpty
        }
        if options.naming.pattern.contains("/") || options.naming.pattern.contains("\\") || options.naming.pattern.contains("\0") {
            throw ExportServiceError.namingInvalidCharacters
        }
        if let quality = options.quality, quality.rounded() != quality || quality < 1 || quality > 100 {
            throw ExportServiceError.qualityInvalid
        }
        if let maxDimension = options.maxDimension, maxDimension < 1 {
            throw ExportServiceError.maxDimensionInvalid
        }
        if let start = options.naming.counterStart, start < 0 {
            throw ExportServiceError.startIndexInvalid
        }
        if let watermark = options.watermark {
            guard watermark.opacity.isFinite, watermark.opacity >= 0, watermark.opacity <= 1 else {
                throw ExportServiceError.watermarkOpacityInvalid
            }
            switch watermark.type {
            case .text:
                guard !watermark.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ExportServiceError.watermarkTextEmpty
                }
                if let fontSize = watermark.fontSize,
                   !fontSize.isFinite || fontSize < 1 || fontSize > 1000 {
                    throw ExportServiceError.watermarkFontSizeInvalid
                }
            case .image:
                // Wave2：logo PNG 合成 —— 文件/可解码性/版式参数都在这里前置校验，
                // 不让「跑到第 200 张才发现 logo 路径错」变成整批失败。
                try validateWatermarkImage(watermark)
            }
        }
        // Wave2：输出子目录规则（未知 token / 绝对路径 / 路径穿越 / 空段）。
        if let subdirectory = options.subdirectory,
           let reason = ExportSubdirectory.validationReason(for: subdirectory.template) {
            throw GatherError(
                code: .EXPORT_PARAMS_INVALID,
                params: ["field": "subdirectory.template", "reason": reason])
        }
    }

    /// 图片水印校验（Wave2）：logo 必须存在/可读/ImageIO 能解码，版式参数在区间内。
    ///
    /// 失败统一用 EXPORT_PARAMS_INVALID + field/reason：GatherErrorCode 是
    /// GatherProtocol 的穷尽枚举（本任务不改它），专用码要动 Core.swift 与
    /// ErrorCodeContractTests；有了专用码再换即可（字段级 params 已带够诊断）。
    private func validateWatermarkImage(_ watermark: ExportWatermark) throws {
        let path = watermark.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            throw invalidExportParam(field: "watermark.imagePath", reason: "empty")
        }
        guard FileManager.default.fileExists(atPath: path) else {
            throw invalidExportParam(field: "watermark.imagePath", reason: "missing")
        }
        guard FileManager.default.isReadableFile(atPath: path) else {
            throw invalidExportParam(field: "watermark.imagePath", reason: "unreadable")
        }
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0 else {
            throw invalidExportParam(field: "watermark.imagePath", reason: "notAnImage")
        }
        #endif
        if let scale = watermark.imageScale,
           !scale.isFinite || scale < 0.02 || scale > 1 {
            throw invalidExportParam(field: "watermark.imageScale", reason: "outOfRange")
        }
        if let margin = watermark.imageMargin,
           !margin.isFinite || margin < 0 || margin > 0.25 {
            throw invalidExportParam(field: "watermark.imageMargin", reason: "outOfRange")
        }
    }

    private func invalidExportParam(field: String, reason: String) -> GatherError {
        GatherError(
            code: .EXPORT_PARAMS_INVALID,
            params: ["field": field, "reason": reason])
    }

    func assertDestinationOutsideSource(sessionId: String, destination: String) throws {
        guard let session = try sessionRepo.get(id: sessionId) else { throw ExportServiceError.sessionNotFound }
        guard !session.sourcePath.isEmpty else { return }
        let dest = try MoveJournal.canonicalPath(destination)
        let source = try MoveJournal.canonicalPath(session.sourcePath)
        if dest == source || isPathInside(dest, source) {
            throw ExportServiceError.destinationInsideSession
        }
    }

    /// 导出范围内的照片：预览、确认张数、实际写出的文件**唯一**的范围来源
    /// （F04：三处必须同源，不允许 UI 自己算一份）。
    ///
    /// 范围语义：
    /// - scope == .session：工作区全部照片（排除 status == "removed" 的记录，保持原行为）；
    /// - scope == .filtered：**保留片**——挑片决策为 keep 的照片。挑片决策的唯一真相源是
    ///   culling_decisions（见 CullingDecisionRepo 头注），这里只读它，不读镜像列；
    /// - scope == .selected：原生端没有跨页选择集契约，显式拒绝而不是静默降级成整个工作区
    ///   （静默降级正是 F04 要修的那类「承诺与结果不符」）。
    /// 交付身份指纹（审查 D01）：完整输出参数 + 本次实际参与导出的照片集合。
    ///
    /// 用途是把「同一次交付的断点续跑」与「一次新的交付」分开：
    /// - 指纹相同 → 复用同一任务身份，允许继承已完成清单（跳过已写文件 = 真续跑）；
    /// - 指纹不同（改命名/格式/尺寸/水印/XMP/范围/目录，或照片集合变化）→
    ///   全新交付身份，**不得**继承旧的 destinations / completedPhotoIds。
    ///
    /// 旧实现只用工作区级 dedupeKey（export.execute:<session>）：任务仓库把最近一次
    /// 终态任务的 checkpoint 补齐到新任务上，于是改了命名或开启 XMP 后，执行器看到
    /// 旧 photoId 已完成且旧文件仍在，直接算成功——用户拿到 exported=1，
    /// 却既没有新名字的文件，也没有新要求的 .xmp。
    public func deliveryFingerprint(sessionId: String, options: ExportOptions) throws -> String {
        try deliveryFingerprint(sessionId: sessionId, options: options, namingDate: Date())
    }

    /// Job creation can use the time-based name to distinguish fresh requests.
    /// Resume identity covers the recipe and sources, with the actual names
    /// supplied by the original plan.
    func deliveryFingerprint(sessionId: String, options: ExportOptions, namingDate: Date) throws -> String {
        let photos = try filteredPhotos(sessionId: sessionId, options: options)
        let sessionName = try sessionRepo.get(id: sessionId)?.name ?? sessionId
        // 必须是**规范化**编码：.sortedKeys 固定键序（同一请求必须恒得同一串，
        // 否则真续跑永远复用不了完成记录——有不变量断言守着）。
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let optionsJSON = String(decoding: try encoder.encode(options), as: UTF8.self)
        // F4（审计 1）：把「命名的求值输入」与「源内容身份」也纳入指纹。
        // 旧实现只有 options + photoId：
        //  (a) 命名含 {date}/{time}/{session}：隔天或改会话名后用同一预设再导会被判成
        //      同一次交付 → 继承 completedPhotoIds 且文件仍在 → 一个新文件都不写却报成功；
        //  (b) 源文件在 Capture One 里改过（photoId/选项都没变）同样被跳过，目标目录里
        //      留的还是旧内容。
        // 这里用「本次会算出的输出名（未做重名唯一化，因此不依赖目录当前内容）」
        // 覆盖 {date}/{time}/{session}，用照片行里的 checksum/size/mtime 覆盖源内容变化
        // ——都取自已有数据，不额外多做一次全量 stat。
        var rows: [String] = []
        rows.reserveCapacity(photos.count)
        // E-3 闭环（第二轮验证）：指纹路径同样每请求跑一次全量循环，
        // 这里也复用一份 formatter（局部量，不跨线程）。
        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "HH-mm-ss"
        // Wave2：{yyyy}/{MM}/{dd} 与子目录 token 都取同一个「现在」，指纹稳定。
        for (index, photo) in photos.enumerated() {
            let planned = resolveName(
                photo: photo,
                options: options,
                counter: (options.naming.counterStart ?? 1) + index,
                sessionName: sessionName,
                timeFormatter: timeFormatter, now: namingDate
            )
            let subdirectory = options.subdirectory?
                .resolved(originalFilename: photo.filename, date: namingDate) ?? ""
            // 问题 5（第三轮审查）：原为字面量 "(photo.id)"（漏插值），不同照片会
            // 产生相同指纹 → 任务去重身份碰撞。同时补 sidecar 版本（问题 1）：源 XMP 变了
            // 必须形成**新交付**，否则续跑会沿用旧元数据。
            rows.append("\(photo.id)|\(photo.checksum)|\(photo.checksumFileSize)|\(photo.checksumFileMtimeMs)|\(planned)|\(subdirectory)|\(sidecarVersion(forSource: photo.filepath))")
        }
        let payload = [optionsJSON, sessionName, rows.joined(separator: "\n")].joined(separator: "\n---\n")
        return SHA256.hash(Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func filteredPhotos(sessionId: String, options: ExportOptions) throws -> [PhotoProjectionRow] {
        // P0 / A1：已移出工作区的照片不属于任何导出范围（它们在 _rejects，
        // 用户明确淘汰过；继续导出会让"移出=排除"的承诺失效）。
        func exportable(_ photo: PhotoProjectionRow) -> Bool {
            photo.status != "removed" && PhotoVisibility.isVisible(archivedAt: photo.archivedAt)
        }
        let scoped: [PhotoProjectionRow]
        switch options.scope {
        case .session:
            scoped = try photoRepo.getBySessionProjection(sessionId: sessionId).filter(exportable)
        case .filtered:
            let photos = try photoRepo.getBySessionProjection(sessionId: sessionId)
            let keptPhotoIds = try reports.keptPhotoIds(sessionId: sessionId)
            scoped = photos.filter { exportable($0) && keptPhotoIds.contains($0.id) }
        case .selected:
            // P2-1：只有显式选择才允许导出“所选照片”，且每个 ID 必须属于
            // 本会话、可见、非 removed；空/越界/未知 ID 一律显式失败。
            guard let requested = options.selectedPhotoIds, !requested.isEmpty else {
                throw GatherError(code: .EXPORT_PARAMS_INVALID, params: ["field": "selectedPhotoIds"])
            }
            let ids = Set(requested)
            guard ids.count <= 20_000 else {
                throw GatherError(code: .EXPORT_PARAMS_INVALID, params: ["field": "selectedPhotoIds"])
            }
            let selected = try photoRepo.getBySessionProjection(sessionId: sessionId, photoIds: ids)
                .filter(exportable)
            guard selected.count == ids.count else {
                throw GatherError(code: .EXPORT_PARAMS_INVALID, params: ["field": "selectedPhotoIds"])
            }
            // Use ID order to keep legacy {seq} assignments for explicit selections.
            scoped = selected.sorted { $0.id < $1.id }
        }
        let policy = options.variantPolicy ?? .preferred
        if policy == .all { return scoped }

        // RAW 判定复用全仓唯一真相源 AssetRepo.rawExtensions：media_type 分类、
        // RAW+JPEG 配对候选、相似度逻辑资产折叠（PhotoAssets）与图库/挑片的代表行
        // （PhotoRepo.preferredRowOrderSQL）全部引用本清单。此处原先内联的第三份
        // 字面量已漂移：.eip/.mef/.kdc/.mrw/.erf 被判成非 RAW（.preferred 误选
        // JPEG），.gpr/.raw/.rwl/.sr2 被判成 RAW（选出全仓其余规则都不承认的
        // "RAW"，且 RAWDecoder 也不支持这些扩展名 → jpeg/tiff 转换直接失败）。
        let rawExtensions = PhotoFileTypes.rawExtensions
        let jpegExtensions: Set<String> = [".jpg", ".jpeg"]
        // 组顺序 = 导入序（资产首次出现），与 TS 的 Map 插入序一致。Swift
        // Dictionary 的遍历顺序随进程哈希种子变化，直接遍历 .values 会让
        // {counter} 命名与导出计划每次运行都不同（counter = counterStart + 计划下标）。
        var groups: [String: [PhotoProjectionRow]] = [:]
        var assetOrder: [String] = []
        for photo in scoped {
            let key = photo.assetId ?? photo.id
            if groups[key] == nil { assetOrder.append(key) }
            groups[key, default: []].append(photo)
        }
        // 扩展名取法与上方原实现逐字相同（URL.pathExtension 去前导点后补 '.'，
        // 无扩展名 → 空串），只把「表」换成共享清单。
        let extensionWithDot: (String) -> String = { filename in
            let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
            return ext.isEmpty ? "" : ".\(ext)"
        }
        return assetOrder.compactMap { key -> PhotoProjectionRow? in
            guard let variants = groups[key] else { return nil }
            // policy == .all 已被上方早退覆盖，故这里只有三个可达分支
            //（原 switch 的 .all 分支不可达，已删除）。
            if policy == .raw {
                return variants.first { rawExtensions.contains(extensionWithDot($0.filename)) }
            }
            if policy == .jpeg {
                return variants.first { jpegExtensions.contains(extensionWithDot($0.filename)) }
            }
            return variants.first { rawExtensions.contains(extensionWithDot($0.filename)) }
                ?? variants.first { jpegExtensions.contains(extensionWithDot($0.filename)) }
                ?? variants.first
        }
    }

    /// - Parameter timeFormatter: 每次**计划**一份（E-3 性能审计）：旧实现每张照片
    ///   新建 DateFormatter（1 万张 × 3 遍交付 ≈ 3 万个）。仍不跨线程共享，
    ///   保持原先「静态 formatter 有数据竞争」的修复意图。
    private func resolveName(
        photo: PhotoProjectionRow,
        options: ExportOptions,
        counter: Int,
        sessionName: String,
        timeFormatter: DateFormatter? = nil,
        now: Date = Date()
    ) -> String {
        let filename = URL(fileURLWithPath: photo.filename).lastPathComponent
        let ext = URL(fileURLWithPath: filename).pathExtension
        let base = sanitize(URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent)
        let session = sanitize(sessionName)
        var pattern = options.naming.pattern
        if pattern.contains("{date}") {
            let dateFormat = options.naming.dateFormat ?? "YYYY-MM-DD"
            let dateString = dateFormat
                .replacingOccurrences(of: "YYYY", with: String(Calendar.current.component(.year, from: now)))
                .replacingOccurrences(of: "MM", with: String(format: "%02d", Calendar.current.component(.month, from: now)))
                .replacingOccurrences(of: "DD", with: String(format: "%02d", Calendar.current.component(.day, from: now)))
            pattern = pattern.replacingOccurrences(of: "{date}", with: dateString)
        }
        // {time} 固定 HH-mm-ss（24h 制）：localizedString(.medium) 在 12h locale
        // 下产出 "3-45-30 PM"（含空格 + AM/PM），与 ExportView 预览的 HH-mm-ss
        // 不符。与 TS 的差异：TS 两端统一 24h 制，此处对齐该语义。
        // 审计 P1：静态 DateFormatter 被 worker 线程（并发导出）与主线程共用
        // 存在数据竞争，改为函数内新建（格式化成本可忽略）。
        if pattern.contains("{time}") {
            let formatter = timeFormatter ?? DateFormatter()
            formatter.dateFormat = "HH-mm-ss"
            pattern = pattern.replacingOccurrences(of: "{time}", with: formatter.string(from: now))
        }
        pattern = pattern.replacingOccurrences(of: "{counter}", with: String(format: "%04d", counter))
        pattern = pattern.replacingOccurrences(of: "{original}", with: base)
        // Older UI versions exposed {filename}; keep it as a compatibility
        // alias so an existing saved preset never exports a literal token.
        pattern = pattern.replacingOccurrences(of: "{filename}", with: base)
        pattern = pattern.replacingOccurrences(of: "{session}", with: session)
        let targetExt = options.format == .jpeg ? "jpg" : options.format == .tiff ? "tiff" : ext
        return "\(pattern).\(targetExt.isEmpty ? "jpg" : targetExt)"
    }

    /// 重名唯一化。
    /// - Parameters:
    ///   - keyPrefix: 子目录前缀（Wave2）：占位键 = 前缀 + 文件名，等价于按目录唯一化；
    ///     无子目录时是空串，行为与升级前完全一致。
    ///   - directory: 该文件所在的目标目录（写入实时 fallback 查询用）。
    ///   - existingTargets: 目标目录的**快照**（P2-12 审计 3：一次枚举代替逐名
    ///     fileExists）。nil 时退回实时查询（调用方没有目录快照的场景）。
    private func uniqueName(
        _ input: String,
        usedNames: inout Set<String>,
        keyPrefix: String,
        directory: URL,
        existingTargets: Set<String>? = nil
    ) -> String {
        let url = URL(fileURLWithPath: input)
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)"
        var candidate = input
        var index = 2
        func key(_ name: String) -> String {
            Self.outputNameKey(keyPrefix.isEmpty ? name : keyPrefix + "/" + name)
        }
        func targetTaken(_ name: String) -> Bool {
            if let existingTargets { return existingTargets.contains(Self.outputNameKey(name)) }
            return FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
        }
        while usedNames.contains(key(candidate)) || targetTaken(candidate) {
            candidate = "\(base)_\(index)\(ext)"
            index += 1
        }
        usedNames.insert(key(candidate))
        return candidate
    }

    private static func outputNameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func isRelativeOutputName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("\u{0}") && name.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// - Parameter canonicalRoot: 目标目录的 canonical 路径（E-3：旧实现每个文件都
    ///   重新解析一次符号链，1 万张 ≈2 万次 resolvingSymlinksInPath，而目录是常量）。
    func assertDestinationPath(_ url: URL, canonicalRoot: String) throws {
        let candidate = try MoveJournal.canonicalPath(url.path)
        let root = canonicalRoot
        guard candidate == root || isPathInside(candidate, root) else { throw ExportServiceError.exportPathInvalid }
    }

    private func isPathInside(_ candidate: String, _ directory: String) -> Bool {
        let candidateComponents = URL(fileURLWithPath: candidate).pathComponents
        let directoryComponents = URL(fileURLWithPath: directory).pathComponents
        guard candidateComponents.count > directoryComponents.count else { return false }
        return Array(candidateComponents.prefix(directoryComponents.count)) == directoryComponents
    }

    private func sanitize(_ value: String) -> String {
        let replaced = value.replacingOccurrences(of: "[<>:\"/\\\\|?*]", with: "_", options: .regularExpression)
        return URL(fileURLWithPath: replaced).lastPathComponent
    }

    private func freeSpace(at path: String) -> Int {
        var url = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
            url.deleteLastPathComponent()
        }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage.map(Int.init) ?? -1
    }
}
