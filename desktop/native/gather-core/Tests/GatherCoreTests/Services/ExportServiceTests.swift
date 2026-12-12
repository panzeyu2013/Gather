// desktop/native/gather-core/Tests/GatherCoreTests/Services/ExportServiceTests.swift
// ExportService 交付契约：复制/sidecar、断点续传、指纹、变体与取消隔离。
//
// 职责：
// 1. original 导出复制原图与 XMP sidecar，preview 与 execute 一致，resume 跳过已完成；
// 2. deliveryFingerprint 纳入 photoId 与 sidecar 版本，区分同内容不同照片、新交付与续传；
// 3. 拒绝导出到源目录内；JPEG 转换走 ImageIO；时间占位符固定 24 小时制；
// 4. 变体策略（preferred/all）与导入顺序稳定；丢弃/筛选只导出保留项；
// 5. 同一会话两次取消互不影响。
//
// 边界：内存 SchemaCurrent 库 + 临时目录中的真实文件；ImageIO 用例用
// #if canImport(ImageIO) 门控；不触网、不写真实 Application Support。
import Foundation
import Testing
#if canImport(ImageIO)
import ImageIO
import CoreGraphics
#endif
import GatherTestSupport
@testable import GatherProtocol
@testable import GatherPersistence
@testable import GatherAnalysis
@testable import GatherApplication

private func makeExportDatabase() throws -> DBConnection {
    let db = try makeTestDB()
    return db
}

private func seedExportPhoto(
    _ db: DBConnection,
    sessionId: String,
    photoId: String,
    filepath: String
) throws {
    _ = try db.prepare("""
        INSERT INTO photos (id, session_id, filepath, filename, checksum, status,
          asset_id, asset_file_id, width, height, created_at, updated_at)
        VALUES (?, ?, ?, ?, '', 'ready', NULL, NULL, 32, 24,
          '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')
    """).run([
        .text(photoId), .text(sessionId), .text(filepath),
        .text(URL(fileURLWithPath: filepath).lastPathComponent),
    ])
}

@Suite("ExportService")
struct ExportServiceTests {
    @Test("A planned second job preserves the first job's XMP", arguments: [nil, "same", "different"] as [String?])
    func interleavedExportsNeverReplaceSidecar(secondSidecar: String?) throws {
        let db = try makeExportDatabase()
        let root = URL(fileURLWithPath: try makeTempDir(prefix: "gather-export-shared-xmp"), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceA = root.appendingPathComponent("a", isDirectory: true)
        let sourceB = root.appendingPathComponent("b", isDirectory: true)
        let destination = root.appendingPathComponent("output", isDirectory: true)
        let sessions = SessionRepo(connection: db)
        let sessionA = try sessions.create(name: "A", source: "local", sourcePath: sourceA.path)
        let sessionB = try sessions.create(name: "B", source: "local", sourcePath: sourceB.path)
        for directory in [sourceA, sourceB] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let raw = sourceA.appendingPathComponent("photo.NEF")
        let jpeg = sourceB.appendingPathComponent("photo.jpg")
        let outputRAW = destination.appendingPathComponent(raw.lastPathComponent)
        let outputJPEG = destination.appendingPathComponent(jpeg.lastPathComponent)
        let outputXMP = destination.appendingPathComponent("photo.xmp")
        let firstPayload = Data("same".utf8)
        try Data("raw bytes".utf8).write(to: raw)
        try Data("jpeg bytes".utf8).write(to: jpeg)
        try firstPayload.write(to: sourceA.appendingPathComponent("photo.xmp"))
        if let secondSidecar {
            try Data(secondSidecar.utf8).write(to: sourceB.appendingPathComponent("photo.xmp"))
        }
        try seedExportPhoto(db, sessionId: sessionA.id, photoId: "raw-a", filepath: raw.path)
        try seedExportPhoto(db, sessionId: sessionB.id, photoId: "jpg-b", filepath: jpeg.path)
        let service = ExportService(photoRepo: PhotoRepo(connection: db), sessionRepo: sessions, connection: db)
        let options = ExportOptions(
            scope: .session, format: .original, naming: ExportNaming(pattern: "{original}"),
            includeXmp: true, destination: destination.path)
        var first: Result<(ExportResult, FileVersion), Error>?

        // B freezes its names while the destination is empty, then A publishes
        // a different primary extension and their common XMP before B resumes.
        let second = try service.execute(
            sessionId: sessionB.id, options: options, runId: "job-b",
            resume: NativeExportResumeState(onPlanReady: {
                first = Result {
                    let result = try service.execute(sessionId: sessionA.id, options: options, runId: "job-a")
                    return (result, try FileVersion(outputXMP.path))
                }
            }))
        let firstRun = try #require(first)
        let (firstResult, firstVersion) = try firstRun.get()
        #expect(firstResult.exported == 1)
        #expect(try Data(contentsOf: outputRAW) == Data("raw bytes".utf8))
        #expect(try Data(contentsOf: outputXMP) == firstPayload)
        #expect(try FileVersion(outputXMP.path) == firstVersion)

        let preview = try service.preview(
            sessionId: sessionB.id, options: options,
            resumedNames: ["jpg-b": "photo.jpg"],
            completedPhotoIds: second.exported == 1 ? ["jpg-b"] : [])
        if secondSidecar == "different" {
            #expect(second.errors == ["photo.jpg: EXPORT_XMP_CONFLICT"])
            #expect(second.exported == 0)
            #expect(second.failed == 1)
            #expect(!FileManager.default.fileExists(atPath: outputJPEG.path))
            #expect(preview.files.first?.issue == ExportServiceError.xmpConflict.description)
            #expect(preview.issueCount == 1)

            // A verified photo created by an earlier attempt remains intact
            // if the XMP conflicts on replay.
            try Data("jpeg bytes".utf8).write(to: outputJPEG)
            let savedPrimary = try FileVersion(outputJPEG.path)
            let replay = try service.execute(
                sessionId: sessionB.id, options: options, runId: "job-b",
                resume: NativeExportResumeState(destinations: ["jpg-b": "photo.jpg"]))
            #expect(replay.errors == second.errors)
            #expect(try FileVersion(outputJPEG.path) == savedPrimary)
            #expect(try FileVersion(outputXMP.path) == firstVersion)
        } else {
            #expect(second.exported == 1)
            #expect(second.failed == 0)
            #expect(try Data(contentsOf: outputJPEG) == Data("jpeg bytes".utf8))
        }
        #expect(preview.sidecarCount == 0)
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        #expect(!names.contains { $0.hasSuffix(".part") })
    }

    @Test("Atomic publication never clobbers an occupied sidecar", arguments: ["same", "different"])
    func atomicSidecarPublicationRechecksTheWinner(secondPayload: String) async throws {
        let root = URL(fileURLWithPath: try makeTempDir(prefix: "gather-export-xmp-race"), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("photo.xmp")
        let payloadA = Data("same".utf8)
        let payloadB = Data(secondPayload.utf8)
        let stageA = root.appendingPathComponent("a.part")
        let stageB = root.appendingPathComponent("b.part")
        try payloadA.write(to: stageA)
        try payloadB.write(to: stageB)
        let results = await withTaskGroup(of: Bool.self) { group in
            for (stage, payload) in [(stageA, payloadA), (stageB, payloadB)] {
                group.addTask {
                    do {
                        try ExportService.installExportSidecar(stage, at: target, matching: payload)
                        return true
                    } catch {
                        #expect(error as? ExportServiceError == .xmpConflict)
                        return false
                    }
                }
            }
            var accepted = 0
            for await success in group where success { accepted += 1 }
            return accepted
        }
        #expect(results == (secondPayload == "same" ? 2 : 1))
        let actual = try Data(contentsOf: target)
        #expect(actual == payloadA || actual == payloadB)
    }

    @Test func copiesOriginalSidecarAndResumesFromCheckpoint() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-export-source-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-export-destination-" + UUID().uuidString, isDirectory: true)
        let legacyDestination = testTempRoot()
            .appendingPathComponent("gather-export-legacy-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(at: legacyDestination)
        }

        let input = source.appendingPathComponent("family.jpg")
        let xmp = source.appendingPathComponent("family.xmp")
        let payload = Data("original-bytes".utf8)
        try payload.write(to: input)
        try Data("<x:xmpmeta/>".utf8).write(to: xmp)
        let session = try SessionRepo(connection: db).create(
            name: "Family", source: "local", sourcePath: source.path
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session,
            variantPolicy: .preferred,
            format: .original,
            naming: ExportNaming(pattern: "{original}"),
            includeXmp: true,
            destination: destination.path
        )

        let preview = try service.preview(sessionId: session.id, options: options)
        #expect(preview.totalFiles == 1)
        #expect(preview.files.first?.filename == "family.jpg")
        let first = try service.execute(sessionId: session.id, options: options)
        #expect(first == ExportResult(totalFiles: 1, exported: 1, failed: 0, skipped: 0, errors: []))

        let output = destination.appendingPathComponent("family.jpg")
        #expect(try Data(contentsOf: output) == payload)
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("family.xmp").path))

