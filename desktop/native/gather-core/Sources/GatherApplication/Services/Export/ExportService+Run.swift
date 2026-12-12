// desktop/native/gather-core/Sources/GatherApplication/Services/Export/ExportService+Run.swift
// P1-4 收口：ExportService 按角色拆分（纯移动——方法体/错误/事务边界/顺序逐字未改）。
// 角色：执行（安装回滚凭据、原图复制、ImageIO 转码、sidecar 覆盖、取消登记、进度回调）。
import Darwin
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

    func sidecarExists(forSource path: String) -> Bool {
        let sidecar = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("xmp")
        return FileManager.default.fileExists(atPath: sidecar.path)
    }

    public func execute(
        sessionId: String,
        options: ExportOptions,
        runId: String? = nil,
        onProgress: ((NativeExportProgress) -> Void)? = nil,
        resume: NativeExportResumeState? = nil,
        shouldCancel: () -> Bool = { false },
        /// 每张「本次交付可用」的产物（含续跑跳过但文件仍在的）回调：
        /// 调用方（整套交付）据此生成联系表/画廊/manifest，避免另建一份计划。
        onWritten: ((_ photoId: String, _ url: URL) -> Void)? = nil
    ) throws -> ExportResult {
        try validate(options)
        try assertDestinationOutsideSource(sessionId: sessionId, destination: options.destination)
        // 问题 2：每次执行独立取消位；入口不再清任何公共标志。
        // runId 由调用方（任务 id）传入时，取消信号可精确到这一次执行。
        let runId = registerRun(sessionId: sessionId, preferredRunId: runId)
        defer { unregisterRun(sessionId: sessionId, runId: runId) }

        let photos = try filteredPhotos(sessionId: sessionId, options: options)
        let sessionName = try sessionRepo.get(id: sessionId)?.name ?? sessionId
        let requested = URL(fileURLWithPath: options.destination).standardizedFileURL
        try FileManager.default.createDirectory(at: requested, withIntermediateDirectories: true)
        let canonicalDestination = try MoveJournal.canonicalPath(requested.path)
        let destination = URL(fileURLWithPath: canonicalDestination, isDirectory: true)

        let state = resume ?? NativeExportResumeState()
        let plans = buildPlan(
            photos: photos, options: options, sessionName: sessionName, destination: destination,
            resumedNames: state.destinations, completedPhotoIds: state.completedPhotoIds,
            inspectSources: false, onPlanned: state.onPlanned)
        state.onPlanReady?()
        // Persist all names before opening the publication log or writing any photo.
        try persistExportCheckpoint(state.persistCheckpoint)
        let journal = try state.persistCheckpoint.map { _ in
            try ExportPublicationJournal(destination: destination, runID: state.publicationID ?? runId)
        }

        var exported = 0
        var failed = 0
        var skipped = 0
        var completed = 0
        var errors: [String] = []

        for plan in plans {
            if shouldCancel() || isCancelled(runId) {
                skipped += 1
                continue
            }
            do {
                let delivery = try publish(
                    plan, options: options, state: state, journal: journal,
                    canonicalRoot: canonicalDestination)
                if let digest = delivery.digest { state.onFileVerified?(plan.photo.id, digest) }
                state.onCompleted?(plan.photo.id, sidecarVersion(forSource: plan.photo.filepath))
                exported += 1
                completed += 1
                onWritten?(plan.photo.id, plan.url)
                onProgress?(NativeExportProgress(
                    sessionId: sessionId, current: completed, total: plans.count,
                    fileName: plan.name, bytesWritten: delivery.bytesWritten, status: "done"))
            } catch ExportServiceError.cancelled {
                skipped += 1
            } catch {
                // Wave2：图片水印的校验失败是 GatherError（EXPORT_PARAMS_INVALID +
                // field/reason）——取码上屏（UI 会翻译），不要退化成 NSError 的英文散文。
                let message: String
                if let gather = error as? GatherError {
                    message = gather.code.rawValue
                } else if error is ExportServiceError {
                    message = String(describing: error)
                } else {
                    message = (error as NSError).localizedDescription
                }
                errors.append("\(plan.photo.filename): \(message)")
                failed += 1
                completed += 1
                onProgress?(NativeExportProgress(
                    sessionId: sessionId, current: completed, total: plans.count,
                    fileName: plan.photo.filename, bytesWritten: 0,
                    status: "error", errorMessage: message))
            }
        }

        // If checkpointing fails, keep the log and report the error. The
        // next attempt can still validate every path already published.
        try persistExportCheckpoint(state.persistCheckpoint)
        if failed == 0 { journal?.discard() }

        return ExportResult(
            totalFiles: plans.count,
            exported: exported,
            failed: failed,
            skipped: skipped,
            errors: errors
        )
    }

    // MARK: - Files and image conversion

    private func persistExportCheckpoint(_ save: (() throws -> Void)?) throws {
        do {
            try save?()
        } catch where error is CancellationError || error is JobCancelledError {
            throw error
        } catch {
            throw ExportCheckpointError(cause: error)
        }
    }

    private func publish(
        _ plan: PlannedOutput, options: ExportOptions, state: NativeExportResumeState,
        journal: ExportPublicationJournal?, canonicalRoot: String
    ) throws -> (digest: String?, bytesWritten: Int) {
        let files = FileManager.default
        let output = plan.url
        let directory = output.deletingLastPathComponent()
        try assertDestinationPath(output, canonicalRoot: canonicalRoot)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = URL(fileURLWithPath: plan.photo.filepath).resolvingSymlinksInPath()
        let stage = journal?.stagingURL(for: output, name: plan.name)
            ?? directory.appendingPathComponent(".gather-export-\(UUID().uuidString).part")
        let stagedVersion = try FileVersion.existing(at: stage.path)
        defer { _ = unlink(stage.path) }
        let preparedDigest = journal?.digest(photoId: plan.photo.id, name: plan.name)

        if let existing = try FileVersion.existing(at: output.path) {
            // A concurrent or unrelated export may occupy a planned path. We can
            // adopt it only when this checkpoint reserved it and its bytes match.
            guard state.destinations[plan.photo.id] == plan.name else {
                throw ExportServiceError.destinationChanged
            }
            let recorded = preparedDigest ?? state.fileDigests[plan.photo.id]
            if recorded == nil, stagedVersion != nil { try files.removeItem(at: stage) }
            let expected = try recorded ?? expectedDigestForLegacy(source: source, stage: stage, options: options)
            let actual = try digest(at: output, version: existing)
            guard actual == expected else { throw ExportServiceError.destinationChanged }
            if options.includeXmp {
                try copyXMPIfPresent(sourcePath: plan.photo.filepath, output: output, canonicalRoot: canonicalRoot)
            }
            return (actual, 0)
        }

        let version: FileVersion
        let proof: String?
        if let stagedVersion, let preparedDigest,
           try digest(at: stage, version: stagedVersion) == preparedDigest {
            version = stagedVersion
            proof = preparedDigest
        } else {
            if stagedVersion != nil { try files.removeItem(at: stage) }
            try renderOutput(from: source, to: stage, options: options)
            version = try FileVersion(stage.path)
            proof = journal != nil || state.onFileVerified != nil
                ? try digest(at: stage, version: version) : nil
            if let journal, let proof {
                let staged = try FileHandle(forReadingFrom: stage)
                defer { try? staged.close() }
                try staged.synchronize()
                try journal.record(photoId: plan.photo.id, name: plan.name, digest: proof)
            }
        }
        try assertDestinationPath(output, canonicalRoot: canonicalRoot)
        // The temporary image is in the output directory. Exclusive rename is
        // atomic and refuses to replace a file created since the preflight.
        do {
            try renameExclusively(stage.path, to: output.path)
        } catch IngestService.IngestError.destinationExists(_) {
            throw ExportServiceError.destinationChanged
        }
        do {
            if options.includeXmp {
                try copyXMPIfPresent(sourcePath: plan.photo.filepath, output: output, canonicalRoot: canonicalRoot)
            }
        } catch {
            // An XMP failure can roll back our newly published photo. Do not
            // delete an external replacement that appeared in the meantime.
            if (try? FileVersion(output.path)) == version { _ = unlink(output.path) }
            throw error
        }
        return (proof, Int(version.size))
    }

    private func renderOutput(from source: URL, to stage: URL, options: ExportOptions) throws {
        let sourceVersion = try FileVersion(source.path)
        if options.format == .original {
            try FileManager.default.copyItem(at: source, to: stage)
        } else {
            #if canImport(ObjectiveC)
            try autoreleasepool { try convert(source: source.path, destination: stage, options: options) }
            #else
            try convert(source: source.path, destination: stage, options: options)
            #endif
        }
        guard try FileVersion(source.path) == sourceVersion else {
            throw ExportServiceError.sourceChanged
        }
    }

    private func expectedDigestForLegacy(source: URL, stage: URL, options: ExportOptions) throws -> String {
        if options.format == .original { return try digest(at: source, version: FileVersion(source.path)) }
        try renderOutput(from: source, to: stage, options: options)
        return try digest(at: stage, version: FileVersion(stage.path))
    }

    private func digest(at url: URL, version: FileVersion) throws -> String {
        let hash = try FileHasher.sha256File(url.path)
        guard try FileVersion(url.path) == version else { throw ExportServiceError.destinationChanged }
        return hash
    }

    private func copyXMPIfPresent(sourcePath: String, output: URL, canonicalRoot: String) throws {
        let requested = sidecarURL(forSource: sourcePath)
        guard FileManager.default.fileExists(atPath: requested.path) else { return }
        let source = requested.resolvingSymlinksInPath()
        guard let sourceVersion = try FileVersion.existing(at: source.path) else {
            throw ExportServiceError.sourceChanged
        }
        let destination = output.deletingPathExtension().appendingPathExtension("xmp")
        try assertDestinationPath(destination, canonicalRoot: canonicalRoot)
        let data = try Data(contentsOf: source)
        guard (try? FileVersion(source.path)) == sourceVersion else { throw ExportServiceError.sourceChanged }
        if try Self.matchesExportSidecar(data, at: destination) { return }

        let stage = destination.deletingLastPathComponent()
            .appendingPathComponent(".gather-export-xmp-\(UUID().uuidString).part")
        let descriptor = open(stage.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o666)
        guard descriptor >= 0 else { throw fileError(errno, path: stage.path) }
        defer { _ = unlink(stage.path) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.close()
        try assertDestinationPath(destination, canonicalRoot: canonicalRoot)
        try Self.installExportSidecar(stage, at: destination, matching: data)
    }

    /// Return false for an absent target and reject an existing target that cannot be reused.
    static func matchesExportSidecar(_ expected: Data, at destination: URL) throws -> Bool {
        do {
            guard let version = try FileVersion.existing(at: destination.path) else { return false }
            guard version.size == expected.count,
                  try Data(contentsOf: destination) == expected,
                  try FileVersion(destination.path) == version else {
                throw ExportServiceError.xmpConflict
            }
            return true
        } catch {
            throw ExportServiceError.xmpConflict
        }
    }

    /// Both jobs may observe an empty pathname. Use a filesystem-level exclusive
    /// publish, then reuse only a byte-identical file if another job wins the race.
    static func installExportSidecar(_ stage: URL, at destination: URL, matching data: Data) throws {
        if renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
        var failure = errno
        if failure == ENOTSUP {
            // Linking the staged regular file is also atomic and fails if the target exists.
            if link(stage.path, destination.path) == 0 { return }
            failure = errno
        }
        if failure == EEXIST {
            guard try matchesExportSidecar(data, at: destination) else { throw ExportServiceError.xmpConflict }
            return
        }
        throw fileError(failure, path: destination.path)
    }

    private func convert(source: String, destination: URL, options: ExportOptions) throws {
#if canImport(ImageIO)
        let image: CGImage
        let imageSource: CGImageSource
        do {
            (image, imageSource) = try RAWDecoder.imageWithSource(
                path: source, maxDimension: options.maxDimension ?? Int.max)
        } catch {
            throw ExportServiceError.rawConvertUnsupported
        }
        // P0-5 / Wave1：输出锐化在**最终输出像素**上做（缩图之后），只改灰度过渡、
        // 不改尺寸；没有锐化参数时保留已解码像素。
        let sharpened = try applyingOutputSharpening(image, sharpening: options.sharpening)
        // 色彩空间转换与文字水印共用一次目标空间重绘；两者都没要求时原样返回。
        let outputImage = try rendering(
            sharpened, colorSpace: options.colorSpace, watermark: options.watermark)
        let type: CFString = options.format == .jpeg ? "public.jpeg" as CFString : "public.tiff" as CFString
        var properties: [CFString: Any]
        if options.format == .jpeg {
            properties = [kCGImageDestinationLossyCompressionQuality: (options.quality ?? 85) / 100]
        } else {
            let compression: Int
            switch options.tiffCompression ?? .lzw {
            case .none: compression = 1
            case .lzw: compression = 5
            case .deflate: compression = 8
            }
            var tiff: [CFString: Any] = [kCGImagePropertyTIFFCompression: compression]
            // TIFF 的 DPI 真相在 TIFF 段（印前工具多读 XResolution/ResolutionUnit），
            // 顶层 kCGImagePropertyDPI* 下面也写一份，兼容按顶层读的消费者。
            if let dpi = options.dpi {
                tiff[kCGImagePropertyTIFFXResolution] = dpi
                tiff[kCGImagePropertyTIFFYResolution] = dpi
                tiff[kCGImagePropertyTIFFResolutionUnit] = 2
            }
            properties = [kCGImagePropertyTIFFDictionary: tiff as CFDictionary]
        }
        if let dpi = options.dpi {
            // P0-5：JPEG 的 JFIF density 与 TIFF 顶层分辨率都认这两个键。
            properties[kCGImagePropertyDPIWidth] = dpi
            properties[kCGImagePropertyDPIHeight] = dpi
        }
        guard let destinationRef = CGImageDestinationCreateWithURL(destination as CFURL, type, 1, nil) else {
            throw ExportServiceError.formatUnsupported
        }
        // 交付保真：转码输出必须带上原片的 EXIF/GPS/TIFF/IPTC 与 XMP，
        // 否则客户拿到的成片没有版权、拍摄信息与关键词（旧实现全丢）。
        let metadata = transferableMetadata(from: imageSource)
        // TIFF 段必须**嵌套合并**：顶层 merging 会把刚搬过来的 Make/Model/Artist
        // 整个压成只剩 Compression。
        var transferable = transferableProperties(from: imageSource)
        var extra = properties
        if let newTIFF = extra[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            let oldTIFF = transferable[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            transferable[kCGImagePropertyTIFFDictionary] = oldTIFF.merging(newTIFF) { _, new in new }
            extra.removeValue(forKey: kCGImagePropertyTIFFDictionary)
        }
        var mergedProperties = transferable.merging(extra, uniquingKeysWith: { _, new in new })
        // 像素已按 EXIF 方向摆正（kCGImageSourceCreateThumbnailWithTransform），
        // 输出必须声明 upright；否则整份 XMP 拷贝会把源 Orientation 带过去，
        // 成片在 PS/LR/C1 里被二次旋转。
        mergedProperties[kCGImagePropertyOrientation] = 1
        if let metadata {
            CGImageDestinationAddImageAndMetadata(
                destinationRef, outputImage, metadata, mergedProperties as CFDictionary)
        } else {
            CGImageDestinationAddImage(destinationRef, outputImage, mergedProperties as CFDictionary)
        }
        guard CGImageDestinationFinalize(destinationRef) else { throw ExportServiceError.formatUnsupported }
#else
        _ = source
        _ = destination
        _ = options
        throw ExportServiceError.formatUnsupported
#endif
    }

#if canImport(ImageIO)
    /// 可搬运的 EXIF/TIFF/GPS/IPTC 子集：**不含** 像素尺寸、Orientation、缩略图与压缩参数
    /// （输出已按方向归一化、尺寸可能被 maxDimension 改过，照搬会双重旋转/尺寸失真）。
    private func transferableProperties(from source: CGImageSource) -> [CFString: Any] {
        guard let original = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return [:] }
        var result: [CFString: Any] = [:]
        let exifKeys: [CFString] = [
            kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized,
            kCGImagePropertyExifLensModel, kCGImagePropertyExifLensMake,
            kCGImagePropertyExifFNumber, kCGImagePropertyExifExposureTime,
            kCGImagePropertyExifISOSpeedRatings, kCGImagePropertyExifFocalLength,
            kCGImagePropertyExifFocalLenIn35mmFilm,
        ]
        if let exif = original[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            var kept: [CFString: Any] = [:]
            for key in exifKeys where exif[key] != nil { kept[key] = exif[key] }
            if !kept.isEmpty { result[kCGImagePropertyExifDictionary] = kept }
        }
        let tiffKeys: [CFString] = [
            kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel,
            kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFCopyright,
            kCGImagePropertyTIFFImageDescription,
        ]
        if let tiff = original[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            var kept: [CFString: Any] = [:]
            for key in tiffKeys where tiff[key] != nil { kept[key] = tiff[key] }
            if !kept.isEmpty { result[kCGImagePropertyTIFFDictionary] = kept }
        }
        if let gps = original[kCGImagePropertyGPSDictionary] {
            result[kCGImagePropertyGPSDictionary] = gps
        }
        if let iptc = original[kCGImagePropertyIPTCDictionary] {
            result[kCGImagePropertyIPTCDictionary] = iptc
        }
        return result
    }

    private func transferableMetadata(from source: CGImageSource) -> CGImageMetadata? {
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return nil }
        guard let mutable = CGImageMetadataCreateMutableCopy(metadata) else { return nil }
        // 方向与像素尺寸属于"已被像素侧处理过"的字段：拷贝过去会造成双重旋转
        // 或尺寸与实际输出不符。
        for path in [
            "tiff:Orientation", "exif:Orientation",
            "tiff:ImageWidth", "tiff:ImageLength",
            "exif:PixelXDimension", "exif:PixelYDimension",
        ] {
            CGImageMetadataRemoveTagWithPath(mutable, nil, path as CFString)
        }
        return mutable
    }

    /// 输出重绘：把图渲染进目标色彩空间，可选叠加文字水印（P0-5 / Wave1）。
    ///
    /// - 色彩空间与水印都没要求：**原样返回**（既有路径不变，不做无谓重编码）。
    /// - colorSpace 非 nil：重绘进目标 profile，JPEG/TIFF 因此携带对应 ICC。
    /// - 水印沿用旧实现的文字排版/位置/透明度语义；未指定目标空间时沿用原片
    ///   空间（旧实现固定 DeviceRGB，会把带 profile 的原片降级成"未校色"）。
    private func rendering(
        _ image: CGImage,
        colorSpace: ExportColorSpace?,
        watermark: ExportWatermark?
    ) throws -> CGImage {
        guard colorSpace != nil || watermark != nil else { return image }
        let width = image.width
        let height = image.height
        let targetSpace = resolvedColorSpace(colorSpace, fallback: image)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: targetSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw ExportServiceError.formatUnsupported }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let watermark else { return context.makeImage() ?? image }
        switch watermark.type {
        case .text:
            drawTextWatermark(watermark, in: context, width: width, height: height)
        case .image:
            try drawImageWatermark(watermark, in: context, width: width, height: height)
        }
        return context.makeImage() ?? image
    }

    /// 文字水印（P0-5 / Wave1 的既有版式）：白色文字 + 透明度 + 三种位置。
    private func drawTextWatermark(
        _ watermark: ExportWatermark,
        in context: CGContext,
        width: Int,
        height: Int
    ) {
        context.setAlpha(CGFloat(watermark.opacity))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        let font = CGFont("Helvetica" as CFString)
        let size = CGFloat(watermark.fontSize ?? 24)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(font?.postScriptName ?? "Helvetica" as CFString, size, nil),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(watermark.content.prefix(256)), attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        let margin = CGFloat(max(16, width / 40))
        let x: CGFloat
        let y: CGFloat
        switch watermark.position {
        case .center:
            x = (CGFloat(width) - bounds.width) / 2
            y = (CGFloat(height) - bounds.height) / 2
        case .bottomRight:
            x = CGFloat(width) - bounds.width - margin
            y = margin
        case .bottomLeft:
            x = margin
            y = margin
        }
        context.textPosition = CGPoint(x: max(0, x), y: max(0, y))
        CTLineDraw(line, context)
    }

    /// 图片水印合成（Wave2）：logo PNG 渲染进目标色彩空间画面。
    ///
    /// - 尺寸：目标宽 = 输出宽度 × imageScale（默认 0.2），**只缩小不放大**
    ///（logo 比目标小时保持原始像素，避免放大发虚）。
    /// - 位置：center 居中；bottomRight/bottomLeft 距边缘 = 输出宽度 × imageMargin
    ///（默认 0.02）。
    /// - 透明度：context 全局 alpha = watermark.opacity（对图像绘制同样生效）。
    private func drawImageWatermark(
        _ watermark: ExportWatermark,
        in context: CGContext,
        width: Int,
        height: Int
    ) throws {
        let path = watermark.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, let logo = WatermarkLogoCache.image(for: path) else {
            // validate 已保证文件可解码；走到这里说明执行期文件被移走/损坏：
            // 明确失败而不是静默少一个水印（水印是交付承诺的一部分）。
            throw GatherError(
                code: .EXPORT_PARAMS_INVALID,
                params: ["field": "watermark.imagePath", "reason": "unreadableAtRender"])
        }
        let scale = min(max(watermark.imageScale ?? 0.2, 0.02), 1)
        let marginRatio = min(max(watermark.imageMargin ?? 0.02, 0), 0.25)
        let targetWidth = CGFloat(width) * CGFloat(scale)
        let drawScale = min(1, targetWidth / CGFloat(max(logo.width, 1)))
        let logoWidth = max(1, (CGFloat(logo.width) * drawScale).rounded())
        let logoHeight = max(1, (CGFloat(logo.height) * drawScale).rounded())
        let margin = (CGFloat(width) * CGFloat(marginRatio)).rounded()
        let x: CGFloat
        switch watermark.position {
        case .center:
            x = (CGFloat(width) - logoWidth) / 2
        case .bottomRight:
            x = CGFloat(width) - logoWidth - margin
        case .bottomLeft:
            x = margin
        }
        // 显式双坐标换算（避免混用两套 y 方向）：
        // - topDownY 是**视觉**坐标（0 = 画面顶边，向下为正）；
        // - CGContext 的绘制坐标是左下原点、向上为正，等价于 cgY = height - topDownY - logoHeight。
        // 这样 bottom-* 一定贴视觉底边（topDownY = height - logoH - margin），
        // 居中两套坐标等价，也不会再出现"y 基准是顶还是底"的歧义。
        let topDownY: CGFloat
        switch watermark.position {
        case .center:
            topDownY = (CGFloat(height) - logoHeight) / 2
        case .bottomRight, .bottomLeft:
            topDownY = CGFloat(height) - logoHeight - margin
        }
        let cgY = CGFloat(height) - topDownY - logoHeight
        context.saveGState()
        context.setAlpha(CGFloat(watermark.opacity))
        context.interpolationQuality = .high
        context.draw(logo, in: CGRect(
            x: x.rounded(), y: cgY.rounded(), width: logoWidth, height: logoHeight))
        context.restoreGState()
    }

    /// 目标色彩空间：显式指定优先，否则沿用原片 profile（缺失时 DeviceRGB）。
    private func resolvedColorSpace(_ colorSpace: ExportColorSpace?, fallback image: CGImage) -> CGColorSpace {
        switch colorSpace {
        case .sRGB: return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        case .displayP3: return CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        case .adobeRGB1998: return CGColorSpace(name: CGColorSpace.adobeRGB1998) ?? CGColorSpaceCreateDeviceRGB()
        case nil: return image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        }
    }

    /// 输出锐化（unsharp mask，P0-5 / Wave1）：out = orig + intensity × (orig − blur)。
    ///
    /// 模糊用可分离盒式平均近似高斯：不引入 GPU/CoreImage 依赖、结果确定，
    /// 单测能在任意机器复现；半径按输出像素解释（UI 0.5-3）。只处理 RGB：
    /// 尺寸与 alpha 不变，非不透明像素仍满足 premultiplied 约束。
    /// 没有锐化参数 / 强度为 0 时直接返回输入图像。
    private func applyingOutputSharpening(
        _ image: CGImage,
        sharpening: ExportSharpening?
    ) throws -> CGImage {
        guard let sharpening, sharpening.intensity > 0 else { return image }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return image }
        // 缓冲必须是 RGB 空间（下面按 RGBA 8-bit 解释内存）；灰度/CMYK 源退 DeviceRGB。
        let bufferSpace = image.colorSpace?.model == .rgb
            ? (image.colorSpace ?? CGColorSpaceCreateDeviceRGB())
            : CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: bufferSpace, bitmapInfo: bitmapInfo
        ), let data = context.data else { throw ExportServiceError.formatUnsupported }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // CGContext 拥有像素，并把同一缓冲交给最终图像。整个过程只创建一次绘图上下文。
        let pixels = UnsafeMutableBufferPointer(
            start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4)
        Self.sharpenRGBA(
            pixels, width: width, height: height, radius: max(1, Int(sharpening.radius.rounded())),
            amount: min(max(sharpening.intensity, 0), 2))
        guard let output = context.makeImage() else { throw ExportServiceError.formatUnsupported }
        return output
    }

    /// 水平盒式平均存 RGB，垂直平均和锐化在同一步写回原 RGBA。
    /// 每一遍保留原算法的整数取整、边缘夹取和 alpha 约束。
    static func sharpenRGBA(
        _ rgba: UnsafeMutableBufferPointer<UInt8>, width: Int, height: Int, radius: Int, amount: Double
    ) {
        guard radius > 0, amount > 0, width > 0, height > 0 else { return }
        precondition(rgba.count == width * height * 4)
        let window = radius * 2 + 1
        let averages = (0...(255 * window)).map { UInt8($0 / window) }
        let tileWidth = 32
        let tiles = (width + tileWidth - 1) / tileWidth
        let parallel = width * height >= 1_000_000
        var horizontal = [UInt8](repeating: 0, count: width * height * 3)
        horizontal.withUnsafeMutableBufferPointer { rgb in
            averages.withUnsafeBufferPointer { average in
                let rgbaAddress = Int(bitPattern: rgba.baseAddress!)
                let rgbAddress = Int(bitPattern: rgb.baseAddress!)
                let averageAddress = Int(bitPattern: average.baseAddress!)
                let rowPass: @Sendable (Int) -> Void = { y in
                    let source = UnsafePointer<UInt8>(bitPattern: rgbaAddress)! + y * width * 4
                    let row = UnsafeMutablePointer<UInt8>(bitPattern: rgbAddress)! + y * width * 3
                    let average = UnsafePointer<UInt8>(bitPattern: averageAddress)!
                    var red = 0
                    var green = 0
                    var blue = 0
                    for offset in -radius...radius {
                        let i = min(max(offset, 0), width - 1) * 4
                        red += Int(source[i])
                        green += Int(source[i + 1])
                        blue += Int(source[i + 2])
                    }
                    for x in 0..<width {
                        let i = x * 3
                        row[i] = average[red]
                        row[i + 1] = average[green]
                        row[i + 2] = average[blue]
                        let drop = max(0, x - radius) * 4
                        let add = min(width - 1, x + radius + 1) * 4
                        red += Int(source[add]) - Int(source[drop])
                        green += Int(source[add + 1]) - Int(source[drop + 1])
                        blue += Int(source[add + 2]) - Int(source[drop + 2])
                    }
                }
                let tilePass: @Sendable (Int) -> Void = { tile in
                    let pixels = UnsafeMutablePointer<UInt8>(bitPattern: rgbaAddress)!
                    let rows = UnsafePointer<UInt8>(bitPattern: rgbAddress)!
                    let average = UnsafePointer<UInt8>(bitPattern: averageAddress)!
                    let x = tile * tileWidth
                    let channels = min(tileWidth, width - x) * 3
                    var sums = [Int](repeating: 0, count: channels)
                    sums.withUnsafeMutableBufferPointer { buffer in
                        let sums = buffer.baseAddress!
                        for offset in -radius...radius {
                            let row = rows + (min(max(offset, 0), height - 1) * width + x) * 3
                            for c in 0..<channels { sums[c] += Int(row[c]) }
                        }
                        for y in 0..<height {
                            let drop = rows + (max(0, y - radius) * width + x) * 3
                            let add = rows + (min(height - 1, y + radius + 1) * width + x) * 3
                            let row = pixels + (y * width + x) * 4
                            for pixel in 0..<(channels / 3) {
                                let alpha = Int(row[pixel * 4 + 3])
                                for channel in 0..<3 {
                                    let c = pixel * 3 + channel
                                    let i = pixel * 4 + channel
                                    let original = Double(row[i])
                                    let smooth = Double(average[sums[c]])
                                    let sharpened = Int((original + amount * (original - smooth)).rounded())
                                    row[i] = UInt8(min(max(sharpened, 0), alpha))
                                    sums[c] += Int(add[c]) - Int(drop[c])
                                }
                            }
                        }
                    }
                }
                if parallel {
                    DispatchQueue.concurrentPerform(iterations: height, execute: rowPass)
                    DispatchQueue.concurrentPerform(iterations: tiles, execute: tilePass)
                } else {
                    for y in 0..<height { rowPass(y) }
                    for tile in 0..<tiles { tilePass(tile) }
                }
            }
        }
    }
