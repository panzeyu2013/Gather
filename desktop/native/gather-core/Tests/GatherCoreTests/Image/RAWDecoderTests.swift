// desktop/native/gather-core/Tests/GatherCoreTests/Image/RAWDecoderTests.swift
// Phase 2 任务 2.1 剩余（macOS 专属）：RAWDecoder（CoreImage/ImageIO）测试。
// TS 源对照: desktop/src/main/services/image/decoders/sharp-decoder.ts
//          + sips-decoder.ts
// 验证点：
//   - supports 扩展名集合（sharp.supportedExtensions 全集，与 image-config.ts 对照）；
//   - getDimensions：宽高正确 + EXIF orientation 5-8 交换宽高（sharp 语义）；
//   - getThumbnail：CGImageSourceCreateThumbnailAtIndex 缩到 size 内、输出 JPEG；
//   - getPreview：fit-inside 不放大（maxDimension 大于原图时尺寸不变）；
//   - 非法路径/不支持扩展名/损坏文件 → 错误码（非静默）。
//
// 测试图片用 CoreGraphics 运行时生成（无二进制 fixture），JPEG 带可写入的
// EXIF orientation 属性（kCGImagePropertyOrientation）。

import Foundation
import Testing
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import GatherTestSupport
@testable import GatherApplication
@testable import GatherProtocol
@testable import GatherAnalysis

struct RAWDecoderTests {
    // ── 测试图片生成 ──

