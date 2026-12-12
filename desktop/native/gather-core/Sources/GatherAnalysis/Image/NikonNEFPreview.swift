#if canImport(ImageIO)
import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// The full-size Nikon Z 8 JPEG carries neither the NEF's Nikon color-space
/// tag nor its TIFF orientation. Restore both for the verified face preview.
enum NikonNEFPreview {
    private static let analysisDimension = 2048

    static func image(path: String, maxDimension: Int) -> CGImage? {
        guard maxDimension == analysisDimension, (path as NSString).pathExtension.lowercased() == "nef",
              let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? file.close() }
        guard let length = try? file.seekToEnd(), let size = Int(exactly: length) else { return nil }
        let reader = Reader(file: file, size: size)
        guard let preview = reader.preview(),
              let bytes = reader.jpegData(preview),
              let source = CGImageSourceCreateWithData(bytes, nil),
              let image = RAWDecoder.makeImage(from: source, maxPixel: maxDimension),
              image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.bitmapInfo.rawValue == CGImageAlphaInfo.noneSkipFirst.rawValue,
              image.width == (preview.orientation == 1 ? 2048 : 1365),
              image.height == (preview.orientation == 1 ? 1365 : 2048),
              let profile = CGColorSpace(name: preview.colorSpace) else { return nil }
        return image.copy(colorSpace: profile)
    }

    private struct Preview {
        let offset: Int
        let length: Int
        let orientation: UInt8
        let colorSpace: CFString
    }

    private struct Field {
        let type: UInt16
        let count: Int
        let value: Int

        var short: Int? { type == 3 && count == 1 ? value & 0xffff : nil }
        var long: Int? { type == 4 && count == 1 ? value : nil }
    }

    private struct Reader {
        let file: FileHandle
        let size: Int

        func read(_ count: Int, at offset: Int) -> Data? {
            guard offset >= 0, count > 0, offset <= size, count <= size - offset else { return nil }
            do {
                try file.seek(toOffset: UInt64(offset))
                guard let data = try file.read(upToCount: count), data.count == count else { return nil }
                return data
            } catch { return nil }
        }

        func jpegData(_ preview: Preview) -> CFData? {
            let prefixSize = preview.orientation == 6 ? portraitHeader.count - 2 : 0
            let bufferSize = preview.length + prefixSize
            guard preview.offset >= 0, preview.offset <= size, preview.length <= size - preview.offset,
                  let buffer = malloc(bufferSize) else { return nil }
            var transferred = false
            defer { if !transferred { free(buffer) } }

            let bytes = buffer.bindMemory(to: UInt8.self, capacity: bufferSize)
            let jpeg = bytes + prefixSize
            var bytesRead = 0
            while bytesRead < preview.length {
                let count = pread(file.fileDescriptor, jpeg + bytesRead, preview.length - bytesRead,
                                  off_t(preview.offset + bytesRead))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return nil }
                bytesRead += count
            }
            guard isSupportedJPEG(UnsafeRawBufferPointer(start: jpeg, count: preview.length)) else { return nil }
            if prefixSize > 0 {
                // The header replaces the original two SOI bytes, leaving the payload in place.
                portraitHeader.withUnsafeBytes { header in
                    buffer.copyMemory(from: header.baseAddress!, byteCount: header.count)
                }
            }

            guard let data = CFDataCreateWithBytesNoCopy(nil, bytes, bufferSize, kCFAllocatorMalloc) else { return nil }
            transferred = true
            return data
        }

        func preview() -> Preview? {
            guard let root = firstDirectory(in: 0..<size),
                  ascii(root[0x010f]) == "NIKON CORPORATION",
                  ascii(root[0x0110]) == "NIKON Z 8",
                  ascii(root[0x0131]) == "Ver.02.10",
                  root[0x8773] == nil,
                  let orientation = root[0x0112]?.short, orientation == 1 || orientation == 6,
                  let subIFDs = root[0x014a], subIFDs.type == 4, subIFDs.count == 6,
                  let offsets = read(4 * subIFDs.count, at: subIFDs.value),
                  // Nikon stores the full-size JpgFromRaw in the first SubIFD.
                  let image = directory(at: offsets.littleEndianUInt32(at: 0), in: 0..<size),
                  image[0x0103]?.short == 6,
                  image[0x8773] == nil,
                  image[0x0112] == nil || image[0x0112]?.short == orientation,
                  let offset = image[0x0201]?.long, let length = image[0x0202]?.long,
                  (4...32 * 1024 * 1024).contains(length),
                  let exifOffset = root[0x8769]?.long,
                  let exif = directory(at: exifOffset, in: 0..<size),
                  exif[0xa001] == nil, exif[0x8773] == nil,
                  let maker = exif[0x927c], maker.type == 7, maker.count > 18,
                  maker.value <= size, maker.count <= size - maker.value,
                  let stamp = read(10, at: maker.value), stamp.starts(with: [78, 105, 107, 111, 110, 0, 2]),
                  let tags = firstDirectory(in: (maker.value + 10)..<(maker.value + maker.count)),
                  let color = tags[0x001e]?.short else { return nil }

            let profile: CFString
            switch color {
            case 1: profile = CGColorSpace.sRGB
            case 2: profile = CGColorSpace.adobeRGB1998
            default: return nil
            }
            return Preview(offset: offset, length: length, orientation: UInt8(orientation), colorSpace: profile)
        }

        private func ascii(_ field: Field?) -> String? {
            guard let field, field.type == 2, (5...64).contains(field.count),
                  let text = read(field.count, at: field.value), text.last == 0 else { return nil }
            let content = text.prefix(while: { $0 != 0 })
            guard text.dropFirst(content.count).allSatisfy({ $0 == 0 }) else { return nil }
            return String(bytes: content, encoding: .ascii)
        }

        private func firstDirectory(in range: Range<Int>) -> [UInt16: Field]? {
            guard range.count >= 8, let header = read(8, at: range.lowerBound),
                  header.starts(with: [0x49, 0x49, 0x2a, 0x00]) else { return nil }
            let offset = header.littleEndianUInt32(at: 4)
            guard offset >= 8, offset < range.count else { return nil }
            return directory(at: range.lowerBound + offset, in: range)
        }

        private func directory(at offset: Int, in range: Range<Int>) -> [UInt16: Field]? {
            guard offset >= range.lowerBound, offset <= range.upperBound - 6,
                  let header = read(2, at: offset) else { return nil }
            let count = Int(header.littleEndianUInt16(at: 0))
            let length = count * 12
            guard count <= 512, length <= range.upperBound - offset - 6,
                  let entries = read(length, at: offset + 2) else { return nil }
            var fields: [UInt16: Field] = [:]
            fields.reserveCapacity(count)
            for start in stride(from: 0, to: length, by: 12) {
                let tag = entries.littleEndianUInt16(at: start)
                let field = Field(type: entries.littleEndianUInt16(at: start + 2),
                                  count: entries.littleEndianUInt32(at: start + 4),
                                  value: entries.littleEndianUInt32(at: start + 8))
                guard fields.updateValue(field, forKey: tag) == nil else { return nil }
            }
            return fields
        }
    }

    static func isSupportedJPEG(_ data: Data) -> Bool {
        data.withUnsafeBytes { isSupportedJPEG($0) }
    }

    private static func isSupportedJPEG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8,
              bytes[bytes.count - 2] == 0xff, bytes[bytes.count - 1] == 0xd9 else { return false }
        var offset = 2
        var sawFrame = false
        while offset <= bytes.count - 4, bytes[offset] == 0xff {
            let marker = bytes[offset + 1]
            let length = Int(bytes[offset + 2]) * 256 + Int(bytes[offset + 3])
            guard length >= 2, length <= bytes.count - offset - 2 else { return false }
            switch marker {
            case 0xe1, 0xe2:
                // Leave embedded Exif or ICC metadata to the NEF decoder.
                return false
            case 0xc0:
                guard length == 17, !sawFrame, bytes[offset + 4] == 8, bytes[offset + 9] == 3 else { return false }
                let height = Int(bytes[offset + 5]) * 256 + Int(bytes[offset + 6])
                let width = Int(bytes[offset + 7]) * 256 + Int(bytes[offset + 8])
                guard width == 8256, height == 5504 else { return false }
                sawFrame = true
            case 0xda:
                return sawFrame && length == 12 && bytes[offset + 4] == 3
            default:
                break
            }
            offset += length + 2
        }
        return false
    }

    /// An Exif APP1 with orientation 6 lets ImageIO rotate during thumbnail creation.
    private static let portraitHeader: [UInt8] = [
        // SOI, APP1 marker, segment length and Exif identifier.
        0xff, 0xd8, 0xff, 0xe1, 0x00, 0x22, 0x45, 0x78, 0x69, 0x66, 0x00, 0x00,
        // Little-endian TIFF header, followed by one SHORT Orientation entry.
        0x49, 0x49, 0x2a, 0x00, 0x08, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x12, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    ]
}

private extension Data {
    func littleEndianUInt16(at offset: Int) -> UInt16 {
        withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
    }

    func littleEndianUInt32(at offset: Int) -> Int {
        withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
    }
}
#endif
