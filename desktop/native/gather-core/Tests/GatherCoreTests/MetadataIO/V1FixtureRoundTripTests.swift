// 默认用 ImageIO 生成小样本。scripts/validation/run-v1-fixtures.sh 提供外部 100 张矩阵。
import Foundation
import Testing
import GatherProtocol
import GatherTestSupport
@testable import GatherMetadataIO

@Suite("JPEG 内嵌元数据往返")
struct V1FixtureRoundTripTests {
    @Test("写回 → 分别回读 XMP 与 IIM → 选择性清空 → 备份恢复")
    func fixturesRoundTrip() async throws {
        let directory = try makeTempDir(prefix: "gather-v1")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        if let path = ProcessInfo.processInfo.environment["GATHER_VALIDATION_FIXTURES"] {
            let files = try FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.lowercased() == "jpg" }
            let counts = ["A-full": 30, "B-iptc": 20, "C-xmp": 20, "D-unicode": 10, "E-large": 10, "F-bare": 10]
            let expected = Set(counts.flatMap { category, count in
                (1...count).map { category + String(format: "-%03d.jpg", $0) }
            })
            try #require(Set(files.map(\.lastPathComponent)) == expected)
            // 限制并发文件数，避免数百个文件句柄和 fsync 同时占用临时卷。
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, file) in files.enumerated() {
                    if index >= 4 { try await group.next() }
                    group.addTask {
                        try await Self.check(Data(contentsOf: file), name: file.lastPathComponent, in: directory,
                                             matrix: true)
                    }
                }
                try await group.waitForAll()
            }
            print("GATHER_V1_MATRIX files=\(files.count)")
        } else {
            let original = try metadataFixtureJPEG(iptc: ["Keywords": ["original"], "City": "Beijing"])
            try await Self.check(original, name: "默认.jpg", in: directory)
        }
        try Self.expectNoTemporaries(in: directory)
    }

    @Test("同一会话的并发备份只产生一份文件，放弃后清理")
    func concurrentBackup() async throws {
        let dir = try makeTempDir(prefix: "gather-backup")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = try metadataFixtureJPEG()
        let path = try writeTempFile(in: dir, name: "backup.jpg", content: original)
        let session = try #require(EmbeddedJPEGSession.open(photoPath: path, chunkBytes: 4096, hooks: .init()))
        var paths = Set<String>()
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 { group.addTask { try await session.writeHeaderBackup() } }
            for try await result in group { paths.insert(result) }
        }
        #expect(paths.count == 1)
        await session.abort()
        try Self.expectNoTemporaries(in: dir)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
    }

    @Test("损坏的 IIM 或 IRB 不可被当作空表覆盖，单改评分仍保留原 APP13", arguments: [false, true])
    func malformedIIM(damageContainer: Bool) async throws {
        let dir = try makeTempDir(prefix: "gather-bad-iim")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let data = try metadataFixtureJPEG()
        // 保留一条有效的非编辑字段，随后追加一个长度越界的 dataset。
        let damaged = Data([0x1C, 2, 110, 0, 1, 65, 0x1C, 2, 25, 0, 4, 66])
        var segment = makeAPP13([(PhotoshopIRB.iptcNAA, damaged)])
        if damageContainer { segment[4 + JPEGSegment.photoshopIdentifier.count] = 0 } // 破坏 8BIM
        let original = try injectAPP13(segment, into: data)
        let before = try JPEGDocument(data: original)
        let rating = try JPEGMetadataWriter.rewritten(
            document: before, attributes: MetadataWriteAttributes(rating: 3), target: "bad.jpg")
        #expect(try JPEGDocument(data: rating.data).photoshopIRBPayloads == before.photoshopIRBPayloads)
        let path = try writeTempFile(in: dir, name: "bad.jpg", content: original)
        let session = try #require(EmbeddedJPEGSession.open(photoPath: path, chunkBytes: 4096, hooks: .init()))
        try await Self.expectRejected(session, original: original, path: path)
        try Self.expectNoTemporaries(in: dir)
    }

    @Test("原片被同大小同修改时间的文件替换时，中止提交并保留外部版本")
    func replacedSource() async throws {
        let dir = try makeTempDir(prefix: "gather-external")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = try metadataFixtureJPEG()
        let path = try writeTempFile(in: dir, name: "swap.jpg", content: original)
        let url = URL(fileURLWithPath: path)
        let date = Date(timeIntervalSince1970: 1_760_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
        var bytes = original
        bytes[9] ^= 1
        let external = bytes
        let hooks = EmbeddedJPEGSessionHooks(beforeVerification: {
            try external.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
        })
        let session = try #require(EmbeddedJPEGSession.open(photoPath: path, chunkBytes: 4096, hooks: hooks))
        do {
            _ = try await session.commit(MetadataWriteAttributes(rating: 4))
            Issue.record("必须拒绝覆盖外部修改")
        } catch EmbeddedSessionError.externalConflict {}
        #expect(try Data(contentsOf: url) == external)
        try Self.expectNoTemporaries(in: dir)
    }

    @Test("校验后临时文件或备份被替换，保留原片和外部文件", arguments: [false, true])
    func replacedBeforeInstall(backup: Bool) async throws {
        let dir = try makeTempDir(prefix: "gather-install")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = try metadataFixtureJPEG()
        let path = try writeTempFile(in: dir, name: "commit.jpg", content: original)
        let hooks = EmbeddedJPEGSessionHooks(beforeInstall: {
            let marker = backup ? ".gather-header-" : ".gather-embedded-"
            let name = try #require(FileManager.default.contentsOfDirectory(atPath: dir).first { $0.contains(marker) })
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
            var bytes = try Data(contentsOf: url)
            bytes[bytes.count - 1] ^= 1
            try bytes.write(to: url, options: .atomic)
        })
        let session = try #require(EmbeddedJPEGSession.open(photoPath: path, chunkBytes: 4096, hooks: hooks))
        let saved = try await session.writeHeaderBackup()
        await #expect(throws: EmbeddedSessionError.self) {
            _ = try await session.commit(MetadataWriteAttributes(rating: 4))
        }
        await session.abort()
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
        #expect(FileManager.default.fileExists(atPath: saved) == backup)
    }

    private static func expectRejected(_ session: EmbeddedJPEGSession, original: Data, path: String) async throws {
        _ = try await session.writeHeaderBackup()
        do {
            _ = try await session.commit(MetadataWriteAttributes(keywords: ["new"]))
            Issue.record("不支持的 IIM 写回应被拒绝，文件为 \(path)")
        } catch EmbeddedJPEGError.layoutUnsupported {
            // 磁盘错误、意外异常和其他错误码必须继续向外抛出。
        }
        await session.abort()
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
    }

    private static func check(_ original: Data, name: String, in directory: String, matrix: Bool = false) async throws {
        let path = try writeTempFile(in: directory, name: name, content: original)
        let url = URL(fileURLWithPath: path)
        let before = try JPEGDocument(data: original)
        let session = try #require(EmbeddedJPEGSession.open(photoPath: path, chunkBytes: 4096, hooks: .init()))
        if matrix {
            let note = Comment(rawValue: name)
            let category = String(name.prefix(1))
            try #require((before.xmpPacket != nil) == ["A", "C", "D"].contains(category), note)
            if category == "E" {
                try #require(before.photoshopIRBPayloads.count > 1, note)
                return try await expectRejected(session, original: original, path: path)
            }
            try #require(before.photoshopIRBPayloads.count == (["A", "B", "D"].contains(category) ? 1 : 0), note)
            let expectedTitle = category == "D" ? "日本語タイトル" : "Gather Validation \(Int(name.dropLast(4).suffix(3)) ?? 0)"
            #expect(session.attributes.descriptive?.title == (category == "F" ? nil : expectedTitle), note)
        }

        let backup = try await session.writeHeaderBackup()
        var fields = DescriptiveMetadata()
        fields.set(.text("V1 caption"), for: .caption)
        fields.set(.text("V1 copyright"), for: .copyrightNotice)
        fields.set(.text("V1 title"), for: .title)
        fields.set(.text("Shanghai"), for: .city)
        fields.set(.text("V1 headline"), for: .headline)
        fields.set(.list(["V1 creator"]), for: .creator)
        let attributes = MetadataWriteAttributes(
            keywords: ["v1", "验证"], rating: 4, label: "Green", descriptive: fields, triageSignal: "keep")
        let report = try await session.commit(attributes)
        await session.abort() // 已提交的备份必须可以恢复。
        #expect(report.headerBackupPath == backup)
        #expect(report.scanDigest == before.scanDigest)
        let after = try JPEGDocument(data: Data(contentsOf: url))
        try verify(after, against: before, name: name, cleared: false)

        // 用回读会话直接清空，避免再读一遍原片。
        let reader = try #require(EmbeddedJPEGSession.open(photoPath: path, chunkBytes: 4096, hooks: .init()))
        #expect(reader.attributes.triageSignal == "keep")
        #expect(reader.attributes.descriptive?.caption == "V1 caption")
        var clear = DescriptiveMetadata()
        for field in [DescriptiveField.caption, .copyrightNotice, .title, .city] {
            clear.set(.text(""), for: field)
        }
        _ = try await reader.commit(MetadataWriteAttributes(keywords: [], descriptive: clear, triageSignal: ""))
        let final = try JPEGDocument(data: Data(contentsOf: url))
        try verify(final, against: before, name: name, cleared: true)
        let cleared = try #require(XMPPacketReader.attributes(segments: final.segments))
        #expect(cleared.descriptive?.caption == nil && cleared.keywords == nil && cleared.triageSignal == nil)
        try JPEGMetadataWriter.restore(photoPath: path, headerBackupPath: backup)
        #expect(try Data(contentsOf: url) == original, "还原文件必须逐字节相同 \(name)")
        try FileManager.default.removeItem(atPath: backup)
    }

    private static func verify(
        _ document: JPEGDocument, against before: JPEGDocument, name: String, cleared: Bool
    ) throws {
        let note = Comment(rawValue: name)
        #expect(document.scan == before.scan, note)
        #expect(document.segments.filter { !$0.isXMP && !$0.isPhotoshop }
            == before.segments.filter { !$0.isXMP && !$0.isPhotoshop }, note)
        // 分开解析，防止一份成功写入掩盖另一份缺失或清空失败。
        let packet = try #require(document.xmpPacket, note)
        let xmp = try #require(XMPPacketReader.read(xmpPacket: packet, photoshopIRBPayloads: []), note)
        let iim = try #require(XMPPacketReader.read(
            xmpPacket: nil, photoshopIRBPayloads: document.photoshopIRBPayloads), note)
        for result in [xmp.attributes, iim.attributes] {
            #expect(result.keywords == (cleared ? nil : ["v1", "验证"]), note)
            #expect(result.descriptive?.caption == (cleared ? nil : "V1 caption"), note)
            #expect(result.descriptive?.copyrightNotice == (cleared ? nil : "V1 copyright"), note)
            #expect(result.descriptive?.title == (cleared ? nil : "V1 title"), note)
            #expect(result.descriptive?.city == (cleared ? nil : "Shanghai"), note)
            #expect(result.descriptive?.headline == "V1 headline", note)
            #expect(result.descriptive?.creator == ["V1 creator"], note)
        }
        #expect(xmp.attributes.rating == 4 && xmp.attributes.label == "Green", note)
        #expect(xmp.attributes.triageSignal == (cleared ? nil : "keep"), note)
    }

    private static func expectNoTemporaries(in dir: String) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: dir)
        #expect(names.filter { $0.contains(".gather-embedded-") || $0.contains(".gather-header-") }.isEmpty)
    }
}