    /// 生成纯色 JPEG（width×height），orientation 1-8 可选。
    private func makeJPEG(width: Int, height: Int, orientation: Int = 1) throws -> URL {
        let url = testTempRoot()
            .appendingPathComponent("gather-rawdecoder-\(UUID().uuidString).jpg")
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw TestError("CGContext failed") }
        context.setFillColor(CGColor(red: 0.4, green: 0.6, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw TestError("makeImage failed") }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw TestError("destination failed") }
        let props: [CFString: Any] = orientation == 1 ? [:] : [kCGImagePropertyOrientation: orientation]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw TestError("finalize failed") }
        try (data as Data).write(to: url)
        return url
    }

    private struct TestError: Error, CustomStringConvertible {
        let message: String
        init(_ message: String) { self.message = message }
        var description: String { message }
    }

    private func cleanup(_ urls: [URL]) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }

    // ── supports ──

    @Test func supportsMatchesSharpConfig() {
        for ext in [".jpg", ".jpeg", ".png", ".tif", ".tiff", ".webp"] {
            #expect(RAWDecoder.supports(ext))
            #expect(RAWDecoder.supports(ext.uppercased()))
        }
        for ext in [".cr2", ".cr3", ".nef", ".nrw", ".arw", ".raf", ".dng", ".orf",
                    ".rw2", ".pef", ".srw", ".srf", ".x3f", ".3fr", ".fff",
                    ".mef", ".mos", ".iiq", ".eip", ".erf", ".kdc", ".mrw"] {
            #expect(RAWDecoder.supports(ext), "RAW ext \(ext) must be supported")
        }
        #expect(!RAWDecoder.supports(".gif"))
        #expect(!RAWDecoder.supports(".bmp"))
        // P0-8（Wave1）规格变更：HEIC/HEIF/PSD 原先不在白名单里（旧断言是
        // !supports(".heic")），但索引/导入早已接收它们 —— 那是"能导入却解不出
        // 缩略图"的缺陷本身，不是规格。修复后三者必须支持。
        #expect(RAWDecoder.supports(".heic"))
        #expect(RAWDecoder.supports(".HEIF"))
        #expect(RAWDecoder.supports(".psd"))
        #expect(!RAWDecoder.supports(""))
    }

    // ── P0-8（Wave1）：HEIC/HEIF/PSD 解码兜底 ──

    /// 生成纯色 HEIC：HEIF 编码在 macOS 上由 ImageIO 原生提供。
    private func makeHEIC(width: Int, height: Int) throws -> URL {
        let url = testTempRoot()
            .appendingPathComponent("gather-rawdecoder-\(UUID().uuidString).heic")
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw TestError("CGContext failed") }
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw TestError("makeImage failed") }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data, UTType.heic.identifier as CFString, 1, nil
        ) else { throw TestError("HEIC 编码不可用") }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw TestError("HEIC finalize failed") }
        try (data as Data).write(to: url)
        return url
    }

    /// 生成最小合法 PSD（v1、RGB、8bit、无图层、未压缩平面数据）。
    /// ImageIO 读 PSD 时给的是**合成扁平图**，与交付稿在 Finder/PS 里看到的一致。
    private func makePSD(width: Int, height: Int) throws -> URL {
        let url = testTempRoot()
            .appendingPathComponent("gather-rawdecoder-\(UUID().uuidString).psd")
        var data = Data()
        func u16(_ value: UInt16) {
            data.append(UInt8(value >> 8))
            data.append(UInt8(value & 0xFF))
        }
        func u32(_ value: UInt32) {
            data.append(UInt8((value >> 24) & 0xFF))
            data.append(UInt8((value >> 16) & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8(value & 0xFF))
        }
        data.append(contentsOf: Array("8BPS".utf8))
        u16(1)                                   // version
        data.append(contentsOf: [UInt8](repeating: 0, count: 6))
        u16(3)                                   // channels
        u32(UInt32(height))
        u32(UInt32(width))
        u16(8)                                   // depth
        u16(3)                                   // RGB
        u32(0)                                   // color mode data length
        u32(0)                                   // image resources length
        u32(0)                                   // layer/mask info length
        u16(0)                                   // compression: raw
        for channel in 0..<3 {
            for index in 0..<(width * height) {
                data.append(UInt8((channel == 0 ? 200 : 40) + (index % 10)))
            }
        }
        try data.write(to: url)
        return url
    }

    @Test func heicDecodesThumbnailAndPreview() throws {
        let url = try makeHEIC(width: 640, height: 480)
        defer { cleanup([url]) }
        let dims = try RAWDecoder.getDimensions(path: url.path)
        #expect(dims.width == 640 && dims.height == 480)
        let thumb = try RAWDecoder.getThumbnail(path: url.path, size: 128)
        #expect(thumb.format == "jpeg")
        #expect(thumb.width <= 128 && thumb.height <= 128)
        #expect(thumb.buffer.count > 2 && thumb.buffer[0] == 0xFF && thumb.buffer[1] == 0xD8)
        let preview = try RAWDecoder.getPreview(path: url.path, maxDimension: 2048)
        #expect(preview.width == 640 && preview.height == 480, "预览不得放大")
    }

    @Test func psdDecodesCompositeImage() throws {
        let url = try makePSD(width: 320, height: 240)
        defer { cleanup([url]) }
        let dims = try RAWDecoder.getDimensions(path: url.path)
        #expect(dims.width == 320 && dims.height == 240)
        let thumb = try RAWDecoder.getThumbnail(path: url.path, size: 64)
        #expect(thumb.format == "jpeg")
        #expect(thumb.width <= 64 && thumb.height <= 64)
        #expect(thumb.width > 0 && thumb.height > 0)
    }

    @Test func compositeFormatDecodeFailureReportsUnsupportedExtension() throws {
        for ext in [".psd", ".heic", ".heif"] {
            // 每轮都走一次 ImageIO 嗅探/解码失败路径：局部 autoreleasepool 让
            // ImageIO 的自动释放错误对象按轮回收，避免跨轮累积。
            try autoreleasepool {
                let url = testTempRoot()
                    .appendingPathComponent("gather-rawdecoder-corrupt-\(UUID().uuidString)\(ext)")
                try Data("not an image at all".utf8).write(to: url)
                defer { cleanup([url]) }
                // 不崩溃：声明支持但解不出来时按 unsupportedExtension 上报。
                #expect(throws: RAWDecoderError.unsupportedExtension(ext)) {
                    _ = try RAWDecoder.getThumbnail(path: url.path, size: 64)
                }
            }
        }
    }

    /// 直解兜底（P0-8）：缩略图 API 失败时整图解码 → 方向摆正 → 缩放。
    @Test func fullImageFallbackScalesAndAppliesOrientation() throws {
        // orientation 6 = 顺时针 90°：像素 480x640，摆正后 640x480。
        let url = try makeJPEG(width: 480, height: 640, orientation: 6)
        defer { cleanup([url]) }
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let unscaled = try #require(RAWDecoder.fallbackImage(from: source, maxPixel: nil))
        #expect(unscaled.width == 640 && unscaled.height == 480, "兜底路径必须摆正方向")
        let scaled = try #require(RAWDecoder.fallbackImage(from: source, maxPixel: 100))
        #expect(max(scaled.width, scaled.height) == 100, "兜底路径只缩小到 maxPixel")
        #expect(scaled.width == 100 && scaled.height == 75, "摆正后是横构图 640x480 → 100x75")
    }

    /// PSD 合成图同样能走直解兜底（无内嵌缩略图时主路径可能失败）。
    @Test func fallbackDecodesPSDComposite() throws {
        let url = try makePSD(width: 200, height: 100)
        defer { cleanup([url]) }
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(RAWDecoder.fallbackImage(from: source, maxPixel: 50))
        #expect(max(image.width, image.height) == 50)
        #expect(image.width == 50 && image.height == 25)
    }

    // ── getDimensions ──

    @Test func dimensionsMatchPixels() throws {
        let url = try makeJPEG(width: 800, height: 600)
        defer { cleanup([url]) }
        let dims = try RAWDecoder.getDimensions(path: url.path)
        #expect(dims.width == 800)
        #expect(dims.height == 600)
    }

    /// EXIF orientation 5-8（旋转类）交换宽高；1-4（翻转类）不交换。
    @Test func dimensionsSwapForRotatedOrientation() throws {
        for orientation in 1...8 {
            // 每轮都新建 CGContext + ImageIO 编码：放进 autoreleasepool，让上一轮的
            // ImageIO/ColorSync 自动释放对象在本轮结束即回收，而不是攒到用例收尾
            //（8 轮 640×480 合成图的峰值内存/临时对象）。
            try autoreleasepool {
                let url = try makeJPEG(width: 640, height: 480, orientation: orientation)
                defer { cleanup([url]) }
                let dims = try RAWDecoder.getDimensions(path: url.path)
                let expected = (5...8).contains(orientation) ? (480, 640) : (640, 480)
                #expect(
                    dims.width == expected.0 && dims.height == expected.1,
                    "orientation \(orientation): got \(dims.width)x\(dims.height)"
                )
            }
        }
    }

    // ── getThumbnail ──

    @Test func thumbnailScalesInsideAndIsJPEG() throws {
        let url = try makeJPEG(width: 3000, height: 2000)
        defer { cleanup([url]) }
        let thumb = try RAWDecoder.getThumbnail(path: url.path, size: 256)
        #expect(thumb.format == "jpeg")
        #expect(thumb.width <= 256)
        #expect(thumb.height <= 256)
        #expect(thumb.width > 0 && thumb.height > 0)
        // 长宽比保持：3000x2000 → 256x171（约）
        #expect(abs(Double(thumb.width) / Double(thumb.height) - 1.5) < 0.02)
        // JPEG 魔数
        #expect(thumb.buffer.count > 2)
        #expect(thumb.buffer[0] == 0xFF && thumb.buffer[1] == 0xD8)
    }

    @Test func thumbnailNotEnlargedWhenSmaller() throws {
        let url = try makeJPEG(width: 100, height: 80)
        defer { cleanup([url]) }
        let thumb = try RAWDecoder.getThumbnail(path: url.path, size: 1024)
        #expect(thumb.width == 100)
        #expect(thumb.height == 80)
    }

    @Test func hashGridSurvivesTheDecodeScope() throws {
        let url = try makeJPEG(width: 160, height: 96, orientation: 6)
        defer { cleanup([url]) }
        let first = try #require(RAWDecoder.pixels9x8(path: url.path, maxPixel: 64))
        #expect(first.count == 72)
        #expect(first.allSatisfy { $0 > 0 && $0 < 255 })
        for _ in 0..<4 {
            #expect(RAWDecoder.pixels9x8(path: url.path, maxPixel: 64) == first)
        }
    }

    @Test func thumbnailAppliesOrientationTransform() throws {
        // 旋转 90°（orientation 6）：缩略图应是 640x480 内容 → 输出尺寸含旋转。
        let url = try makeJPEG(width: 480, height: 640, orientation: 6)
        defer { cleanup([url]) }
        let thumb = try RAWDecoder.getThumbnail(path: url.path, size: 1000)
        // CreateThumbnailWithTransform 后宽高按方向后的图像计算
        #expect(thumb.width > 0 && thumb.height > 0)
        #expect(thumb.width == 640 || thumb.height == 640)
    }

    // ── getPreview ──

    @Test func previewFitsInsideMaxDimension() throws {
        let url = try makeJPEG(width: 4000, height: 3000)
        defer { cleanup([url]) }
        let preview = try RAWDecoder.getPreview(path: url.path, maxDimension: 2048)
        #expect(preview.format == "jpeg")
        #expect(preview.width <= 2048)
        #expect(preview.height <= 2048)
        #expect(abs(Double(preview.width) / Double(preview.height) - 4.0 / 3.0) < 0.02)
    }

    @Test func previewWithoutEnlargement() throws {
        let url = try makeJPEG(width: 200, height: 150)
        defer { cleanup([url]) }
        let preview = try RAWDecoder.getPreview(path: url.path, maxDimension: 2048)
        #expect(preview.width == 200)
        #expect(preview.height == 150)
    }

    // ── 错误路径 ──

    @Test func unsupportedExtensionThrows() {
        #expect(throws: RAWDecoderError.unsupportedExtension(".gif")) {
            _ = try RAWDecoder.getThumbnail(path: "/tmp/foo.gif", size: 256)
        }
    }

    @Test func missingFileThrows() {
        let missing = testTempRoot()
            .appendingPathComponent("gather-rawdecoder-missing-\(UUID().uuidString).jpg")
        #expect(throws: RAWDecoderError.self) {
            _ = try RAWDecoder.getDimensions(path: missing.path)
        }
    }

    @Test func corruptFileThrows() throws {
        let url = testTempRoot()
            .appendingPathComponent("gather-rawdecoder-corrupt-\(UUID().uuidString).jpg")
        try Data("not a jpeg at all".utf8).write(to: url)
        defer { cleanup([url]) }
        #expect(throws: RAWDecoderError.self) {
            _ = try RAWDecoder.getThumbnail(path: url.path, size: 256)
        }
    }

    /// 四象限彩色 JPEG：左上红、右上绿、左下蓝、右下黄（区域解码要验证取到哪一块）。
    private func makeQuadrantJPEG(width: Int, height: Int) throws -> URL {
        let url = testTempRoot()
            .appendingPathComponent("gather-rawdecoder-quad-\(UUID().uuidString).jpg")
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw TestError("CGContext failed") }
        let halfW = CGFloat(width) / 2
        let halfH = CGFloat(height) / 2
        // CGContext 原点在左下：y=0 是图像底部。
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: halfH, width: halfW, height: halfH))          // 图像左上 = 红
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: halfW, y: halfH, width: halfW, height: halfH))      // 右上 = 绿
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: halfW, height: halfH))              // 左下 = 蓝
        context.setFillColor(CGColor(red: 1, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: halfW, y: 0, width: halfW, height: halfH))          // 右下 = 黄
        guard let image = context.makeImage() else { throw TestError("makeImage failed") }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw TestError("destination failed") }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw TestError("finalize failed") }
        try (data as Data).write(to: url)
        return url
    }

    /// 读 JPEG 缓冲的中心像素（用于判断区域属于哪个象限）。
    private func centerPixel(of jpeg: Data) -> (r: Int, g: Int, b: Int)? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
    }

    /// 区域解码：只解可见区域（Bridge/C1 式 tiled detail）。
    @Test func regionDecodeRendersOnlyVisibleArea() throws {
        let url = try makeQuadrantJPEG(width: 4000, height: 3000)
        defer { cleanup([url]) }
        // 右上象限（绿）——归一化 (0.5, 0, 0.5, 0.5)，左上原点。
        let region = try RAWDecoder.decodeRegion(
            path: url.path,
            normalizedRect: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5),
            maxPixel: 512
        )
        // 只解区域：输出像素应接近 maxPixel，而不是整图的 4000。
        #expect(region.regionWidth <= 512 && region.regionHeight <= 512)
        #expect(region.regionWidth >= 256, "区域解码不得退化成极小缩略图：\(region.regionWidth)")
        // 整图尺寸用于换算，必须是原始像素。
        #expect(region.fullWidth == 4000 && region.fullHeight == 3000)
        // 内容正确：中心像素是绿色象限（JPEG 有损，给出容差）。
        let pixel = try #require(centerPixel(of: region.buffer))
        #expect(pixel.g > 180 && pixel.r < 80 && pixel.b < 80, "区域内容必须是绿象限：\(pixel)")
    }

    @Test func regionDecodeClampsAndHandlesInvalidInput() throws {
        let url = try makeQuadrantJPEG(width: 800, height: 600)
        defer { cleanup([url]) }
        // 越界矩形被钳制（不抛错、输出仍在界内）。
        let clamped = try RAWDecoder.decodeRegion(
            path: url.path,
            normalizedRect: CGRect(x: 0.8, y: 0.8, width: 0.9, height: 0.9),
            maxPixel: 256
        )
        #expect(clamped.regionWidth >= 1 && clamped.regionHeight >= 1)
        #expect(clamped.regionWidth <= 256 && clamped.regionHeight <= 256)
        // 不支持扩展名 → 明确错误码（非静默）。
        #expect(throws: RAWDecoderError.self) {
            _ = try RAWDecoder.decodeRegion(
                path: "/tmp/gather-region.gif",
                normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                maxPixel: 256
            )
        }
    }
}
