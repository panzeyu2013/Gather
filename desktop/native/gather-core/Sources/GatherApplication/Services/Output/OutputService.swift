// desktop/native/gather-core/Sources/GatherApplication/Services/Output/OutputService.swift
// 整套交付：逐配方导出 → 可选联系表 → 可选画廊 → manifest。纯编排，不做图像处理。
//
// 约定：
// - 每个配方独立走 ExportService.execute（它自带断点续跑与覆盖回滚），失败不阻断其它配方；
// - 配方目标目录在开始前统一解析（占位符/绝对化/同名冲突检测），冲突显式报错；
// - 联系表与画廊只用**导出产物**（失败/缺文件不入册），保证客户看到的就是交付的东西；
// - isCancelled 在配方之间、联系表/画廊之前检查，取消尽快生效。
import Foundation
import CoreGraphics
import GatherProtocol

public struct OutputProgress: Equatable, Sendable {
    public var recipeIndex: Int
    public var recipeCount: Int
    public var recipeName: String
    public var current: Int
    public var total: Int

    public init(
        recipeIndex: Int, recipeCount: Int, recipeName: String, current: Int, total: Int
    ) {
        self.recipeIndex = recipeIndex
        self.recipeCount = recipeCount
        self.recipeName = recipeName
        self.current = current
        self.total = total
    }
}

public enum OutputServiceError: Error, Equatable, CustomStringConvertible, CodedError {
    case noRecipes
    case invalidRoot(String)
    case invalidDestination(String)
    case recipeConflict(String)
    case manifestFailed(String)

    /// P1：码必须来自 `GatherErrorCode`（CodedError 契约：只能返回已登记码）。
    /// 旧实现写裸字面量，改错一个字符不会有任何门禁拦下，UI 直接退化成「未知错误」。
    public var code: GatherErrorCode {
        switch self {
        case .noRecipes: .OUTPUT_NO_RECIPES
        case .invalidRoot: .OUTPUT_ROOT_INVALID
        case .invalidDestination: .OUTPUT_DESTINATION_INVALID
        case .recipeConflict: .OUTPUT_RECIPE_CONFLICT
        case .manifestFailed: .OUTPUT_MANIFEST_FAILED
        }
    }

    public var description: String {
        switch self {
        case .noRecipes: code.rawValue
        case .invalidRoot(let reason): code.rawValue + ": " + reason
        case .invalidDestination(let reason): code.rawValue + ": " + reason
        case .recipeConflict(let name): code.rawValue + ": " + name
        case .manifestFailed(let reason): code.rawValue + ": " + reason
        }
    }
}

public final class OutputService: @unchecked Sendable {
    private let exportService: ExportService
    /// 交付展示元数据，由装配者提供查询实现。
    let presentationSource: any OutputPresentationSource

    public init(
        exportService: ExportService,
        presentationSource: any OutputPresentationSource
    ) {
        self.exportService = exportService
        self.presentationSource = presentationSource
    }

