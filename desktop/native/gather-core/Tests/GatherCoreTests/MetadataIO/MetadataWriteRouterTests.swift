// desktop/native/gather-core/Tests/GatherCoreTests/MetadataIO/MetadataWriteRouterTests.swift
// 写目标策略与路由：JPEG 内嵌 / sidecar / RAW 的选择，以及 backup→write→restore 闭环。

import Foundation
import Testing
import GatherTestSupport
import GatherProtocol
@testable import GatherMetadataIO


private func makeRouterDir() throws -> String {
    // task-45：统一走 GatherTestSupport.makeTempDir（TempHygiene 登记；行为等价）。
    try GatherTestSupport.makeTempDir(prefix: "gather-router")
}

@Suite("元数据写目标路由")
struct MetadataWriteRouterTests {

    @Test("策略表：非 JPEG/已有 sidecar/模式")
    func policyTable() {
        #expect(MetadataTargetPolicy.resolve(
            photoPath: "/a.CR3", mode: "embedded", sidecarExists: false, isJPEG: false) == .sidecar)
        #expect(MetadataTargetPolicy.resolve(
            photoPath: "/a.jpg", mode: "embedded", sidecarExists: true, isJPEG: true) == .sidecar)
        #expect(MetadataTargetPolicy.resolve(
            photoPath: "/a.jpg", mode: "embedded", sidecarExists: false, isJPEG: true) == .embedded)
        #expect(MetadataTargetPolicy.resolve(
            photoPath: "/a.JPG", mode: "auto", sidecarExists: false, isJPEG: true) == .embedded)
        #expect(MetadataTargetPolicy.resolve(
            photoPath: "/a.jpg", mode: "sidecar", sidecarExists: false, isJPEG: true) == .sidecar)
        #expect(MetadataTargetPolicy.resolve(
            photoPath: "/a.jpg", mode: "unknown", sidecarExists: false, isJPEG: true) == .sidecar)
    }

    @Test("独立 JPEG + embedded：写进 JPEG，不创建 .xmp")
    func writesEmbeddedWithoutSidecar() async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("IMG_0001.jpg")
        try metadataFixtureJPEG().write(to: URL(fileURLWithPath: path))
        let router = MetadataWriteRouter(modeProvider: { "embedded" })
        #expect(router.target(for: path).kind == .embedded)

        var descriptive = DescriptiveMetadata()
        descriptive.set(.text("内嵌标题"), for: .caption)
        try await router.writeAttributes(
            photoPath: path, attributes: MetadataWriteAttributes(descriptive: descriptive))

        let sidecarPath = SidecarXMPProvider.resolveSidecarPath(path)
        #expect(!FileManager.default.fileExists(atPath: sidecarPath), "内嵌模式不得创建 sidecar")
        let attributes = try await router.readAttributes(photoPath: path)
        #expect(attributes.descriptive?.caption == "内嵌标题")
    }

    @Test("已有 .xmp：即使模式为 embedded 也写 sidecar（一份真相）")
    func sidecarWinsWhenPresent() async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("IMG_0002.jpg")
        try metadataFixtureJPEG().write(to: URL(fileURLWithPath: path))
        let sidecarPath = SidecarXMPProvider.resolveSidecarPath(path)
        try Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><rdf:Description rdf:about=\"\"/></rdf:RDF></x:xmpmeta>".utf8)
            .write(to: URL(fileURLWithPath: sidecarPath))

        let router = MetadataWriteRouter(modeProvider: { "embedded" })
        #expect(router.target(for: path).kind == .sidecar)
        var descriptive = DescriptiveMetadata()
        descriptive.set(.text("sidecar 标题"), for: .caption)
        try await router.writeAttributes(
            photoPath: path, attributes: MetadataWriteAttributes(descriptive: descriptive))
        let sidecarAttributes = try await SidecarXMPProvider().readAttributes(photoPath: path)
        #expect(sidecarAttributes.descriptive?.caption == "sidecar 标题")
    }

    @Test("RAW 永远走 sidecar")
    func rawAlwaysSidecar() async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("IMG_0003.CR3")
        try Data([0x00]).write(to: URL(fileURLWithPath: path))
        let router = MetadataWriteRouter(modeProvider: { "auto" })
        #expect(router.target(for: path).kind == .sidecar)
    }

    @Test("embedded backup → write → restore：元数据回到原值")
    func backupWriteRestore() async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("IMG_0004.jpg")
        try metadataFixtureJPEG().write(to: URL(fileURLWithPath: path))
        let router = MetadataWriteRouter(modeProvider: { "embedded" })

        var descriptive = DescriptiveMetadata()
        descriptive.set(.text("写入值"), for: .caption)
        let backup = try await router.backup(photoPath: path)
        #expect(!backup.isEmpty)
        try await router.writeAttributes(
            photoPath: path, attributes: MetadataWriteAttributes(descriptive: descriptive))
        let written = try await router.readAttributes(photoPath: path)
        #expect(written.descriptive?.caption == "写入值")

        try await router.restore(photoPath: path, backupPath: backup)
        let restored = try await router.readAttributes(photoPath: path)
        #expect(restored.descriptive?.caption == nil)
    }


    @Test("RAW 兄弟存在时 JPEG 跟随 sidecar，避免两个真相源", arguments: ["CR3", "NRW", "x3f", "EIP"])
    func rawSiblingForcesSidecar(ext: String) throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let jpegPath = dir + "/IMG_0001.JPG"
        try metadataFixtureJPEG().write(to: URL(fileURLWithPath: jpegPath))
        // 同 basename 的 RAW 兄弟。
        try Data("raw".utf8).write(to: URL(fileURLWithPath: dir + "/IMG_0001." + ext))
        let router = MetadataWriteRouter(modeProvider: { "AUTO" })
        let target = router.target(for: jpegPath)
        #expect(target.kind == .sidecar, "有 RAW 兄弟时不能写内嵌")
        #expect(target.writePath.hasSuffix(".xmp"))
    }

    @Test("损坏的备份头不能替换当前原片", arguments: [true, false])
    func rejectsDamagedBackup(truncated: Bool) async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = try metadataFixtureJPEG()
        let path = try writeTempFile(in: dir, name: "backup.jpg", content: original)
        let router = MetadataWriteRouter { "embedded" }
        let backup = try await router.backup(photoPath: path)
        var bytes = try Data(contentsOf: URL(fileURLWithPath: backup))
        if truncated {
            bytes = Data([0xFF, 0xD8])
        } else {
            // 量化表长度仍合法，但源 JPEG 的熵编码数据不能与别的量化表拼接。
            let table = try #require(bytes.range(of: Data([0xFF, 0xDB])))
            bytes[table.upperBound + 3] ^= 1
        }
        try bytes.write(to: URL(fileURLWithPath: backup))
        await #expect(throws: MetadataWriteRouterError.self) {
            try await router.restore(photoPath: path, backupPath: backup)
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
    }

    @Test("备份后原片或写入目标发生变化，拒绝重写首次备份和外部文件", arguments: ["header", "replacement", "sidecar"])
    func externalEditAfterBackup(change: String) async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let data = try metadataFixtureJPEG()
        let path = try writeTempFile(in: dir, name: "external.jpg", content: data)
        let router = MetadataWriteRouter { "embedded" }
        let backup = URL(fileURLWithPath: try await router.backup(photoPath: path))
        let saved = try Data(contentsOf: backup)
        let photo = URL(fileURLWithPath: path)
        let sidecar = URL(fileURLWithPath: TSPath.xmpSidecarPath(path))
        let changed: Data
        switch change {
        case "header":
            changed = try JPEGMetadataWriter.rewritten(
                data: data, attributes: MetadataWriteAttributes(rating: 2), target: path).data
            try changed.write(to: photo, options: .atomic)
        case "replacement":
            changed = data
            try changed.write(to: photo, options: .atomic)
        default:
            changed = data
            try Data("<xmp/>".utf8).write(to: sidecar)
        }
        await #expect(throws: MetadataWriteRouterError.self) {
            try await router.writeAttributes(photoPath: path, attributes: MetadataWriteAttributes(rating: 4))
        }
        #expect(try Data(contentsOf: photo) == changed)
        #expect(try Data(contentsOf: backup) == saved)
        if change == "sidecar" { #expect(try Data(contentsOf: sidecar) == Data("<xmp/>".utf8)) }
    }

    @Test("待写入的备份丢失时保留磁盘原件", arguments: [false, true])
    func missingBackup(sidecar: Bool) async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try writeTempFile(in: dir, name: "lost.jpg", content: metadataFixtureJPEG())
        let router = MetadataWriteRouter { "embedded" }
        if sidecar {
            try await SidecarXMPProvider().writeAttributes(photoPath: path, attributes: .init(rating: 1))
        }
        let target = URL(fileURLWithPath: router.target(for: path).writePath)
        let original = try Data(contentsOf: target)
        let backup = try await router.backup(photoPath: path)
        try FileManager.default.removeItem(atPath: backup)
        await #expect(throws: MetadataWriteRouterError.self) {
            try await router.writeAttributes(photoPath: path, attributes: .init(rating: 5))
        }
        #expect(try Data(contentsOf: target) == original)
    }

    @Test("侧车备份后移除侧车或 RAW 兄弟，不能改为写 JPEG", arguments: ["xmp", "CR3"])
    func lostSibling(ext: String) async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let data = try metadataFixtureJPEG()
        let path = try writeTempFile(in: dir, name: "source.jpg", content: data)
        let sibling = try writeTempFile(in: dir, name: "source." + ext, content: Data("original".utf8))
        let router = MetadataWriteRouter { "auto" }
        let backup = try await router.backup(photoPath: path)
        #expect(backup.isEmpty == (ext == "CR3"))
        try FileManager.default.removeItem(atPath: sibling)
        await #expect(throws: MetadataWriteRouterError.self) {
            try await router.writeAttributes(photoPath: path, attributes: MetadataWriteAttributes(rating: 4))
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == data)
        if !backup.isEmpty { #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == Data("original".utf8)) }
    }

    @Test("同名侧车是断链时保护 JPEG，备份拒绝跟随链接", arguments: [false, true])
    func brokenSidecar(raw: Bool) async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try writeTempFile(in: dir, name: "link.jpg", content: metadataFixtureJPEG())
        try FileManager.default.createSymbolicLink(
            atPath: TSPath.xmpSidecarPath(path), withDestinationPath: path + ".missing")
        if raw { _ = try writeTempFile(in: dir, name: "link.NEF", content: Data()) }
        let router = MetadataWriteRouter { "auto" }
        #expect(router.target(for: path).kind == .sidecar)
        await #expect(throws: SidecarXMPError.self) { _ = try await router.backup(photoPath: path) }
    }

    @Test("SOS 标记跨越 64 KiB 读取边界时，头部备份与多块扫描数据可逐字节还原")
    func splitScanMarker() async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let document = try JPEGDocument(data: metadataFixtureJPEG())
        let padding = JPEGSegment(marker: 0xEF, payload: Data(count: 65535 - Int(document.scanOffset) - 4))
        let header = try JPEGHeaderWriter.rebuild(segments: document.segments + [padding])
        let data = header + document.scan + Data(count: 2 << 20)
        let path = try writeTempFile(in: dir, name: "split.jpg", content: data)
        let router = MetadataWriteRouter { "embedded" }
        let backup = try await router.backup(photoPath: path)
        #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == header)
        let edited = try JPEGMetadataWriter.rewritten(
            data: data, attributes: MetadataWriteAttributes(rating: 2), target: path)
        let photo = URL(fileURLWithPath: path)
        try edited.data.write(to: photo, options: .atomic)
        try await router.restore(photoPath: path, backupPath: backup)
        #expect(try Data(contentsOf: photo) == data)
    }

    @Test("恢复按备份文件名末尾的标记分派，不能把 JPEG 头写入新建的侧车")
    func backupMarkerInPhotoName() async throws {
        let dir = try makeRouterDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let data = try metadataFixtureJPEG()
        let path = try writeTempFile(in: dir, name: "A.gather-backup-trip.jpg", content: data)
        let router = MetadataWriteRouter { "embedded" }
        let backup = try await router.backup(photoPath: path)
        try await router.writeAttributes(photoPath: path, attributes: MetadataWriteAttributes(rating: 2))
        let sidecar = URL(fileURLWithPath: TSPath.xmpSidecarPath(path))
        let external = Data("<xmp/>".utf8)
        try external.write(to: sidecar)
        try await router.restore(photoPath: path, backupPath: backup)
        #expect(try Data(contentsOf: sidecar) == external)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == data)
    }
}
