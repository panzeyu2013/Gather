#if canImport(Vision)
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Vision

/// Owns the large image buffers handed to Vision. With CGImage input, Vision
/// can leave a purgeable IOSurface for each full frame and tile resident until
/// macOS reclaims it. A bounded pool lets Core Video reuse surfaces instead.
package final class FaceVisionBuffers {
    private struct Pool {
        let width: Int
        let height: Int
        let value: CVPixelBufferPool
    }

    private var pools: [Pool] = []

    package init() {}

    static func accepts(_ image: CGImage) -> Bool {
        // Leave at most 16 MiB of pixels per buffer even with larger custom
        // preview settings. Core Video may add row alignment padding.
        image.height > 0 && max(image.width, image.height) >= 1600
            && image.width <= (2048 * 2048) / image.height
            && image.bitsPerComponent == 8
            && image.colorSpace?.model == .rgb
            && (image.alphaInfo == .none || image.alphaInfo == .noneSkipFirst || image.alphaInfo == .noneSkipLast)
    }

    func handler(for image: CGImage) -> VNImageRequestHandler {
        guard let buffer = rasterize(image) else {
            return VNImageRequestHandler(cgImage: image, options: [:])
        }
        // The CI image preserves the RGB color attachment and uses Vision's
        // image path. The direct CVPixelBuffer path changes landmark results.
        return VNImageRequestHandler(ciImage: CIImage(cvPixelBuffer: buffer), options: [:])
    }

    private func rasterize(_ image: CGImage) -> CVPixelBuffer? {
        guard let colorSpace = image.colorSpace,
              let pool = pool(width: image.width, height: image.height) else { return nil }
        var output: CVPixelBuffer?
        let limits = [kCVPixelBufferPoolAllocationThresholdKey: 2] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &output) == kCVReturnSuccess,
              let output, Self.drawBGRA(image, into: output, colorSpace: colorSpace) else { return nil }
        return output
    }

    static func drawBGRA(_ image: CGImage, into output: CVPixelBuffer, colorSpace: CGColorSpace) -> Bool {
        guard CVPixelBufferGetWidth(output) == image.width,
              CVPixelBufferGetHeight(output) == image.height,
              CVPixelBufferGetPixelFormatType(output) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        // Copy actual alpha as well as RGB, including from opaque sources.
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let base = CVPixelBufferGetBaseAddress(output),
              let context = CGContext(
                data: base, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(output), space: colorSpace, bitmapInfo: bitmapInfo
              ) else { return false }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        return true
    }

    private func pool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let existing = pools.first(where: { $0.width == width && $0.height == height }) {
            return existing.value
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var value: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &value) == kCVReturnSuccess,
              let value else { return nil }
        // Full frame and tile sizes for the two common camera orientations.
        if pools.count == 4 { pools.removeFirst() }
        pools.append(Pool(width: width, height: height, value: value))
        return value
    }
}
#endif