    /// 逐配方执行。失败只记在该配方的 errors 里，不中断后续配方与 manifest。
    public func run(
        input: OutputRunInput,
        runId: String? = nil,
        isCancelled: () -> Bool = { false },
        resume: [String: OutputRecipeResume] = [:],
        onRecipeResume: ((String, OutputRecipeResume) -> Void)? = nil,
        persistRecipeResume: ((String, OutputRecipeResume) throws -> Void)? = nil,
        onProgress: ((OutputProgress) -> Void)? = nil
    ) throws -> OutputRunSummary {
        guard !input.recipes.isEmpty else { throw OutputServiceError.noRecipes }
        guard !input.destinationRoot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              input.destinationRoot.hasPrefix("/") else {
            throw OutputServiceError.invalidRoot(input.destinationRoot)
        }
        let requestedRoot = URL(fileURLWithPath: input.destinationRoot).standardizedFileURL
        try FileManager.default.createDirectory(at: requestedRoot, withIntermediateDirectories: true)
        let root = URL(fileURLWithPath: try MoveJournal.canonicalPath(requestedRoot.path), isDirectory: true)
        let runId = runId ?? UUID().uuidString.lowercased()
        let createdAt = ISO8601DateFormatter().string(from: Date())
        let destinations = try resolveDestinations(
            recipes: input.recipes, root: root, sessionId: input.sessionId)
        let manifestPath = root.appendingPathComponent("manifest-\(runId).json").path

        var results: [OutputRecipeResult] = []
        var didCancel = false
        // 取消也必须留下「已交付了什么」的记录：成片已经写盘，没有 manifest
        // 就无法审计/续跑。
        defer {
            if didCancel {
                let partial = OutputRunSummary(
                    runId: runId, sessionId: input.sessionId, manifestPath: manifestPath,
                    createdAt: createdAt, recipes: results, cancelled: true)
                do {
                    try writeManifest(partial, to: manifestPath)
                } catch {
                    GatherLogger.log("partial manifest failed after cancel", level: .warn)
                }
            }
        }
        for (index, recipe) in input.recipes.enumerated() {
            if isCancelled() { didCancel = true; throw CancellationError() }
            let destination = destinations[index]
            let options = ExportOptions(
                scope: input.scope,
                selectedPhotoIds: input.selectedPhotoIds,
                variantPolicy: .preferred,
                format: recipe.format,
                quality: recipe.quality,
                maxDimension: recipe.maxDimension,
                // Wave2：配方级输出子目录规则（token 模板）逐字段透传；解析/校验在
                // ExportService.validate + buildPlan 里（预览与执行同源）。
                subdirectory: recipe.subdirectory,
                // P0-5 / Wave1：配方里的输出规格（色彩空间/DPI/输出锐化）逐字段透传，
                // 否则配方编辑器写入的参数在交付链路上是死字段。
                colorSpace: recipe.colorSpace,
                dpi: recipe.dpi,
                sharpening: recipe.sharpening,
                tiffCompression: recipe.format == .tiff ? .lzw : nil,
                watermark: recipe.watermark,
                naming: recipe.naming,
                // includeMetadata 目前等价于“把源 sidecar 随成片带过去”，
                // 不能作为死字段：否则批量交付默认 includeXmp=false 会丢 caption/关键词。
                includeXmp: recipe.includeXmp || recipe.includeMetadata,
                destination: destination)
            var recipeResult = OutputRecipeResult(
                recipeId: recipe.id, name: recipe.name, destination: destination,
                exported: 0, failed: 0, skipped: 0)
            var written: [(photoId: String, url: URL, name: String)] = []
            var artifactFiles: [OutputFileEntry] = []
            // Register the current recipe even when building a derived artifact
            // is interrupted. Photos were already installed at this point.
            defer {
                recipeResult.files = written.compactMap { output in
                    guard FileManager.default.fileExists(atPath: output.url.path) else { return nil }
                    return Self.fileEntry(at: output.url, name: output.name)
                } + artifactFiles
                if didCancel { recipeResult.errors.append("cancelled") }
                results.append(recipeResult)
            }

            let sourceDigest = try? exportService.deliveryFingerprint(
                sessionId: input.sessionId, options: options, namingDate: Date(timeIntervalSince1970: 0))
            let recipeFingerprint = Self.recipeFingerprint(
                recipe: recipe, scope: input.scope, sourceDigest: sourceDigest ?? "")
            let seed = resume[recipe.id].flatMap { previous -> OutputRecipeResume? in
                guard sourceDigest != nil else { return nil }
                if previous.recipeFingerprint == recipeFingerprint { return previous }
                // Older checkpoints included the current naming date. Accept
                // them only if their original fingerprint still matches.
                guard previous.publicationID == nil,
                      let legacy = try? exportService.deliveryFingerprint(
                          sessionId: input.sessionId, options: options),
                      previous.recipeFingerprint == Self.recipeFingerprint(
                          recipe: recipe, scope: input.scope, sourceDigest: legacy)
                else { return nil }
                return previous
            }
            let accumulator = OutputResumeAccumulator(
                recipeId: recipe.id, seed: seed, recipeFingerprint: recipeFingerprint,
                publicationID: seed?.publicationID ?? runId + ":" + recipeFingerprint,
                emit: onRecipeResume)
            let persist: (() throws -> Void)? = persistRecipeResume.map { save in
                { try save(recipe.id, accumulator.snapshot()) }
            }
            let resumeState = NativeExportResumeState(
                destinations: accumulator.destinations,
                completedPhotoIds: accumulator.completed,
                sidecarVersions: accumulator.versions,
                fileDigests: accumulator.digests,
                publicationID: accumulator.publicationID,
                onPlanned: { photoId, name in accumulator.planned(photoId, name) },
                onPlanReady: { accumulator.flush() },
                onFileVerified: { photoId, digest in accumulator.digests[photoId] = digest },
                onCompleted: { photoId, version in accumulator.completedPhoto(photoId, version) },
                persistCheckpoint: persist)
            do {
                let result = try exportService.execute(
                    sessionId: input.sessionId,
                    options: options,
                    runId: runId,
                    onProgress: { progress in
                        onProgress?(OutputProgress(
                            recipeIndex: index, recipeCount: input.recipes.count,
                            recipeName: recipe.name,
                            current: progress.current, total: progress.total))
                    },
                    resume: resumeState, shouldCancel: isCancelled,
                    onWritten: { photoId, url in
                        // Wave2：子目录规则下，manifest 的 name 必须是**相对配方目录**
                        // 的路径（否则同一批交付里两个子目录的同名文件在清单上重名）。
                        written.append((
                            photoId: photoId, url: url,
                            name: Self.relativeOutputName(url: url, destination: destination)))
                    })
                recipeResult.exported = result.exported
                recipeResult.failed = result.failed
                recipeResult.skipped = result.skipped
                recipeResult.errors += result.errors
            } catch where error is CancellationError || error is JobCancelledError {
                recipeResult.exported = written.count
                didCancel = true
                throw CancellationError()
            } catch let error as ExportCheckpointError {
                throw error
            } catch {
                recipeResult.exported = written.count
                recipeResult.failed = 1
                recipeResult.errors.append(String(describing: error))
            }
            accumulator.flush()
            if isCancelled() {
                didCancel = true
                throw CancellationError()
            }

            let outputs = written.filter { FileManager.default.fileExists(atPath: $0.url.path) }
            let presentations = loadPresentations(
                sessionId: input.sessionId, outputs: outputs, errors: &recipeResult.errors)
            recipeResult.metadataMissing = presentations.metadataMissing

            let recipeGallery = recipe.gallery ?? input.gallery
            if recipe.artifacts.contains(.gallery), let gallery = recipeGallery {
                if outputs.isEmpty {
                    recipeResult.errors.append("gallery: no exported files")
                } else {
                    do {
                        let built = try makeGallery(
                            presentations: presentations, destination: destination,
                            gallery: gallery, isCancelled: isCancelled)
                        recipeResult.galleryPath = built.indexPath
                        recipeResult.galleryItems = built.itemCount
                        recipeResult.gallerySkipped = built.skipped
                        artifactFiles.append(Self.fileEntry(
                            at: URL(fileURLWithPath: built.indexPath), name: "gallery/index.html"))
                    } catch is CancellationError {
                        didCancel = true
                        throw CancellationError()
                    } catch {
                        recipeResult.errors.append("gallery: " + String(describing: error))
                    }
                }
            }
            if isCancelled() {
                didCancel = true
                throw CancellationError()
            }

            let recipeContactSheet = recipe.contactSheet ?? input.contactSheet
            if recipe.artifacts.contains(.contactSheet), let sheet = recipeContactSheet {
                if outputs.isEmpty {
                    recipeResult.errors.append("contact sheet: no exported files")
                } else {
                    do {
                        let built = try makeContactSheet(
                            presentations: presentations, destination: destination,
                            sheet: sheet, isCancelled: isCancelled)
                        recipeResult.contactSheetPath = built.path
                        recipeResult.contactSheetFailedImages = built.failedImages
                        let url = URL(fileURLWithPath: built.path)
                        artifactFiles.append(Self.fileEntry(at: url, name: url.lastPathComponent))
                    } catch is CancellationError {
                        didCancel = true
                        throw CancellationError()
                    } catch {
                        recipeResult.errors.append("contact sheet: " + String(describing: error))
                    }
                }
            }
            if isCancelled() {
                didCancel = true
                throw CancellationError()
            }
        }

        var manifestError: String?
        let summary = OutputRunSummary(
            runId: runId, sessionId: input.sessionId, manifestPath: manifestPath,
            createdAt: createdAt, recipes: results)
        do {
            try writeManifest(summary, to: manifestPath)
        } catch {
            // 成片已经全部写出：manifest 失败只降级为警告，不把交付判成失败。
            manifestError = String(describing: error)
            GatherLogger.log("output manifest failed: \(manifestError ?? "")", level: .warn)
        }
        return OutputRunSummary(
            runId: summary.runId, sessionId: summary.sessionId,
            manifestPath: summary.manifestPath, createdAt: summary.createdAt,
            recipes: summary.recipes, manifestError: manifestError)
    }