        let legacyOptions = ExportOptions(
            scope: .session,
            variantPolicy: .preferred,
            format: .original,
            naming: ExportNaming(pattern: "{filename}"),
            includeXmp: false,
            destination: legacyDestination.path
        )
        #expect(try service.preview(sessionId: session.id, options: legacyOptions).files.first?.filename == "family.jpg")

        let resumed = try service.execute(
            sessionId: session.id,
            options: options,
            resume: NativeExportResumeState(
                destinations: ["p1": "family.jpg"],
                completedPhotoIds: ["p1"]
            )
        )
        #expect(resumed.exported == 1)
        #expect(resumed.failed == 0)
    }


    // MARK: 第三轮审查：sidecar 版本与照片身份

    @Test func deliveryFingerprintIncludesPhotoIdAndSidecarVersion() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-fp2-source-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-fp2-dest-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let input = source.appendingPathComponent("sample.jpg")
        try Data("bytes".utf8).write(to: input)
        let sidecar = source.appendingPathComponent("sample.xmp")
        try Data("old".utf8).write(to: sidecar)
        let session = try SessionRepo(connection: db).create(
            name: "S", source: "local", sourcePath: source.path
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session,
            variantPolicy: .preferred,
            format: .original,
            naming: ExportNaming(pattern: "{original}"),
            includeXmp: true,
            destination: destination.path
        )
        let before = try service.deliveryFingerprint(sessionId: session.id, options: options)

        // 问题 1（第三轮审查）：只改源 XMP 也必须形成新交付 —— 否则续跑会跳过
        // 文件复制并沿用旧元数据（exported=1 但目标 XMP 仍是旧内容）。
        try Data("new-content".utf8).write(to: sidecar)
        let afterXmpChange = try service.deliveryFingerprint(sessionId: session.id, options: options)
        #expect(afterXmpChange != before, "源 XMP 变化必须改变交付指纹")

        // 新增 XMP（此前不存在）同样要变化。
        try FileManager.default.removeItem(at: sidecar)
        let withoutXmp = try service.deliveryFingerprint(sessionId: session.id, options: options)
        #expect(withoutXmp != before && withoutXmp != afterXmpChange, "XMP 存在性变化必须改变交付指纹")
    }

    @Test func deliveryFingerprintSeparatesPhotoIdsWithIdenticalContent() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-fp3-source-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-fp3-dest-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let first = source.appendingPathComponent("a.jpg")
        let second = source.appendingPathComponent("b.jpg")
        try Data("bytes".utf8).write(to: first)
        try Data("bytes".utf8).write(to: second)
        let session = try SessionRepo(connection: db).create(
            name: "S", source: "local", sourcePath: source.path
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: first.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session,
            variantPolicy: .preferred,
            format: .original,
            naming: ExportNaming(pattern: "{original}"),
            includeXmp: false,
            destination: destination.path
        )
        let onePhoto = try service.deliveryFingerprint(sessionId: session.id, options: options)
        // 问题 5（第三轮审查）：指纹里 photo.id 曾是字面量 "(photo.id)"，
        // 不同照片可能产生相同身份。新增一张同内容、不同 id 的照片必须改变指纹。
        try seedExportPhoto(db, sessionId: session.id, photoId: "p2", filepath: second.path)
        let twoPhotos = try service.deliveryFingerprint(sessionId: session.id, options: options)
        #expect(twoPhotos != onePhoto, "照片身份变化必须改变交付指纹")
    }
