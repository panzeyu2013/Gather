// desktop/native/gather-core/Tests/GatherCoreTests/MetadataIO/JPEGSegmentsTests.swift
// JPEG 段表：解析/重建的字节级不变量（原样重建相等、scan 哈希不变、超限显式失败）。
//
// 一律在测试内用 ImageIO 生成真实 JPEG（仓库不放二进制夹具），指纹只依赖生成器参数。

import Foundation
import Testing
import GatherProtocol
@testable import GatherMetadataIO

private func sampleIPTC() -> [String: Any] {
    [
        "Caption/Abstract": "旧标题",
        "CopyrightNotice": "(c) Gather",
        "Keywords": ["wedding", "probe"],
        "City": "Shanghai",
    ]
}

private func sampleXMPPacket(_ text: String) -> Data {
    let packet = """
    <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>\
    <x:xmpmeta xmlns:x="adobe:ns:meta/">\
    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
    <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">\
    <dc:description><rdf:Alt><rdf:li xml:lang="x-default">\(text)</rdf:li></rdf:Alt></dc:description>\
    </rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end="w"?>
    """
    return Data(packet.utf8)
}

@Suite("JPEG 段表（内嵌写盘底座）")
struct JPEGSegmentsTests {
    @Test("多个标准 XMP 包可无损保留，修改时拒绝丢弃其他包")
    func duplicateXMP() throws {
        let document = try JPEGDocument(data: metadataFixtureJPEG())
        let segments = document.segments.filter { !$0.isXMP } + ["A", "B"].map {
            JPEGSegment(marker: 0xE1, payload: JPEGSegment.xmpIdentifier + sampleXMPPacket($0))
        }
        let data = try JPEGHeaderWriter.rebuild(segments: segments) + document.scan
        #expect(try JPEGDocument(data: data).segments == segments)
        #expect(throws: EmbeddedJPEGError.self) {
            _ = try JPEGHeaderWriter.rebuild(segments: segments, xmp: .replace(sampleXMPPacket("新")))
        }
    }

    @Test("解析后原样重建必须字节级相等")
    func rebuildWithoutEditsIsIdentity() throws {
        let original = try metadataFixtureJPEG(iptc: sampleIPTC())
        let document = try JPEGDocument(data: original)
        let hasPhotoshopSegment = document.segments.contains { $0.isPhotoshop }
        #expect(hasPhotoshopSegment, "夹具必须带 APP13")
        #expect(try document.rebuilding() == original)
    }

    @Test("替换 XMP：包体落位、scan 哈希不变、其它段逐字节保留")
    func replacingXMDPreservesScan() throws {
        let original = try metadataFixtureJPEG(iptc: sampleIPTC())
        let document = try JPEGDocument(data: original)
        let packet = sampleXMPPacket("新标题")
        let rebuilt = try document.rebuilding(xmp: .replace(packet))
        let reparsed = try JPEGDocument(data: rebuilt)
        #expect(reparsed.xmpPacket == packet)
        #expect(reparsed.scanDigest == document.scanDigest)
        #expect(reparsed.photoshopIRB == document.photoshopIRB, "IPTC 段不得被 XMP 编辑波及")
        #expect(rebuilt.count != original.count || rebuilt == original)
    }

    @Test("无 XMP 时插入到 Exif/APP0 之后；再解析能读回")
    func insertsXMPWhenAbsent() throws {
        let original = try metadataFixtureJPEG()
        let document = try JPEGDocument(data: original)
        #expect(document.xmpPacket == nil, "夹具不应带 XMP")
        let packet = sampleXMPPacket("新增标题")
        let rebuilt = try document.rebuilding(xmp: .replace(packet))
        let reparsed = try JPEGDocument(data: rebuilt)
        #expect(reparsed.xmpPacket == packet)
        #expect(reparsed.segments.first?.marker == 0xE0, "APP0 必须仍在最前")
        #expect(reparsed.scanDigest == document.scanDigest)
    }

    @Test("清空 XMP 与 IPTC：两个段都消失，scan 不变")
    func removesBothSegments() throws {
        let original = try metadataFixtureJPEG(iptc: sampleIPTC())
        let seeded = try JPEGDocument(data: original)
            .rebuilding(xmp: .replace(sampleXMPPacket("待清空")))
        let seededDocument = try JPEGDocument(data: seeded)
        #expect(seededDocument.xmpPacket != nil)
        let cleared = try seededDocument.rebuilding(xmp: .remove, iptc: .remove)
        let reparsed = try JPEGDocument(data: cleared)
        #expect(reparsed.xmpPacket == nil)
        #expect(reparsed.photoshopIRB == nil)
        #expect(reparsed.scanDigest == seededDocument.scanDigest)
    }

    @Test("截断文件显式失败，不返回半解析结果")
    func truncatedFileThrows() throws {
        let original = try metadataFixtureJPEG(iptc: sampleIPTC())
        let document = try JPEGDocument(data: original)
        let truncated = original.prefix(Int(document.scanOffset) - 1)
        #expect(throws: EmbeddedJPEGError.self) {
            _ = try JPEGDocument(data: Data(truncated))
        }
    }

    @Test("多个 APP13：keep 原样保留、replace 合并全部 IRB（不得丢弃后续段）")
    func multiAPP13IsMergedAndPreserved() throws {
        let base = try metadataFixtureJPEG(iptc: sampleIPTC())
        let extra = makeAPP13([
            (0x0425, Data(repeating: 0xAA, count: 32)),
            (0x0409, Data([0x01, 0x02, 0x03])),
        ])
        let original = try injectAPP13(extra, into: base)

        let document = try JPEGDocument(data: original)
        #expect(document.photoshopIRBPayloads.count == 2, "夹具必须有两个 APP13")
        #expect(try document.rebuilding() == original, "keep 必须逐字节保留全部 APP13")

        // 合并全部资源的 IRB 后一次性写回：两个资源都必须还在（含非 0x0404）。
        var merged: [PhotoshopIRB] = []
        for payload in document.photoshopIRBPayloads {
            merged.append(contentsOf: try PhotoshopIRBList.parse(payload))
        }
        #expect(merged.contains { $0.resourceID == 0x0404 })
        #expect(merged.contains { $0.resourceID == 0x0425 })
        #expect(merged.contains { $0.resourceID == 0x0409 })

        let rebuilt = try document.rebuilding(iptc: .replace(merged))
        let reparsed = try JPEGDocument(data: rebuilt)
        #expect(reparsed.scanDigest == document.scanDigest)
        #expect(reparsed.photoshopIRBPayloads.count == 1, "合并后只写一个 APP13")
        let survivors = try PhotoshopIRBList.parse(try #require(reparsed.photoshopIRB))
        #expect(Set(survivors.map(\.resourceID)) == Set([0x0404, 0x0425, 0x0409]))
    }

    @Test("多个 0x0404 IIM：写回显式失败，不静默只改首段")
    func multipleIIMResourcesFailClosed() throws {
        let base = try metadataFixtureJPEG(iptc: sampleIPTC())
        let document = try JPEGDocument(data: base)
        let baseResources = try PhotoshopIRBList.parse(try #require(document.photoshopIRB))
        let iim = try #require(baseResources.first { $0.resourceID == PhotoshopIRB.iptcNAA }?.data)
        let extra = makeAPP13([(PhotoshopIRB.iptcNAA, iim)])
        let original = try injectAPP13(extra, into: base)
        let before = try JPEGDocument(data: original)
        #expect(before.photoshopIRBPayloads.count == 2, "夹具必须有两个 APP13")
        #expect(before.photoshopIRBPayloads.compactMap { payload in
            (try? PhotoshopIRBList.parse(payload))?.filter {
                $0.resourceID == PhotoshopIRB.iptcNAA
            }.count
        }.reduce(0, +) == 2, "夹具必须有两个 0x0404 IIM")

        do {
            _ = try JPEGMetadataWriter.rewritten(
                data: original,
                attributes: MetadataWriteAttributes(
                    descriptive: DescriptiveMetadata(caption: "new")),
                target: "IMG_0001.jpg")
            Issue.record("多个 IIM 资源必须显式失败，不能只改首段")
        } catch let error as EmbeddedJPEGError {
            #expect(error.code == "EMBEDDED_LAYOUT_UNSUPPORTED")
        }
    }

    @Test("资源区超 64KB：按资源边界拆成多个 APP13，回读资源一个不少")
    func oversizeIRBSplitsAcrossSegments() throws {
        let document = try JPEGDocument(data: metadataFixtureJPEG())
        let big = (0..<6).map { index in
            PhotoshopIRB(resourceID: UInt16(0x0500 + index), name: Data(), data: Data(repeating: 0x5A, count: 20_000))
        }
        let rebuilt = try document.rebuilding(iptc: .replace(big))
        let reparsed = try JPEGDocument(data: rebuilt)
        #expect(reparsed.photoshopIRBPayloads.count > 1, "6×20KB 必须被拆段")
        var restored: [PhotoshopIRB] = []
        for payload in reparsed.photoshopIRBPayloads {
            restored.append(contentsOf: try PhotoshopIRBList.parse(payload))
        }
        #expect(restored == big)
        #expect(reparsed.scanDigest == document.scanDigest)
    }

    @Test("非 JPEG 显式失败")
    func nonJPEGThrows() throws {
        #expect(throws: EmbeddedJPEGError.self) {
            _ = try JPEGDocument(data: Data("not a jpeg".utf8))
        }
    }

    @Test("段超限（> 65533 载荷）显式失败，不静默截断")
    func oversizeSegmentThrows() throws {
        let document = try JPEGDocument(data: metadataFixtureJPEG())
        let huge = Data(repeating: 0x20, count: 70_000)
        #expect(throws: EmbeddedJPEGError.self) {
            _ = try document.rebuilding(xmp: .replace(huge))
        }
    }
}