    // MARK: - 目标目录解析

    /// 占位符：{session} 会话 id、{recipe} 配方名、{date} yyyy-MM-dd、{time} HHmmss。
    static func expandPlaceholders(
        _ template: String, sessionId: String, recipeName: String, date: Date = Date()
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: date)
        formatter.dateFormat = "HHmmss"
        let time = formatter.string(from: date)
        return template
            .replacingOccurrences(of: "{session}", with: sessionId)
            .replacingOccurrences(of: "{recipe}", with: sanitize(recipeName))
            .replacingOccurrences(of: "{date}", with: day)
            .replacingOccurrences(of: "{time}", with: time)
    }

    /// 配方内容指纹（参数 + 范围 + 源内容摘要）：续跑只复用同一份输入的状态。
    /// artifacts 不进指纹（见 OutputRecipe.withoutArtifacts）。
    static func recipeFingerprint(
        recipe: OutputRecipe, scope: ExportScope, sourceDigest: String
    ) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = RecipeFingerprintPayload(
            recipe: recipe.withoutArtifacts, scope: scope.rawValue, sourceDigest: sourceDigest)
        let data: Data
        do {
            data = try encoder.encode(payload)
        } catch {
            return UUID().uuidString.lowercased()
        }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    private struct RecipeFingerprintPayload: Encodable {
        var recipe: OutputRecipe
        var scope: String
        var sourceDigest: String
    }

    private func resolveDestinations(
        recipes: [OutputRecipe], root: URL, sessionId: String
    ) throws -> [String] {
        var seen = Set<String>()
        var resolved: [String] = []
        for recipe in recipes {
            let raw: String
            if recipe.destination.isEmpty {
                raw = root.appendingPathComponent(Self.sanitize(recipe.name)).path
            } else {
                // {date} 已由 expandPlaceholders 按本地日期替换；不再二次替换（死代码）。
                let expanded = Self.expandPlaceholders(
                    recipe.destination, sessionId: sessionId, recipeName: recipe.name)
                guard expanded.hasPrefix("/") else {
                    throw OutputServiceError.invalidDestination(expanded)
                }
                raw = expanded
            }
            let normalized = try MoveJournal.canonicalPath(URL(fileURLWithPath: raw).standardizedFileURL.path)
            guard !seen.contains(normalized) else {
                throw OutputServiceError.recipeConflict(recipe.name)
            }
            seen.insert(normalized)
            resolved.append(normalized)
        }
        return resolved
    }

    // MARK: - 联系表 / 画廊

    /// 成片相对配方目标目录的路径（Wave2）：manifest 审计用；落在目录外时退回裸文件名。
    private static func relativeOutputName(url: URL, destination: String) -> String {
        let root = URL(fileURLWithPath: destination).standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(root + "/") else { return url.lastPathComponent }
        return String(path.dropFirst(root.count + 1))
    }

    private func makeContactSheet(
        presentations: OutputPresentationSnapshot,
        destination: String,
        sheet: OutputContactSheetOptions,
        isCancelled: () -> Bool
    ) throws -> (path: String, failedImages: Int) {
        let items = presentations.items.map { item in
            ContactSheetItem(
                presentation: item,
                caption: CaptionFormatter.format(
                    sheet.captionTemplate, item: item, fields: sheet.fields))
        }
        let sheetOptions = ContactSheetOptions(
            columns: sheet.columns, rows: sheet.rows,
            // Wave2：配方级页面边距（pt）；nil = 渲染器默认 36（升级前版式）。
            margin: CGFloat(sheet.margin ?? 36),
            title: sheet.title, subtitle: sheet.subtitle, footerText: sheet.footer,
            fields: sheet.fields,
            showLabelChip: sheet.showLabelChip,
            showPickBorder: sheet.showPickBorder)
        let name = "contact-sheet-\(Self.timestamp()).pdf"
        let url = URL(fileURLWithPath: destination).appendingPathComponent(name)
        let result = try ContactSheetRenderer.render(
            items: items, options: sheetOptions, to: url, isCancelled: isCancelled)
        return (url.path, result.failedImages)
    }

    private func makeGallery(
        presentations: OutputPresentationSnapshot,
        destination: String,
        gallery: OutputGalleryOptions,
        isCancelled: () -> Bool
    ) throws -> GalleryResult {
        let items = presentations.items.map {
            GalleryItem(presentation: $0)
        }
        return try GalleryBuilder.build(
            items: items,
            options: GalleryOptions(
                title: gallery.title.isEmpty ? "Gallery" : gallery.title,
                subtitle: gallery.subtitle,
                footer: gallery.footer,
                thumbnailMaxDimension: gallery.thumbnailMaxDimension,
                largeMaxDimension: gallery.largeMaxDimension,
                fields: gallery.fields),
            destination: URL(fileURLWithPath: destination).appendingPathComponent("gallery"),
            isCancelled: isCancelled)
    }

    // MARK: - 工具

    /// 目录名清洗：只留字母数字与 CJK、- _ 空格；空名回落 output。
    static func sanitize(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-_ "))
            .union(CharacterSet(charactersIn: "\u{4E00}"..."\u{9FFF}"))
        let mapped = name.unicodeScalars.map { allowed.contains($0) ? Character(String($0)) : nil }
        let cleaned = String(mapped.compactMap { $0 })
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "output" : cleaned
    }

    static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    private static func fileEntry(at url: URL, name: String) -> OutputFileEntry {
        let bytes: Int64
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            bytes = 0
        }
        return OutputFileEntry(name: name, bytes: bytes)
    }

    private func writeManifest(_ summary: OutputRunSummary, to path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(summary)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            throw OutputServiceError.manifestFailed(String(describing: error))
        }
    }
}