// MARK: 深度审查 D01：交付身份

    @Test func deliveryFingerprintSeparatesNewDeliveriesFromResumes() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-fingerprint-source-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-fingerprint-dest-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let input = source.appendingPathComponent("sample.jpg")
        try Data("bytes".utf8).write(to: input)
        let session = try SessionRepo(connection: db).create(
            name: "S", source: "local", sourcePath: source.path
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let base = ExportOptions(
            scope: .session,
            variantPolicy: .preferred,
            format: .original,
            naming: ExportNaming(pattern: "{original}"),
            includeXmp: false,
            destination: destination.path
        )
        let baseFingerprint = try service.deliveryFingerprint(sessionId: session.id, options: base)
        // 同一请求必须稳定（否则真续跑永远无法复用完成记录）。
        #expect(try service.deliveryFingerprint(sessionId: session.id, options: base) == baseFingerprint)

        // D01 实测场景 1：改命名 → 新交付。
        var renamed = base
        renamed.naming = ExportNaming(pattern: "{original}_new")
        #expect(
            try service.deliveryFingerprint(sessionId: session.id, options: renamed) != baseFingerprint,
            "改命名必须产生新的交付身份，否则会沿用旧完成记录、跳过写入"
        )

        // D01 实测场景 2：开启 XMP → 新交付。
        var withXmp = base
        withXmp.includeXmp = true
        #expect(try service.deliveryFingerprint(sessionId: session.id, options: withXmp) != baseFingerprint)

        // 其它输出参数：格式 / 变体策略 / 目标目录。
        var jpeg = base
        jpeg.format = .jpeg
        #expect(try service.deliveryFingerprint(sessionId: session.id, options: jpeg) != baseFingerprint)
        var otherDestination = base
        otherDestination.destination = source.path
        #expect(
            try service.deliveryFingerprint(sessionId: session.id, options: otherDestination) != baseFingerprint
        )

        // 照片集合变化（新增一张）同样必须是新交付：旧 destinations 里的命名
        // 是按旧集合算出来的，延续它会写出与本次范围不符的文件名。
        try seedExportPhoto(
            db,
            sessionId: session.id,
            photoId: "p2",
            filepath: source.appendingPathComponent("sample2.jpg").path
        )
        #expect(
            try service.deliveryFingerprint(sessionId: session.id, options: base) != baseFingerprint,
            "照片集合变化必须产生新的交付身份"
        )
    }

// MARK: 深度审查 D09：统一输出计划

    @Test func previewDescribesOutputsNotSourceList() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-plan-source-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-plan-dest-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let input = source.appendingPathComponent("sample.jpg")
        try Data("bytes".utf8).write(to: input)
        try Data("<x:xmpmeta/>".utf8).write(to: source.appendingPathComponent("sample.xmp"))
        let session = try SessionRepo(connection: db).create(
            name: "S", source: "local", sourcePath: source.path
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session,
            variantPolicy: .preferred,
            format: .original,
            naming: ExportNaming(pattern: "{original}_new"),
            includeXmp: true,
            destination: destination.path
        )
        let preview = try service.preview(sessionId: session.id, options: options)
        // 输出名必须反映命名模式（源名是 sample.jpg，输出是 sample_new.jpg）。
        #expect(preview.files.first?.outputName == "sample_new.jpg")
        #expect(preview.files.first?.filename == "sample.jpg", "源名仍保留供对照")
        #expect(preview.files.first?.format == "original")
        // XMP sidecar：源侧存在 → 计入物理文件数（照片 1 + sidecar 1）。
        #expect(preview.files.first?.includesXmp == true)
        #expect(preview.photoCount == 1)
        #expect(preview.sidecarCount == 1)
        #expect(preview.physicalFileCount == 2)
        #expect(preview.issueCount == 0)

        // 重名：目标目录里已有 sample_new.jpg → 输出名自动改名（与执行同规则）。
        try Data("existing".utf8).write(to: destination.appendingPathComponent("sample_new.jpg"))
        let renamed = try service.preview(sessionId: session.id, options: options)
        #expect(renamed.files.first?.outputName == "sample_new_2.jpg", "重名必须按策略改名并体现在计划里")

        // 转码输出：体积是估算值，格式字段反映真实输出格式。
        var jpeg = options
        jpeg.format = .jpeg
        let transcoded = try service.preview(sessionId: session.id, options: jpeg)
        #expect(transcoded.files.first?.format == "jpeg")
        #expect(transcoded.files.first?.isSizeEstimate == true)

        // 逐项诊断：源文件缺失必须在计划里点名，而不是静默 0 字节。
        try FileManager.default.removeItem(at: input)
        let missing = try service.preview(sessionId: session.id, options: options)
        #expect(missing.files.first?.issue == "EXPORT_SOURCE_MISSING")
        #expect(missing.issueCount == 1)
    }

@Test func previewMatchesResumedDeliveryNames() throws {
        // D09 强化：预览与执行必须给出一致的输出名——包括断点续跑复用旧名的情况。
        // 旧实现 preview 另抄一份命名循环（且没有 resume 概念）：已存在的目标文件
        // 会让预览显示改名后缀，而真正的续跑会复用旧名。
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-resume-plan-src-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-resume-plan-dst-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let input = source.appendingPathComponent("sample.jpg")
        try Data("bytes".utf8).write(to: input)
        let session = try SessionRepo(connection: db).create(
            name: "S", source: "local", sourcePath: source.path
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session,
            variantPolicy: .preferred,
            format: .original,
            naming: ExportNaming(pattern: "{original}"),
            includeXmp: false,
            destination: destination.path
        )
        // 第一次交付成功写出 sample.jpg。
        let first = try service.execute(sessionId: session.id, options: options)
        #expect(first.exported == 1)

        // 模拟中断后的续跑状态：p1 已完成且文件仍在 → 名字必须复用。
        let resume = NativeExportResumeState(destinations: ["p1": "sample.jpg"], completedPhotoIds: ["p1"])
        let executed = try service.execute(sessionId: session.id, options: options, resume: resume)
        #expect(executed.exported == 1)
        #expect(resume.destinations["p1"] == "sample.jpg", "续跑必须复用旧名，而不是改成 sample_2.jpg")
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("sample.jpg").path))

        // 预览带同一份续跑基线 → 展示的名字与执行一致。
        let resumePreview = try service.preview(
            sessionId: session.id,
            options: options,
            resumedNames: resume.destinations,
            completedPhotoIds: resume.completedPhotoIds
        )
        #expect(resumePreview.files.first?.outputName == "sample.jpg", "续跑预览必须与实际写出的名字一致")

        // 不带续跑基线（全新交付视角）时，已存在的同名文件会触发改名——两条路径的差异必须可见。
        let freshPreview = try service.preview(sessionId: session.id, options: options)
        #expect(freshPreview.files.first?.outputName == "sample_2.jpg")
    }

    @Test func rejectsExportIntoSourceDirectory() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-export-source-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source) }
        let input = source.appendingPathComponent("photo.jpg")
        try Data("photo".utf8).write(to: input)
        let session = try SessionRepo(connection: db).create(
            name: "Source", source: "local", sourcePath: source.path
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session,
            format: .original,
            naming: ExportNaming(pattern: "{original}"),
            includeXmp: false,
            destination: source.appendingPathComponent("exports").path
        )
        #expect(throws: ExportServiceError.destinationInsideSession) {
            try service.preview(sessionId: session.id, options: options)
        }
    }