#endif

    /// 登记一次执行（返回 runId）。execute 入口调用。
    private func registerRun(sessionId: String, preferredRunId: String?) -> String {
        let runId = preferredRunId ?? UUID().uuidString
        cancelLock.lock()
        sessionRuns[sessionId, default: []].insert(runId)
        // 清掉上一轮的取消位：重试同一 job 时执行器用同一个 runId，
        // 残留标记会让整批「跳过但成功」。
        cancelledRuns.remove(runId)
        cancelLock.unlock()
        return runId
    }

    private func unregisterRun(sessionId: String, runId: String) {
        cancelLock.lock()
        sessionRuns[sessionId]?.remove(runId)
        if sessionRuns[sessionId]?.isEmpty == true { sessionRuns[sessionId] = nil }
        cancelledRuns.remove(runId)
        cancelLock.unlock()
    }

    private func isCancelled(_ runId: String) -> Bool {
        cancelLock.lock()
        let cancelled = cancelledRuns.contains(runId)
        cancelLock.unlock()
        return cancelled
    }
}

#if canImport(ImageIO)
/// 图片水印 logo 的解码缓存（Wave2；Wave4b 加 mtime/size 键与容量上限）。
///
/// 为什么缓存：一次交付可能合成上千张，每张都从磁盘解码同一个 logo 是纯浪费；
/// 缓存的是「解码期就按最长边 2048 降采样」的 CGImage —— 既给超大 logo 兜底
///（不把 12000px 的 PNG 全量进内存），又保证缩到输出尺寸时画质够用。
///
/// Wave4b：键 = path + size + mtime(ms) —— 同路径替换 logo 后不会继续用旧图；
/// 表最多容纳 maxEntries 个（LRU 近似：超限先清最早的键），避免长进程缓存无界。
/// 锁 + nonisolated(unsafe) 的静态表写法与 GatherAnalysis 的 AFPointProfiles 一致。
enum WatermarkLogoCache {
    struct CacheKey: Hashable {
        var path: String
        var size: Int64
        var modifiedMs: Int64
    }

