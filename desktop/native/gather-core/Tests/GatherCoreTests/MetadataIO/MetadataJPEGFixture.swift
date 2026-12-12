// 真实 JPEG 由 ImageIO 生成。无元数据的基图只编码一次，每个写回用例另建独立文件。
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

private let plainJPEG = Result { try encodeJPEG(iptc: nil) }

func metadataFixtureJPEG(iptc: [String: Any]? = nil) throws -> Data {
    guard let iptc else { return try plainJPEG.get() }
    return try encodeJPEG(iptc: iptc)
}

private func encodeJPEG(iptc: [String: Any]?) throws -> Data {
    let width = 48
    let height = 32
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    for y in 0..<height {
        for x in 0..<width {
            context.setFillColor(
                red: CGFloat(x) / CGFloat(width), green: CGFloat(y) / CGFloat(height),
                blue: 0.4, alpha: 1)
            context.fill(CGRect(x: x, y: y, width: 1, height: 1))
        }
    }
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(
        data, UTType.jpeg.identifier as CFString, 1, nil))
    var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
    if let iptc { properties[kCGImagePropertyIPTCDictionary] = iptc }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
    return data as Data
}

// MARK: - 多 APP13 夹具

/// 构造一个 APP13（Photoshop IRB）段：调用方给出 (resourceID, data) 列表。
func makeAPP13(_ resources: [(UInt16, Data)]) -> Data {
    var payload = Data("Photoshop 3.0\0".utf8)
    for (id, data) in resources {
        payload.append(contentsOf: [0x38, 0x42, 0x49, 0x4D])  // 8BIM
        payload.append(UInt8((id >> 8) & 0xFF))
        payload.append(UInt8(id & 0xFF))
        payload.append(0)  // Pascal 名长度 0
        payload.append(0)  // 奇数补齐
        let size = data.count
        payload.append(contentsOf: [
            UInt8((size >> 24) & 0xFF), UInt8((size >> 16) & 0xFF),
            UInt8((size >> 8) & 0xFF), UInt8(size & 0xFF),
        ])
        payload.append(data)
        if size % 2 == 1 { payload.append(0) }
    }
    var segment = Data([0xFF, 0xED])
    let length = payload.count + 2
    segment.append(UInt8((length >> 8) & 0xFF))
    segment.append(UInt8(length & 0xFF))
    segment.append(payload)
    return segment
}

/// 把 `segment` 插到第一个 APP13 之后（没有 APP13 时插到 SOI 之后）。
func injectAPP13(_ segment: Data, into data: Data) throws -> Data {
    let bytes = [UInt8](data)
    var index = 2
    while index + 3 < bytes.count {
        guard bytes[index] == 0xFF else { break }
        let marker = bytes[index + 1]
        if marker == 0xDA { break }
        let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
        let end = index + 2 + length
        if marker == 0xED {
            var out = Data(bytes[0..<end])
            out.append(segment)
            out.append(contentsOf: bytes[end...])
            return out
        }
        index = end
    }
    var out = Data(bytes[0..<2])
    out.append(segment)
    out.append(contentsOf: bytes[2...])
    return out
}