#if canImport(ImageIO)
    @Test func convertsJpegThroughImageIO() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-export-source-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-export-jpeg-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let input = source.appendingPathComponent("photo.jpg")
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            pixels[index] = 220
            pixels[index + 1] = 80
            pixels[index + 2] = 40
            pixels[index + 3] = 255
        }
        let context = try #require(CGContext(
            data: &pixels, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 8 * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let imageDestination = try #require(CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil
        ))
        CGImageDestinationAddImage(imageDestination, image, nil)
        #expect(CGImageDestinationFinalize(imageDestination))
        try (data as Data).write(to: input)

        let session = try SessionRepo(connection: db).create(
            name: "JPEG", source: "local", sourcePath: source.path
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session,
            format: .jpeg,
            quality: 90,
            maxDimension: 4,
            naming: ExportNaming(pattern: "{original}"),
            includeXmp: false,
            destination: destination.path
        )
        let result = try service.execute(sessionId: session.id, options: options)
        #expect(result.exported == 1)
        let output = destination.appendingPathComponent("photo.jpg")
        #expect(FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: output).count > 0)
    }

    @Test func tiffTranscodePreservesSourceAlpha() throws {
        let db = try makeExportDatabase()
        let root = testTempRoot().appendingPathComponent("gather-export-alpha-" + UUID().uuidString)
        let source = root.appendingPathComponent("in")
        let destination = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = source.appendingPathComponent("transparency.png")
        let width = 4
        let alphas: [UInt8] = [0, 64, 128, 255]
        let context = try #require(CGContext(
            data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        for (index, alpha) in alphas.enumerated() {
            pixels[index * 4] = alpha
            pixels[index * 4 + 3] = alpha
        }
        let image = try #require(context.makeImage())
        let png = try #require(CGImageDestinationCreateWithURL(input as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(png, image, nil)
        try #require(CGImageDestinationFinalize(png))

        let session = try SessionRepo(connection: db).create(
            name: "Alpha", source: "local", sourcePath: source.path)
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db), sessionRepo: SessionRepo(connection: db), connection: db)
        let result = try service.execute(
            sessionId: session.id,
            options: ExportOptions(scope: .session, format: .tiff, naming: ExportNaming(pattern: "{original}"),
                                   includeXmp: false, destination: destination.path))
        try #require(result.exported == 1)
        let output = destination.appendingPathComponent("transparency.tiff")
        let tiff = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
        let exported = try #require(CGImageSourceCreateImageAtIndex(tiff, 0, nil))
        context.clear(CGRect(x: 0, y: 0, width: width, height: 1))
        context.draw(exported, in: CGRect(x: 0, y: 0, width: width, height: 1))
        let outputPixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        #expect((0..<width).map { outputPixels[$0 * 4 + 3] } == alphas)
    }

    @Test func convertPreservesExifAndIPTC() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-export-meta-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-export-meta-out-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let input = source.appendingPathComponent("photo.jpg")
        let context = try #require(CGContext(
            data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.4, green: 0.6, blue: 0.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let imageDestination = try #require(CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2024:05:01 10:20:30",
                kCGImagePropertyExifLensModel: "RF 50mm F1.2",
            ],
            kCGImagePropertyIPTCDictionary: ["Caption/Abstract": "交付保真测试"],
        ]
        CGImageDestinationAddImage(imageDestination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(imageDestination))
        try (data as Data).write(to: input)

        let session = try SessionRepo(connection: db).create(
            name: "Meta", source: "local", sourcePath: source.path)
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db)
        var options = ExportOptions(
            scope: .session, format: .jpeg, quality: 90,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path)
        options.maxDimension = 32
        let result = try service.execute(sessionId: session.id, options: options)
        #expect(result.exported == 1)

        let output = destination.appendingPathComponent("photo.jpg")
        let sourceRef = try #require(CGImageSourceCreateWithURL(
            output as CFURL, nil))
        let read = try #require(CGImageSourceCopyPropertiesAtIndex(sourceRef, 0, nil) as? [CFString: Any])
        let exif = try #require(read[kCGImagePropertyExifDictionary] as? [CFString: Any])
        #expect(exif[kCGImagePropertyExifDateTimeOriginal] as? String == "2024:05:01 10:20:30")
        #expect(exif[kCGImagePropertyExifLensModel] as? String == "RF 50mm F1.2")
        let iptc = try #require(read[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        let caption = (iptc["Caption/Abstract" as CFString] as? String)
            ?? (iptc[kCGImagePropertyIPTCCaptionAbstract] as? String)
        #expect(caption == "交付保真测试")
    }

    // MARK: - P0-5（Wave1）：色彩空间 / DPI / 输出锐化

    /// 生成「灰底 + 中央白块」JPEG，供锐化对比用（边缘对比度可量化）。
    private func makeEdgeJPEG(width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let inset = width / 4
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(
            x: inset, y: inset, width: width - inset * 2, height: height - inset * 2))
        return try #require(context.makeImage())
    }

    /// 读成片某点的 RGB（0-255）：用于断言输出锐化真的改变了边缘过渡。
    private func pixel(of image: CGImage, x: Int, y: Int) -> (r: Int, g: Int, b: Int)? {
        var buffer = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(
            data: &buffer, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(
            x: -CGFloat(x), y: -CGFloat(y), width: CGFloat(image.width), height: CGFloat(image.height)))
        return (Int(buffer[0]), Int(buffer[1]), Int(buffer[2]))
    }

    @Test func exportWritesColorSpaceDPIAndSharpening() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-export-spec-source-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-export-spec-out-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let input = source.appendingPathComponent("photo.jpg")
        let image = try makeEdgeJPEG(width: 64, height: 48)
        let data = NSMutableData()
        let destinationRef = try #require(CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destinationRef, image, nil)
        #expect(CGImageDestinationFinalize(destinationRef))
        try (data as Data).write(to: input)

        let session = try SessionRepo(connection: db).create(
            name: "Spec", source: "local", sourcePath: source.path)
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db)

        // JPEG：Display P3 + 300dpi + 锐化；尺寸必须不变（锐化不改尺寸）。
        let jpegOptions = ExportOptions(
            scope: .session,
            format: .jpeg,
            quality: 95,
            maxDimension: 64,
            colorSpace: .displayP3,
            dpi: 300,
            sharpening: ExportSharpening(radius: 1.5, intensity: 0.8),
            naming: ExportNaming(pattern: "{original}"),
            includeXmp: false,
            destination: destination.path)
        #expect(try service.execute(sessionId: session.id, options: jpegOptions).exported == 1)
        let jpegURL = destination.appendingPathComponent("photo.jpg")
        let jpegSource = try #require(CGImageSourceCreateWithURL(jpegURL as CFURL, nil))
        let jpegProps = try #require(
            CGImageSourceCopyPropertiesAtIndex(jpegSource, 0, nil) as? [CFString: Any])
        #expect((jpegProps[kCGImagePropertyDPIWidth] as? NSNumber)?.intValue == 300)
        #expect((jpegProps[kCGImagePropertyDPIHeight] as? NSNumber)?.intValue == 300)
        let jpegImage = try #require(CGImageSourceCreateImageAtIndex(jpegSource, 0, nil))
        let jpegSpaceName = try #require(jpegImage.colorSpace?.name as String?)
        #expect(jpegSpaceName == (CGColorSpace.displayP3 as String))
        #expect(jpegImage.width == 64 && jpegImage.height == 48, "锐化不得改变尺寸")

        // TIFF：Adobe RGB 1998 + 240dpi；DPI 要同时落进 TIFF 段（印前工具认 XResolution）。
        let tiffDestination = destination.appendingPathComponent("tiff")
        let tiffOptions = ExportOptions(
            scope: .session,
            format: .tiff,
            maxDimension: 64,
            colorSpace: .adobeRGB1998,
            dpi: 240,
            sharpening: ExportSharpening(radius: 1, intensity: 0.5),
            tiffCompression: ExportTiffCompression.none,
            naming: ExportNaming(pattern: "{original}"),
            includeXmp: false,
            destination: tiffDestination.path)
        #expect(try service.execute(sessionId: session.id, options: tiffOptions).exported == 1)
        let tiffURL = tiffDestination.appendingPathComponent("photo.tiff")
        let tiffSource = try #require(CGImageSourceCreateWithURL(tiffURL as CFURL, nil))
        let tiffProps = try #require(
            CGImageSourceCopyPropertiesAtIndex(tiffSource, 0, nil) as? [CFString: Any])
        #expect((tiffProps[kCGImagePropertyDPIWidth] as? NSNumber)?.intValue == 240)
        let tiffDict = try #require(tiffProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        #expect((tiffDict[kCGImagePropertyTIFFXResolution] as? NSNumber)?.intValue == 240)
        #expect((tiffDict[kCGImagePropertyTIFFResolutionUnit] as? NSNumber)?.intValue == 2)
        let tiffImage = try #require(CGImageSourceCreateImageAtIndex(tiffSource, 0, nil))
        let tiffSpaceName = try #require(tiffImage.colorSpace?.name as String?)
        #expect(tiffSpaceName == (CGColorSpace.adobeRGB1998 as String))
        #expect(tiffImage.width == 64 && tiffImage.height == 48, "锐化不得改变尺寸")
    }

    /// 输出锐化真的作用在边缘：白块外侧相邻像素在被锐化后应明显更暗（undershoot）。
    @Test func outputSharpeningIncreasesEdgeContrast() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-export-sharp-source-" + UUID().uuidString, isDirectory: true)
        let plainDestination = testTempRoot()
            .appendingPathComponent("gather-export-sharp-plain-" + UUID().uuidString, isDirectory: true)
        let sharpDestination = testTempRoot()
            .appendingPathComponent("gather-export-sharp-on-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: plainDestination)
            try? FileManager.default.removeItem(at: sharpDestination)
        }
        let input = source.appendingPathComponent("edge.jpg")
        let image = try makeEdgeJPEG(width: 96, height: 96)
        let data = NSMutableData()
        let destinationRef = try #require(CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destinationRef, image,
            [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        #expect(CGImageDestinationFinalize(destinationRef))
        try (data as Data).write(to: input)

        let session = try SessionRepo(connection: db).create(
            name: "Sharp", source: "local", sourcePath: source.path)
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db)
        func options(destination: String, sharpening: ExportSharpening?) -> ExportOptions {
            ExportOptions(
                scope: .session,
                format: .tiff,
                maxDimension: 96,
                sharpening: sharpening,
                tiffCompression: ExportTiffCompression.none,
                naming: ExportNaming(pattern: "{original}"),
                includeXmp: false,
                destination: destination)
        }
        #expect(try service.execute(
            sessionId: session.id,
            options: options(destination: plainDestination.path, sharpening: nil)).exported == 1)
        #expect(try service.execute(
            sessionId: session.id,
            options: options(
                destination: sharpDestination.path,
                sharpening: ExportSharpening(radius: 2, intensity: 1.5))).exported == 1)

        let plainSource = try #require(CGImageSourceCreateWithURL(
            plainDestination.appendingPathComponent("edge.tiff") as CFURL, nil))
        let sharpSource = try #require(CGImageSourceCreateWithURL(
            sharpDestination.appendingPathComponent("edge.tiff") as CFURL, nil))
        let plainImage = try #require(CGImageSourceCreateImageAtIndex(plainSource, 0, nil))
        let sharpImage = try #require(CGImageSourceCreateImageAtIndex(sharpSource, 0, nil))
        #expect(plainImage.width == sharpImage.width && plainImage.height == sharpImage.height)
        // 白块从 24px 开始（inset = 96/4）；看外缘第 2 个像素（x = 22），避开 JPEG 振铃。
        let centerY = 48
        let plainOutside = try #require(pixel(of: plainImage, x: 22, y: centerY))
        let sharpOutside = try #require(pixel(of: sharpImage, x: 22, y: centerY))
        #expect(
            sharpOutside.r + sharpOutside.g + sharpOutside.b
                < plainOutside.r + plainOutside.g + plainOutside.b - 30,
            "输出锐化应压暗边缘外侧像素：plain=\(plainOutside) sharp=\(sharpOutside)")
    }

    @Test func sharpeningTilesAgreeWithScalarReference() {
        let width = 65
        let height = 5
        let radius = 2
        let amount = 1.5
        let input = (0..<(width * height)).flatMap { i -> [UInt8] in
            let alpha = i % 256
            return [UInt8(min(alpha, (i * 7) % 256)), UInt8(min(alpha, (i * 19) % 256)),
                    UInt8(min(alpha, (i * 3) % 256)), UInt8(alpha)]
        }
        var expected = input
        for y in 0..<height {
            for x in 0..<width {
                for c in 0..<3 {
                    var sum = 0
                    for dy in -radius...radius {
                        let row = min(max(y + dy, 0), height - 1)
                        var horizontal = 0
                        for dx in -radius...radius {
                            let col = min(max(x + dx, 0), width - 1)
                            horizontal += Int(input[(row * width + col) * 4 + c])
                        }
                        sum += horizontal / (2 * radius + 1)
                    }
                    let i = (y * width + x) * 4
                    let value = Double(input[i + c])
                    let blurred = Double(sum / (2 * radius + 1))
                    let sharpened = Int((value + amount * (value - blurred)).rounded())
                    expected[i + c] = UInt8(min(max(sharpened, 0), Int(input[i + 3])))
                }
            }
        }
        var tiled = input
        tiled.withUnsafeMutableBufferPointer {
            ExportService.sharpenRGBA($0, width: width, height: height, radius: radius, amount: amount)
        }
        #expect(tiled == expected)
    }

    /// 大图（≥1M 像素）走并行模糊分支：行为与小图一致——尺寸不变、边缘外侧被压暗。
    @Test func outputSharpeningParallelBranchHandlesLargeImage() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot().appendingPathComponent(
            "gather-export-sharp-big-" + UUID().uuidString, isDirectory: true)
        let plainDestination = testTempRoot().appendingPathComponent(
            "gather-export-sharp-big-plain-" + UUID().uuidString, isDirectory: true)
        let sharpDestination = testTempRoot().appendingPathComponent(
            "gather-export-sharp-big-on-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: plainDestination)
            try? FileManager.default.removeItem(at: sharpDestination)
        }
        let input = source.appendingPathComponent("big.jpg")
        let image = try makeEdgeJPEG(width: 1400, height: 1200)
        let data = NSMutableData()
        let destinationRef = try #require(CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destinationRef, image,
            [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        #expect(CGImageDestinationFinalize(destinationRef))
        try (data as Data).write(to: input)
        let session = try SessionRepo(connection: db).create(
            name: "SharpBig", source: "local", sourcePath: source.path)
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db)
        func options(destination: String, sharpening: ExportSharpening?) -> ExportOptions {
            ExportOptions(
                scope: .session, format: .tiff, maxDimension: 1200, sharpening: sharpening,
                tiffCompression: ExportTiffCompression.none,
                naming: ExportNaming(pattern: "{original}"), includeXmp: false,
                destination: destination)
        }
        #expect(try service.execute(
            sessionId: session.id,
            options: options(destination: plainDestination.path, sharpening: nil)).exported == 1)
        #expect(try service.execute(
            sessionId: session.id,
            options: options(destination: sharpDestination.path,
                sharpening: ExportSharpening(radius: 2, intensity: 1.5))).exported == 1)
        func load(_ dir: URL) throws -> CGImage {
            let sourceRef = try #require(CGImageSourceCreateWithURL(
                dir.appendingPathComponent("big.tiff") as CFURL, nil))
            return try #require(CGImageSourceCreateImageAtIndex(sourceRef, 0, nil))
        }
        let plainImage = try load(plainDestination)
        let sharpImage = try load(sharpDestination)
        #expect(plainImage.width == sharpImage.width && plainImage.height == sharpImage.height)
        #expect(plainImage.width == 1200, "maxDimension 应把长边压到 1200（并行分支覆盖 ≥1M 像素）")
        // 输出宽 1200 → inset = 300；取外缘第 2 个像素，避开 JPEG 振铃。
        let centerY = sharpImage.height / 2
        let plainOutside = try #require(pixel(of: plainImage, x: 298, y: centerY))
        let sharpOutside = try #require(pixel(of: sharpImage, x: 298, y: centerY))
        #expect(
            sharpOutside.r + sharpOutside.g + sharpOutside.b
                < plainOutside.r + plainOutside.g + plainOutside.b - 30,
            "并行分支也应压暗边缘：plain=\(plainOutside) sharp=\(sharpOutside)")
    }