    static let maxEntries = 8

    private static let lock = NSLock()
    nonisolated(unsafe) private static var images: [CacheKey: CGImage] = [:]

    /// 当前缓存条目数（诊断/测试用）。
    static var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return images.count
    }

    /// 读取 logo（最长边 ≤ 2048）；nil = 不可解码。
    static func image(for path: String) -> CGImage? {
        let key = cacheKey(for: path)
        lock.lock()
        if let cached = images[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let decoded = decode(path: path) else { return nil }
        lock.lock()
        // 容量上限：先驱逐任意旧键（一次交付通常只有 1-2 个 logo，8 个足够）。
        if images.count >= maxEntries, let stale = images.keys.first {
            images.removeValue(forKey: stale)
        }
        images[key] = decoded
        lock.unlock()
        return decoded
    }

    private static func cacheKey(for path: String) -> CacheKey {
        let attributes: [FileAttributeKey: Any]?
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: path)
        } catch {
            attributes = nil
        }
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes?[.modificationDate] as? Date)
            .map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
        return CacheKey(path: path, size: size, modifiedMs: modified)
    }

    /// 清空缓存（测试隔离用）。
    static func removeAll() {
        lock.lock()
        images.removeAll()
        lock.unlock()
    }

    private static func decode(path: String) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(
            URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
#endif
