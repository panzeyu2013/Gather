// desktop/native/gather-core/Tests/GatherCoreTests/MetadataIO/DeliveryFilePortTests.swift
// 交付文件端口的删除守卫：只允许元数据载体与受控备份，绝不删照片原片。

import Foundation
import Testing
import GatherDelivery
import GatherProtocol
import GatherTestSupport
@testable import GatherMetadataIO

@Suite("交付文件端口（删除守卫）")
struct DeliveryFilePortTests {
    private func makeTempFile(_ name: String) throws -> String {
        // task-43：目录统一走共享 TempHygiene 登记路径（文件内容仍真实落盘）。
        let dir = try GatherTestSupport.makeTempDir(prefix: "gather-port")
        let path = (dir as NSString).appendingPathComponent(name)
        try Data("x".utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    @Test("受控备份名可以删除（finalize 依赖）")
    func removesControlledBackups() async throws {
        let port = XMPDeliveryFilePort(SidecarXMPProvider())
        for name in ["a.xmp.gather-backup-123", "IMG_1.JPG.gather-header-abc"] {
            let path = try makeTempFile(name)
            defer { try? FileManager.default.removeItem(atPath: path) }
            try await port.removeFile(path)
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    @Test("用户文件绝不允许作为清理目标", arguments: [
        "IMG_1.jpg", "相册.gather-backup-1.jpg", "IMG_1.jpg.gather-header-edited.NEF",
        "a.xmp.gather-backup-final.txt", "notes.gather-header-x", "IMG_1.JPG.gather-header-"
    ])
    func refusesPhotoFile(_ name: String) async throws {
        let path = try makeTempFile(name)
        let directory = (path as NSString).deletingLastPathComponent
        #expect(DeliveryBackupPath.anchoredXMPPath(forBackupName: name, inDirectory: directory) == nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let port = XMPDeliveryFilePort(SidecarXMPProvider())
        var didThrow = false
        do {
            try await port.removeFile(path)
        } catch {
            didThrow = true
        }
        #expect(didThrow)
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test("sidecar 仍可删除")
    func removesSidecar() async throws {
        let path = try makeTempFile("IMG_1.xmp")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let port = XMPDeliveryFilePort(SidecarXMPProvider())
        try await port.removeFile(path)
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}