#endif

    /// 第四轮审计 #5（MED）：{time} 占位符 12h/24h 不一致。
    /// 修复前用 DateFormatter.localizedString(.medium)：12h locale 产出
    /// "3-45-30 PM"（空格 + AM/PM），与 ExportView 预览的 HH-mm-ss 不符。
    /// 修复后固定 HH-mm-ss（24h 制），任何 locale 下输出一致。
    @Test func timePlaceholderUsesFixed24HourFormat() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-export-source-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-export-time-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let input = source.appendingPathComponent("photo.jpg")
        try Data("photo".utf8).write(to: input)
        let session = try SessionRepo(connection: db).create(
            name: "Time", source: "local", sourcePath: source.path
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session,
            variantPolicy: .preferred,
            format: .original,
            naming: ExportNaming(pattern: "{time}"),
            includeXmp: false,
            destination: destination.path
        )

        let result = try service.execute(sessionId: session.id, options: options)
        #expect(result.exported == 1)
        let files = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        #expect(files.count == 1)
        let name = files[0]
        // 固定 HH-mm-ss：24h 制、无空格无 AM/PM。
        #expect(
            name.range(of: #"^\d{2}-\d{2}-\d{2}\.jpg$"#, options: .regularExpression) != nil,
            "导出文件名应形如 HH-mm-ss.jpg，实际 \(name)"
        )
        #expect(!name.contains("AM"), "12h 制 AM 泄漏：\(name)")
        #expect(!name.contains("PM"), "12h 制 PM 泄漏：\(name)")
    }

    /// 导出变体的 RAW 判定必须复用全仓唯一真相源 AssetRepo.rawExtensions
    /// （原先内联第三份字面量：.eip/.mef/.kdc/.mrw/.erf 漏判成非 RAW →
    /// .preferred 误选 JPEG；.gpr/.raw/.rwl/.sr2 多判成 RAW）。
    @Test func preferredVariantFollowsSharedRawExtensionTable() throws {
        // 共享表自身的两个断言：测试失败时先看这里是否漂移。
        #expect(AssetRepo.rawExtensions.contains(".eip"))
        #expect(!AssetRepo.rawExtensions.contains(".gpr"))

        let db = try makeExportDatabase()
        let destination = testTempRoot()
            .appendingPathComponent("gather-export-raw-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: destination) }
        let session = try SessionRepo(connection: db).create(
            name: "RAW", source: "local", sourcePath: "/nonexistent-zz-source"
        )
        try insertAsset(db, id: "asset-eip")
        try seedExportAssetPhoto(db, sessionId: session.id, photoId: "eip-raw", assetId: "asset-eip", filename: "a.eip")
        try seedExportAssetPhoto(db, sessionId: session.id, photoId: "eip-jpg", assetId: "asset-eip", filename: "a.jpg")
        try insertAsset(db, id: "asset-gpr")
        try seedExportAssetPhoto(db, sessionId: session.id, photoId: "gpr-raw", assetId: "asset-gpr", filename: "b.gpr")
        try seedExportAssetPhoto(db, sessionId: session.id, photoId: "gpr-jpg", assetId: "asset-gpr", filename: "b.jpg")

        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session, variantPolicy: .preferred, format: .original,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path
        )
        let preview = try service.preview(sessionId: session.id, options: options)
        // .eip 在共享表里是 RAW（旧内联表漏了 → 会导出 a.jpg）；
        // .gpr 不在共享表里（旧内联表多列了 → 会导出 b.gpr）。
        #expect(preview.files.map(\.filename) == ["a.eip", "b.jpg"])
        #expect(preview.totalFiles == 2)
    }

    /// 变体分组必须保导入序（TS 的 Map 插入序）：Swift Dictionary 的 .values
    /// 顺序随进程哈希种子变化，会让 {counter} 命名与导出计划每次运行都不同。
    @Test func variantGroupingKeepsImportOrderAcrossAssets() throws {
        let db = try makeExportDatabase()
        let destination = testTempRoot()
            .appendingPathComponent("gather-export-order-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: destination) }
        let session = try SessionRepo(connection: db).create(
            name: "Order", source: "local", sourcePath: "/nonexistent-zz-source"
        )
        var imported: [String] = []
        for index in 0..<10 {
            let assetId = "order-" + String(index)
            try insertAsset(db, id: assetId)
            let jpgId = assetId + "-jpg"
            let rawId = assetId + "-raw"
            try seedExportAssetPhoto(db, sessionId: session.id, photoId: jpgId, assetId: assetId, filename: assetId + ".jpg")
            try seedExportAssetPhoto(db, sessionId: session.id, photoId: rawId, assetId: assetId, filename: assetId + ".NEF")
            imported.append(rawId)
        }
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session, variantPolicy: .preferred, format: .original,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path
        )
        let preview = try service.preview(sessionId: session.id, options: options)
        #expect(preview.files.map(\.photoId) == imported)
    }

    /// 「丢弃」的下游后果：DuplicateService 把 is_kept=0 的成员照片置为
    /// status='removed'，导出必须以该状态过滤——被丢弃的重复副本不得出现在
    /// 预览/计划中。变异验证：删掉 status != "removed" 过滤后旧用例全绿。
    @Test func discardedPhotosAreExcludedFromExport() throws {
        let db = try makeExportDatabase()
        let destination = testTempRoot()
            .appendingPathComponent("gather-export-discarded-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: destination) }
        let session = try SessionRepo(connection: db).create(
            name: "Discard", source: "local", sourcePath: "/nonexistent-zz-source"
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "keep", filepath: "/shoot/keep.jpg")
        try seedExportPhoto(db, sessionId: session.id, photoId: "dropped", filepath: "/shoot/dropped.jpg")
        // DuplicateService 是 photos.status='removed' 的唯一写者。
        _ = try db.prepare("UPDATE photos SET status = 'removed' WHERE id = 'dropped'").run()

        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session, variantPolicy: .preferred, format: .original,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path
        )
        #expect(try service.preview(sessionId: session.id, options: options).files.map(\.photoId) == ["keep"])
        #expect(try service.execute(sessionId: session.id, options: options).totalFiles == 1)
    }

    /// F04：scope == .filtered 表示「保留片」——只导出挑片决策为 keep 的照片。
    ///
    /// 背景：UI 的「挑片完成后导出最终成品」引导曾与实际范围不一致（固定发送
    /// 整个工作区，reject/pending 也一起导出）。本用例钉死范围语义：
    /// keep 进计划，reject / 未决策 / 已移除都不进；预览与执行同源。
    @Test func filteredScopeExportsOnlyKeepDecisions() throws {
        let db = try makeExportDatabase()
        let destination = testTempRoot()
            .appendingPathComponent("gather-export-filtered-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: destination) }
        let session = try SessionRepo(connection: db).create(
            name: "Filtered", source: "local", sourcePath: "/nonexistent-zz-source"
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "keep", filepath: "/shoot/keep.jpg")
        try seedExportPhoto(db, sessionId: session.id, photoId: "reject", filepath: "/shoot/reject.jpg")
        try seedExportPhoto(db, sessionId: session.id, photoId: "pending", filepath: "/shoot/pending.jpg")
        try seedExportPhoto(db, sessionId: session.id, photoId: "removed", filepath: "/shoot/removed.jpg")
        let decisions = CullingDecisionRepo(connection: db)
        try decisions.upsert(sessionId: session.id, photoId: "keep", groupId: "g1", decision: "keep")
        try decisions.upsert(sessionId: session.id, photoId: "reject", groupId: "g1", decision: "reject")
        try decisions.upsert(sessionId: session.id, photoId: "pending", groupId: "g1", decision: "pending")
        // keep 决策 + removed 状态：状态过滤优先，避免导出早已丢弃的文件。
        try decisions.upsert(sessionId: session.id, photoId: "removed", groupId: "g1", decision: "keep")
        _ = try db.prepare("UPDATE photos SET status = 'removed' WHERE id = 'removed'").run()

        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let filtered = ExportOptions(
            scope: .filtered, variantPolicy: .preferred, format: .original,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path
        )
        #expect(try service.preview(sessionId: session.id, options: filtered).files.map(\.photoId) == ["keep"])
        #expect(try service.execute(sessionId: session.id, options: filtered).totalFiles == 1)

        // 整个工作区范围保持不变（不含 removed，含 reject/pending）。
        let wholeSession = ExportOptions(
            scope: .session, variantPolicy: .preferred, format: .original,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path
        )
        #expect(
            try service.preview(sessionId: session.id, options: wholeSession).files.map(\.photoId).sorted()
                == ["keep", "pending", "reject"]
        )

        // 所选照片范围：空/未知 ID 显式拒绝，合法 ID 只导出该集合。
        let selectedEmpty = ExportOptions(
            scope: .selected, variantPolicy: .preferred, format: .original,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path
        )
        do {
            _ = try service.preview(sessionId: session.id, options: selectedEmpty)
            Issue.record("空 selectedPhotoIds 必须拒绝")
        } catch let error as GatherError {
            #expect(error.code == .EXPORT_PARAMS_INVALID)
        }

        let selected = ExportOptions(
            scope: .selected, selectedPhotoIds: ["reject", "keep", "keep"],
            variantPolicy: .preferred, format: .original,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path
        )
        #expect(try service.preview(sessionId: session.id, options: selected).files.map(\.photoId) == ["keep", "reject"])

        let unknown = ExportOptions(
            scope: .selected, selectedPhotoIds: ["missing"],
            variantPolicy: .preferred, format: .original,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path
        )
        do {
            _ = try service.preview(sessionId: session.id, options: unknown)
            Issue.record("未知 selectedPhotoIds 必须拒绝")
        } catch let error as GatherError {
            #expect(error.code == .EXPORT_PARAMS_INVALID)
        }
    }

    /// variantPolicy == .all：同一资产的每个变体都进入导出计划（不折叠成代表行）。
    /// 变异验证：删掉 .all 的早退分支后旧用例全绿（.all 退化成 .preferred）。
    @Test func variantPolicyAllExportsEveryVariant() throws {
        let db = try makeExportDatabase()
        let destination = testTempRoot()
            .appendingPathComponent("gather-export-all-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: destination) }
        let session = try SessionRepo(connection: db).create(
            name: "All", source: "local", sourcePath: "/nonexistent-zz-source"
        )
        try insertAsset(db, id: "asset-all")
        try seedExportAssetPhoto(db, sessionId: session.id, photoId: "all-raw", assetId: "asset-all", filename: "c.NEF")
        try seedExportAssetPhoto(db, sessionId: session.id, photoId: "all-jpg", assetId: "asset-all", filename: "c.jpg")

        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session, variantPolicy: .all, format: .original,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path
        )
        let preview = try service.preview(sessionId: session.id, options: options)
        #expect(preview.totalFiles == 2, "policy=.all 必须导出该资产的全部变体")
        #expect(preview.files.map(\.photoId).sorted() == ["all-jpg", "all-raw"])
    }
    // MARK: 第三轮审查验收：合法续跑仍跳过

    @Test func resumeReusesByteIdenticalSidecarWithLegacyVersion() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-skip-source-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-skip-dest-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let photo = source.appendingPathComponent("sample.jpg")
        try Data("photo".utf8).write(to: photo)
        let xmp = source.appendingPathComponent("sample.xmp")
        try Data("old".utf8).write(to: xmp)
        let session = try SessionRepo(connection: db).create(
            name: "S", source: "local", sourcePath: source.path
        )
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: photo.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        let options = ExportOptions(
            scope: .session, variantPolicy: .preferred, format: .original,
            naming: ExportNaming(pattern: "{original}"), includeXmp: true,
            destination: destination.path
        )
        let first = try service.execute(sessionId: session.id, options: options)
        #expect(first.exported == 1)
        let outputXmp = destination.appendingPathComponent("sample.xmp")
        let versionAfterFirst = try FileVersion(outputXmp.path)
        // A legacy sidecar version marker cannot authorize overwriting original
        // metadata. Verify the actual bytes and reuse the existing file.
        let version = "test-version"
        let second = try service.execute(
            sessionId: session.id,
            options: options,
            resume: NativeExportResumeState(
                destinations: ["p1": "sample.jpg"],
                completedPhotoIds: ["p1"],
                sidecarVersions: ["p1": version]
            )
        )
        #expect(second.exported == 1)
        #expect(try FileVersion(outputXmp.path) == versionAfterFirst)
    }

    // MARK: 第三轮审查：取消必须按 run 隔离

    @Test func cancellingOneRunDoesNotAffectAnotherForSameSession() throws {
        let db = try makeExportDatabase()
        let source = testTempRoot()
            .appendingPathComponent("gather-cancel-source-" + UUID().uuidString, isDirectory: true)
        let destA = testTempRoot()
            .appendingPathComponent("gather-cancel-a-" + UUID().uuidString, isDirectory: true)
        let destB = testTempRoot()
            .appendingPathComponent("gather-cancel-b-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destB, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destA)
            try? FileManager.default.removeItem(at: destB)
        }
        let session = try SessionRepo(connection: db).create(
            name: "S", source: "local", sourcePath: source.path
        )
        for index in 0..<4 {
            let file = source.appendingPathComponent("p\(index).jpg")
            try Data("bytes-\(index)".utf8).write(to: file)
            try seedExportPhoto(db, sessionId: session.id, photoId: "p\(index)", filepath: file.path)
        }
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db
        )
        func options(_ destination: URL) -> ExportOptions {
            ExportOptions(
                scope: .session,
                variantPolicy: .preferred,
                format: .original,
                naming: ExportNaming(pattern: "{original}"),
                includeXmp: false,
                destination: destination.path
            )
        }
        // A：进度回调里取消自己（run "A"），B 同时开始且不应被取消。
        let cancelledA = try service.execute(
            sessionId: session.id,
            options: options(destA),
            runId: "A",
            onProgress: { _ in service.cancel(runId: "A") }
        )
        let resultB = try service.execute(
            sessionId: session.id,
            options: options(destB),
            runId: "B"
        )
        // 旧实现（会话级取消位）：B 一启动就会清掉 A 的取消位，A 继续跑完；
        // 现在 A 必须停在自己的取消边界上，而 B 不受影响。
        #expect(cancelledA.skipped > 0, "被取消的 run 必须留下 skipped（实际 \(cancelledA.skipped)）")
        #expect(cancelledA.exported + cancelledA.skipped == 4)
        #expect(resultB.exported == 4, "同一会话的另一个 run 必须完整导出（实际 \(resultB.exported)）")
        #expect(resultB.skipped == 0)
    }
}