/// 收集单个配方的续跑状态并节流回写（execute 的回调是同步单线程，无需加锁）。
private final class OutputResumeAccumulator {
    let recipeId: String
    var destinations: [String: String]
    var completed: Set<String>
    var versions: [String: String]
    var digests: [String: String]
    let publicationID: String
    private let emit: ((String, OutputRecipeResume) -> Void)?
    private var pendingChanges = 0
    private var lastEmit = Date.distantPast

    private let recipeFingerprint: String

    init(
        recipeId: String,
        seed: OutputRecipeResume?,
        recipeFingerprint: String,
        publicationID: String,
        emit: ((String, OutputRecipeResume) -> Void)?
    ) {
        self.recipeId = recipeId
        self.destinations = seed?.destinations ?? [:]
        self.completed = Set(seed?.completedPhotoIds ?? [])
        self.versions = seed?.sidecarVersions ?? [:]
        self.digests = seed?.fileDigests ?? [:]
        self.publicationID = publicationID
        self.recipeFingerprint = recipeFingerprint
        self.emit = emit
    }

    func planned(_ photoId: String, _ name: String) {
        destinations[photoId] = name
    }

    func completedPhoto(_ photoId: String, _ version: String) {
        completed.insert(photoId)
        versions[photoId] = version
        pendingChanges += 1
        maybeEmit()
    }

    func flush() {
        pendingChanges = 0
        lastEmit = Date()
        emit?(recipeId, snapshot())
    }

    private func maybeEmit() {
        // 每 20 张或 1 秒回写一次 checkpoint；太频繁会拖慢导出，太稀疏会丢进度。
        if pendingChanges >= 20 || Date().timeIntervalSince(lastEmit) >= 1 {
            flush()
        }
    }

    func snapshot() -> OutputRecipeResume {
        OutputRecipeResume(
            destinations: destinations,
            completedPhotoIds: Array(completed).sorted(),
            sidecarVersions: versions,
            recipeFingerprint: recipeFingerprint, fileDigests: digests,
            publicationID: publicationID)
    }
}