/// 带资产的导出照片行（filteredPhotos 的变体分组需要 asset_id 外键行）。
private func seedExportAssetPhoto(
    _ db: DBConnection,
    sessionId: String,
    photoId: String,
    assetId: String,
    filename: String
) throws {
    _ = try db.prepare("""
        INSERT INTO photos (id, session_id, filepath, filename, checksum, status,
          asset_id, asset_file_id, width, height, created_at, updated_at)
        VALUES (?, ?, ?, ?, '', 'ready', ?, NULL, 32, 24,
          '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')
    """).run([
        .text(photoId), .text(sessionId), .text("/shoot/" + filename),
        .text(filename), .text(assetId),
    ])
}


@Suite("转码方向归一")
struct ExportOrientationTests {
    @Test("源 orientation=6 转码后输出必须 upright（1 或缺省）")
    func convertBakesOrientation() throws {
        let db = try makeTestDB()
        let source = testTempRoot()
            .appendingPathComponent("gather-orient-src-" + UUID().uuidString, isDirectory: true)
        let destination = testTempRoot()
            .appendingPathComponent("gather-orient-dst-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: source.path)
            try? FileManager.default.removeItem(atPath: destination.path)
        }
        let input = source.appendingPathComponent("photo.jpg")
        var pixels = [UInt8](repeating: 128, count: 24 * 16 * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: &pixels, width: 24, height: 16, bitsPerComponent: 8, bytesPerRow: 24 * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let imageDestination = try #require(CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(imageDestination, image, [
            kCGImagePropertyOrientation: 6,
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(imageDestination))
        try (data as Data).write(to: input)

        let session = try SessionRepo(connection: db).create(
            name: "Orientation", source: "local", sourcePath: source.path)
        try seedExportPhoto(db, sessionId: session.id, photoId: "p1", filepath: input.path)
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db)
        let options = ExportOptions(
            scope: .session, format: .jpeg, quality: 90, maxDimension: nil,
            naming: ExportNaming(pattern: "{original}"), includeXmp: false,
            destination: destination.path)
        #expect(try service.execute(sessionId: session.id, options: options).exported == 1)

        let output = destination.appendingPathComponent("photo.jpg")
        let imageSource = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
        let properties = try #require(
            CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any])
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        #expect(orientation == 1, "像素已摆正，输出不能带 6/8 等旋转标记")
        // 方向必须烘焙进像素：24×16 + orientation=6 → 输出 16×24。
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 16)
        #expect(properties[kCGImagePropertyPixelHeight] as? Int == 24)
    }

    @Test("P3-3：报表拒绝未知类型/格式，不再空成功")
    func reportRejectsUnknownTypeAndFormat() throws {
        let db = try makeTestDB()
        let service = ExportService(
            photoRepo: PhotoRepo(connection: db),
            sessionRepo: SessionRepo(connection: db),
            connection: db)

        var caught: GatherError?
        do {
            _ = try service.generateReport(sessionId: "s1", reportType: "unknown")
        } catch let error as GatherError {
            caught = error
        }
        #expect(caught?.code == .EXPORT_PARAMS_INVALID)
        #expect(caught?.params["field"] == "reportType")

        caught = nil
        do {
            _ = try service.generateReport(
                sessionId: "s1", reportType: "session_summary", format: "pdf")
        } catch let error as GatherError {
            caught = error
        }
        #expect(caught?.code == .EXPORT_PARAMS_INVALID)
        #expect(caught?.params["field"] == "format")
    }
}
