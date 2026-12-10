// desktop/native/gather-core/Tests/GatherCoreTests/Services/IngestServiceTests.swift
// P1 / D：摄取计划/执行——模板分配、校验、冲突不覆盖、第二目的地。

import Foundation
import Testing
import GatherTestSupport
import GatherProtocol
@testable import GatherApplication

@Suite("摄取执行")
struct IngestServiceTests {
    private func makeSource(_ names: [String], contents: [String: String]) throws -> String {
        let dir = testTempRoot()
            .appendingPathComponent("gather-ingest-" + UUID().uuidString, isDirectory: true).path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for name in names {
            let path = (dir as NSString).appendingPathComponent(name)
            try Data((contents[name] ?? name).utf8).write(to: URL(fileURLWithPath: path))
        }
        return dir
    }

    private func recursiveFiles(_ root: String) throws -> [String] {
        var files: [String] = []
        if let enumerator = FileManager.default.enumerator(atPath: root) {
            for case let relative as String in enumerator {
                let full = (root as NSString).appendingPathComponent(relative)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: full, isDirectory: &isDir),
                   !isDir.boolValue {
                    files.append(full)
                }
            }
        }
        return files.sorted()
    }

    private func makeDestination() throws -> String {
        // task-45：统一走 GatherTestSupport.makeTempDir（TempHygiene 登记；行为等价）。
        try GatherTestSupport.makeTempDir(prefix: "gather-dest")
    }

    @Test("计划：按模板分配连续序号，扩展名/原名保留")
    func planAssignsSequence() async throws {
        let source = try makeSource(["b.CR3", "a.CR3"], contents: [:])
        let dest = try makeDestination()
        defer {
            try? FileManager.default.removeItem(atPath: source)
            try? FileManager.default.removeItem(atPath: dest)
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let plan = try await service.plan(
            sourcePaths: [source],
            options: IngestOptions(destinationRoot: dest, renameTemplate: "{orig}-{seq:3}.{ext}")
        )
        #expect(plan.items.count == 2)
        #expect(plan.items[0].destPath.hasSuffix("a-001.CR3"), "按文件名排序后分配序号")
        #expect(plan.items[1].destPath.hasSuffix("b-002.CR3"))
    }

    @Test("计划：直接传入单文件不被自身去重掉（P1-3）")
    func planAcceptsDirectFilePath() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "payload-a"])
        let dest = try makeDestination()
        defer {
            try? FileManager.default.removeItem(atPath: source)
            try? FileManager.default.removeItem(atPath: dest)
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let file = (source as NSString).appendingPathComponent("a.CR3")
        let plan = try await service.plan(
            sourcePaths: [file],
            options: IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        )
        #expect(plan.items.count == 1, "直接文件路径必须进入计划，不能被 seenSources 自去重")
        #expect(plan.items[0].sourcePath == file)
    }

    @Test("执行：复制 + 校验 + 第二目的地都成功")
    func executeCopiesAndVerifies() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "payload-a"])
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}", secondDestinationRoot: second
        )
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let result = service.execute(plan, options: options)

        #expect(result.failed.isEmpty)
        #expect(result.copied.count == 1)
        #expect(result.secondCopied.count == 1)
        let copied = try String(contentsOfFile: result.copied[0], encoding: .utf8)
        #expect(copied == "payload-a")
        #expect(result.registeredDirectories.count == 1)
    }

    @Test("目标已存在且内容一致：计划单列 alreadyPresent，执行不复制但要登记")
    func existingDestinationIsAlreadyPresent() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "payload-a"])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let expected = (dest as NSString).appendingPathComponent("a.CR3")
        try Data("payload-a".utf8).write(to: URL(fileURLWithPath: expected))
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        let plan = try await service.plan(sourcePaths: [source], options: options)

        #expect(plan.items.isEmpty, "同内容目标不得再次复制")
        #expect(plan.alreadyPresent == [expected],
                "已落地文件必须单列给登记阶段，不能只进 skipped")
        let result = service.execute(plan, options: options)
        #expect(result.copied.isEmpty)
        #expect(result.alreadyPresent == [expected])
        #expect(result.registeredDirectories == [dest])
    }

    @Test("alreadyPresent 主副本已在时：第二目的地缺失必须补拷")
    func alreadyPresentBackfillsSecondDestination() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "payload-a"])
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let expected = (dest as NSString).appendingPathComponent("a.CR3")
        try Data("payload-a".utf8).write(to: URL(fileURLWithPath: expected))
        let expectedSidecar = (dest as NSString).appendingPathComponent("a.xmp")
        try Data("<xmp/>".utf8).write(to: URL(fileURLWithPath: expectedSidecar))
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}",
            secondDestinationRoot: second)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let result = service.execute(plan, options: options)

        #expect(result.failed.isEmpty)
        #expect(result.copied.isEmpty)
        #expect(result.alreadyPresent == [expected])
        #expect(result.secondCopied.count == 1, "第二目的地必须补拷")
        #expect(FileManager.default.fileExists(atPath: result.secondCopied[0]))
        let secondSidecar = (second as NSString).appendingPathComponent("a.xmp")
        #expect(FileManager.default.fileExists(atPath: secondSidecar),
                "第二目的地必须补拷 sidecar")
    }

    @Test("重跑时恢复主副本和第二目的地缺失的 XMP，并保持模板序号与 RAW/JPEG 配对")
    func resumesInterruptedCopies() async throws {
        let source = try makeSource(["a.CR3", "a.JPG", "a.xmp", "b.CR3"], contents: [:])
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService()
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}-{seq:3}.{ext}", secondDestinationRoot: second)
        let original = try await service.plan(sourcePaths: [source], options: options)
        let first = try #require(original.items.first)
        // Model interruption after the primary image was published and before XMP/mirroring.
        try FileManager.default.copyItem(atPath: first.sourcePath, toPath: first.destPath)

        let resumed = try await service.plan(sourcePaths: [source], options: options)
        #expect(resumed.alreadyPresent == [first.destPath])
        #expect(resumed.items.map(\.destPath) == original.items.dropFirst().map(\.destPath))
        let result = service.execute(resumed, options: options)
        #expect(result.failed.isEmpty)
        #expect(result.alreadyPresent == [first.destPath])
        #expect(result.secondCopied.count == 3)
        #expect(try String(contentsOfFile: TSPath.join(dest, "a-001.xmp"), encoding: .utf8) == "a.xmp")
        #expect(try String(contentsOfFile: TSPath.join(second, "a-001.xmp"), encoding: .utf8) == "a.xmp")
    }

    @Test("旧版暂存文件可能是唯一原件，后续移动失败时保留它和当前源文件")
    func preservesLegacyStageAcrossRetries() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "current"])
        let dest = try makeDestination()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) } }
        let legacy = TSPath.join(dest, "a.CR3.gather-part")
        try Data("unique original".utf8).write(to: URL(fileURLWithPath: legacy))
        let service = IngestService()
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}", moveInsteadOfCopy: true)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        for _ in 0..<2 {
            let result = service.execute(plan, options: options)
            #expect(result.copied.isEmpty)
            #expect(result.failed.first?.message.contains(legacy) == true)
            #expect(try String(contentsOfFile: legacy, encoding: .utf8) == "unique original")
            #expect(try String(contentsOfFile: TSPath.join(source, "a.CR3"), encoding: .utf8) == "current")
        }
    }

    @Test("已落地主副本恢复时，第二目的地的异内容文件不会被视为成功")
    func detectsConflictingExistingMirror() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "original"])
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let primary = TSPath.join(dest, "a.CR3")
        let mirror = TSPath.join(second, "a.CR3")
        try Data("original".utf8).write(to: URL(fileURLWithPath: primary))
        try Data("new-file".utf8).write(to: URL(fileURLWithPath: mirror))
        let service = IngestService()
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}", secondDestinationRoot: second)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let result = service.execute(plan, options: options)
        #expect(result.alreadyPresent.isEmpty)
        #expect(result.failed.first?.code == GatherErrorCode.INGEST_DESTINATION_EXISTS.rawValue)
        #expect(try String(contentsOfFile: primary, encoding: .utf8) == "original")
        #expect(try String(contentsOfFile: mirror, encoding: .utf8) == "new-file")
    }

    @Test("模板里的 ../ 不得把文件写到目的地根目录之外")
    func rejectsPathTraversalTemplate() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "x"])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let plan = try await service.plan(
            sourcePaths: [source],
            options: IngestOptions(destinationRoot: dest, renameTemplate: "../{orig}.{ext}")
        )
        #expect(plan.items.isEmpty)
        #expect(plan.unreadable.count == 1, "逃逸路径必须在计划阶段被拒绝")
    }

    @Test("移动模式 + 校验：源文件被移走且目标内容完整（不得先移后校验导致丢源）")
    func executeMovesAndVerifies() async throws {
        let source = try makeSource(["move.CR3"], contents: ["move.CR3": "move-payload"])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}", moveInsteadOfCopy: true)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let result = service.execute(plan, options: options)
        #expect(result.failed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: plan.items[0].sourcePath), "移动后源文件应消失")
        #expect(try String(contentsOfFile: result.copied[0], encoding: .utf8) == "move-payload")
    }

    @Test("移动单个变体时，未选中的兄弟照片仍能读取源 XMP")
    func movePreservesUnselectedSiblingSidecar() async throws {
        let source = try makeSource(["a.CR3", "a.JPG", "a.xmp"], contents: [:])
        let dest = try makeDestination()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) } }
        let service = IngestService()
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}", moveInsteadOfCopy: true)
        let original = TSPath.join(source, "a.CR3")
        let sibling = TSPath.join(source, "a.JPG")
        let sourceSidecar = TSPath.join(source, "a.xmp")
        let rawPlan = try await service.plan(sourcePaths: [original], options: options)
        #expect(service.execute(rawPlan, options: options).failed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: original))
        #expect(FileManager.default.fileExists(atPath: sourceSidecar))

        let jpegPlan = try await service.plan(sourcePaths: [sibling], options: options)
        #expect(service.execute(jpegPlan, options: options).failed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sourceSidecar))
        #expect(try String(contentsOfFile: TSPath.join(dest, "a.xmp"), encoding: .utf8) == "a.xmp")
    }

    @Test("移动确认前第二副本发生变化时保留原片和 XMP")
    func moveKeepsSourceWhenMirrorChangesBeforeCleanup() async throws {
        let source = try makeSource(["a.CR3", "a.xmp"], contents: [:])
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService()
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}", secondDestinationRoot: second,
            moveInsteadOfCopy: true)
        let mirror = TSPath.join(second, "a.CR3")
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let result = service.execute(plan, options: options, onProgress: { _, _ in
            try? Data("new mirror".utf8).write(to: URL(fileURLWithPath: mirror), options: .atomic)
        })
        #expect(result.copied.count == 1)
        #expect(result.failed.first?.sourcePath == TSPath.join(source, "a.CR3"))
        #expect(try String(contentsOfFile: TSPath.join(source, "a.CR3"), encoding: .utf8) == "a.CR3")
        #expect(try String(contentsOfFile: TSPath.join(source, "a.xmp"), encoding: .utf8) == "a.xmp")
        #expect(try String(contentsOfFile: mirror, encoding: .utf8) == "new mirror")
    }

    @Test("按原计划重跑部分清理的移动，核对已发布的主副本、镜像和 XMP 后继续")
    func retriesPartiallyCleanedMoveWithExactPlan() async throws {
        let source = try makeSource(["a.CR3", "a.xmp", "b.CR3", "b.xmp"], contents: [:])
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService()
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}-{seq:3}.{ext}", secondDestinationRoot: second,
            moveInsteadOfCopy: true)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let secondMirror = TSPath.join(second, "b-002.CR3")
        let initial = service.execute(plan, options: options, onProgress: { completed, total in
            if completed == total {
                try? Data("wrong".utf8).write(to: URL(fileURLWithPath: secondMirror), options: .atomic)
            }
        })
        #expect(initial.copied.count == 2)
        #expect(initial.failed.count == 1)
        #expect(!FileManager.default.fileExists(atPath: TSPath.join(source, "a.CR3")))
        #expect(!FileManager.default.fileExists(atPath: TSPath.join(source, "a.xmp")))
        #expect(FileManager.default.fileExists(atPath: TSPath.join(source, "b.CR3")))
        #expect(FileManager.default.fileExists(atPath: TSPath.join(source, "b.xmp")))

        let conflicted = service.execute(plan, options: options)
        #expect(conflicted.alreadyPresent == [TSPath.join(dest, "a-001.CR3")])
        #expect(conflicted.failed.first?.code == GatherErrorCode.INGEST_DESTINATION_EXISTS.rawValue)
        #expect(try String(contentsOfFile: secondMirror, encoding: .utf8) == "wrong")
        #expect(FileManager.default.fileExists(atPath: TSPath.join(source, "b.CR3")))

        try Data("b.CR3".utf8).write(to: URL(fileURLWithPath: secondMirror), options: .atomic)
        let resumed = service.execute(plan, options: options)
        #expect(resumed.failed.isEmpty)
        #expect(resumed.alreadyPresent == plan.items.map(\.destPath))
        #expect(!FileManager.default.fileExists(atPath: TSPath.join(source, "b.CR3")))
        #expect(!FileManager.default.fileExists(atPath: TSPath.join(source, "b.xmp")))
        #expect(try String(contentsOfFile: TSPath.join(second, "b-002.xmp"), encoding: .utf8) == "b.xmp")
    }

    @Test("原片已移走时，重跑不会把同尺寸异内容的目标报告为成功")
    func moveReplayRejectsChangedDestinationWithoutSource() async throws {
        let source = try makeSource(["a.CR3"], contents: [:])
        let dest = try makeDestination()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) } }
        let service = IngestService()
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}", verifyChecksum: false,
            moveInsteadOfCopy: true)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        #expect(service.execute(plan, options: options).failed.isEmpty)
        let destination = TSPath.join(dest, "a.CR3")
        try Data("wrong".utf8).write(to: URL(fileURLWithPath: destination), options: .atomic)

        let replay = service.execute(plan, options: options)
        #expect(replay.alreadyPresent.isEmpty)
        #expect(replay.failed.first?.code == GatherErrorCode.INGEST_CHECKSUM_MISMATCH.rawValue)
        #expect(try String(contentsOfFile: destination, encoding: .utf8) == "wrong")
    }

    @Test("XMP sidecar 随照片一起搬（主目的地与第二目的地都带上）")
    func sidecarTravelsWithPhoto() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "raw"])
        let sidecar = (source as NSString).appendingPathComponent("a.xmp")
        try Data("<xmp/>".utf8).write(to: URL(fileURLWithPath: sidecar))
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}", secondDestinationRoot: second)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        #expect(plan.items.first?.sidecarPath != nil)
        let result = service.execute(plan, options: options)
        #expect(result.failed.isEmpty)
        #expect(FileManager.default.fileExists(
            atPath: (dest as NSString).appendingPathComponent("a.xmp")))
        #expect(FileManager.default.fileExists(
            atPath: (second as NSString).appendingPathComponent("a.xmp")))
    }

    @Test("已导入校验和命中 → 计划阶段跳过（不重复占盘）")
    func existingChecksumSkipsDuplicate() async throws {
        let source = try makeSource(["dup.CR3"], contents: ["dup.CR3": "dup-payload"])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let path = (source as NSString).appendingPathComponent("dup.CR3")
        let sum = try service.checksum(path)
        let plan = try await service.plan(
            sourcePaths: [source],
            options: IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}"),
            existingChecksums: [sum: "existing-photo"])
        #expect(plan.items.isEmpty)
        #expect(plan.skipped.count == 1)
    }

    @Test("RAW+JPEG 共享 sidecar：第二张不因源 sidecar 已被第一张移走而假失败")
    func sharedSidecarDoesNotFakeFailure() async throws {
        let source = try makeSource(["a.CR3", "a.JPG"], contents: ["a.CR3": "raw", "a.JPG": "jpg"])
        let sidecar = (source as NSString).appendingPathComponent("a.xmp")
        try Data("<xmp/>".utf8).write(to: URL(fileURLWithPath: sidecar))
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        let plan = try await service.plan(sourcePaths: [source], options: options)
        #expect(plan.items.count == 2)
        let result = service.execute(plan, options: options)
        #expect(result.failed.isEmpty)
        #expect(result.copied.count == 2)
        #expect(FileManager.default.fileExists(
            atPath: (dest as NSString).appendingPathComponent("a.xmp")))
    }

    @Test("{seq} 模板下 RAW+JPEG 共享 sidecar：兄弟共用同一目标 stem，只复制一份 sidecar")
    func sharedSidecarWithSequenceTemplate() async throws {
        let source = try makeSource(["a.CR3", "a.JPG"], contents: ["a.CR3": "raw", "a.JPG": "jpg"])
        let sidecar = (source as NSString).appendingPathComponent("a.xmp")
        try Data("<xmp/>".utf8).write(to: URL(fileURLWithPath: sidecar))
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(destinationRoot: dest, renameTemplate: "{seq}.{ext}")
        let plan = try await service.plan(sourcePaths: [source], options: options)
        #expect(plan.items.count == 2)
        // 兄弟必须同 stem：sidecar 按 stem 推导，stem 不同会让第二张解析到不存在的 .xmp，
        // RAW/JPEG 的配对键（stem）也会一起失配。
        #expect(Set(plan.items.map { TSPath.stem($0.destPath) }).count == 1,
                "RAW+JPEG 兄弟必须落在同一目标 stem 上")
        // （xmpSidecarPath 由 stem 推导，与上一条同源；这里改断言磁盘事实。）
        let xmpsAfterPlan = try recursiveFiles(dest).filter { $0.hasSuffix(".xmp") }
        #expect(xmpsAfterPlan.isEmpty, "计划阶段不落盘")
        let result = service.execute(plan, options: options)
        #expect(result.failed.isEmpty)
        let xmps = try FileManager.default.contentsOfDirectory(atPath: dest)
            .filter { $0.hasSuffix(".xmp") }
        #expect(xmps.count == 1, "共享 sidecar 不能在目标端分裂成两份")
        #expect(result.copied.count == 2)
    }

    @Test("第二目的地撞名：整张回滚，源文件保留且不会同时进 copied 与 failed")
    func secondDestinationConflictRollsBack() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "payload"])
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        // 第二目的地已有同名文件 → 执行阶段失败（计划阶段还没写主副本）。
        let existingSecond = (second as NSString).appendingPathComponent("a.CR3")
        try Data("other".utf8).write(to: URL(fileURLWithPath: existingSecond))
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}", secondDestinationRoot: second)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let result = service.execute(plan, options: options)
        #expect(result.failed.count == 1)
        #expect(result.copied.isEmpty, "失败项不得同时进 copied（否则会被登记成幽灵）")
        #expect(result.secondCopied.isEmpty)
        #expect(FileManager.default.fileExists(
            atPath: (source as NSString).appendingPathComponent("a.CR3")), "复制模式失败也要保留源")
        #expect(!FileManager.default.fileExists(
            atPath: (dest as NSString).appendingPathComponent("a.CR3")), "主副本必须回滚")
        #expect(try String(contentsOfFile: existingSecond, encoding: .utf8) == "other",
                "既有第二目的地文件不得被覆盖")
    }

    @Test("sidecar 目标已存在且内容不同：整张失败并回滚，不覆盖既有 sidecar")
    func sidecarContentConflictRollsBack() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "payload"])
        try Data("<xmp>new</xmp>".utf8).write(
            to: URL(fileURLWithPath: (source as NSString).appendingPathComponent("a.xmp")))
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let existingSidecar = (dest as NSString).appendingPathComponent("a.xmp")
        try Data("<xmp>old</xmp>".utf8).write(to: URL(fileURLWithPath: existingSidecar))
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let result = service.execute(plan, options: options)
        #expect(result.failed.count == 1)
        #expect(result.failed.first?.message.contains("目标已存在") == true,
                "失败原因必须说明是目标已存在的冲突")
        #expect(result.copied.isEmpty)
        #expect(try String(contentsOfFile: existingSidecar, encoding: .utf8) == "<xmp>old</xmp>",
                "既有 sidecar 不得被覆盖")
        #expect(try String(contentsOfFile: (source as NSString).appendingPathComponent("a.CR3"),
                           encoding: .utf8) == "payload", "失败后源文件必须仍在")
    }

    @Test("默认模板 + 第二目的地 + RAW/JPEG 成对：第二张不假失败，二目的地只有一份 sidecar")
    func secondDestinationWithSharedSidecar() async throws {
        let source = try makeSource(["a.CR3", "a.JPG"], contents: ["a.CR3": "raw", "a.JPG": "jpg"])
        try Data("<xmp/>".utf8).write(
            to: URL(fileURLWithPath: (source as NSString).appendingPathComponent("a.xmp")))
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        // 默认模板就含 {seq:4}，兄弟必然共用目标 stem。
        let options = IngestOptions(destinationRoot: dest, secondDestinationRoot: second)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        #expect(plan.items.count == 2)
        let result = service.execute(plan, options: options)
        #expect(result.failed.isEmpty, "共享 sidecar + 第二目的地不得让第二张假失败")
        #expect(result.copied.count == 2)
        #expect(result.secondCopied.count == 2)
        let xmps = try recursiveFiles(second).filter { $0.hasSuffix(".xmp") }
        #expect(xmps.count == 1, "第二目的地也只能有一份共享 sidecar")
    }

    @Test("同一 plan 重复执行：目标已存在时失败，但绝不删除既有文件")
    func reexecuteDoesNotDeleteExistingFile() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "payload"])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let first = service.execute(plan, options: options)
        #expect(first.copied.count == 1)
        let second = service.execute(plan, options: options)
        #expect(second.failed.count == 1)
        #expect(second.copied.isEmpty)
        #expect(FileManager.default.fileExists(atPath: first.copied[0]),
                "回滚只允许删本张自己产出的文件")
        #expect(try String(contentsOfFile: first.copied[0], encoding: .utf8) == "payload")
    }

    @Test("回滚清理（copy）：第二目的地冲突时照片与 sidecar 都不得留在目的地")
    func rollbackRemovesPhotoAndSidecarInCopyMode() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "payload"])
        try Data("<xmp/>".utf8).write(
            to: URL(fileURLWithPath: (source as NSString).appendingPathComponent("a.xmp")))
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        try Data("other".utf8).write(
            to: URL(fileURLWithPath: (second as NSString).appendingPathComponent("a.CR3")))
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}", secondDestinationRoot: second)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let result = service.execute(plan, options: options)
        #expect(result.failed.count == 1)
        #expect(!FileManager.default.fileExists(
            atPath: (dest as NSString).appendingPathComponent("a.CR3")), "已落地的照片必须回滚")
        #expect(!FileManager.default.fileExists(
            atPath: (dest as NSString).appendingPathComponent("a.xmp")), "已复制的 sidecar 必须回滚")
        #expect(FileManager.default.fileExists(
            atPath: (source as NSString).appendingPathComponent("a.CR3")), "copy 模式保留源")
        #expect(FileManager.default.fileExists(
            atPath: (source as NSString).appendingPathComponent("a.xmp")))
    }

    @Test("回滚清理（move）：照片与 sidecar 都必须回到源目录，源不得丢")
    func rollbackRestoresSourceInMoveMode() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "payload"])
        try Data("<xmp/>".utf8).write(
            to: URL(fileURLWithPath: (source as NSString).appendingPathComponent("a.xmp")))
        let dest = try makeDestination()
        let second = try makeDestination()
        defer {
            [source, dest, second].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        try Data("other".utf8).write(
            to: URL(fileURLWithPath: (second as NSString).appendingPathComponent("a.CR3")))
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}",
            secondDestinationRoot: second, moveInsteadOfCopy: true)
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let result = service.execute(plan, options: options)
        #expect(result.failed.count == 1)
        #expect(FileManager.default.fileExists(
            atPath: (source as NSString).appendingPathComponent("a.CR3")), "move 模式失败必须把源移回")
        #expect(FileManager.default.fileExists(
            atPath: (source as NSString).appendingPathComponent("a.xmp")))
        #expect(!FileManager.default.fileExists(
            atPath: (dest as NSString).appendingPathComponent("a.CR3")))
        #expect(!FileManager.default.fileExists(
            atPath: (dest as NSString).appendingPathComponent("a.xmp")))
    }

    @Test("同 stem 兄弟：既有异内容文件 → 整组冲突，谁都不得落地")
    func siblingConflictPropagates() async throws {
        let source = try makeSource(["a.CR3", "a.JPG"], contents: ["a.CR3": "raw", "a.JPG": "jpg"])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let existing = (dest as NSString).appendingPathComponent("a.CR3")
        try Data("different".utf8).write(to: URL(fileURLWithPath: existing))
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        let plan = try await service.plan(sourcePaths: [source], options: options)
        #expect(plan.items.count == 2)
        let allConflict = plan.items.allSatisfy { $0.conflict }
        #expect(allConflict, "兄弟必须一起判冲突，不能只判后来者")
        let result = service.execute(plan, options: options)
        #expect(result.copied.isEmpty)
        #expect(result.skipped.count == 2)
        #expect(try String(contentsOfFile: existing, encoding: .utf8) == "different")
    }

    @Test("目录与其内文件同时传入：同一文件只计划一次")
    func dedupesNestedSources() async throws {
        let source = try makeSource(["a.CR3", "b.CR3"], contents: [:])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let plan = try await service.plan(
            sourcePaths: [source, (source as NSString).appendingPathComponent("a.CR3")],
            options: IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        )
        #expect(plan.items.count == 2, "枚举结果与显式参数重复时必须去重")
    }

    @Test("目标已有不同内容 → 冲突，执行时跳过且绝不覆盖")
    func conflictIsNotOverwritten() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "new"])
        let dest = try makeDestination()
        defer {
            try? FileManager.default.removeItem(atPath: source)
            try? FileManager.default.removeItem(atPath: dest)
        }
        let existing = (dest as NSString).appendingPathComponent("a.CR3")
        try Data("old".utf8).write(to: URL(fileURLWithPath: existing))

        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        let plan = try await service.plan(sourcePaths: [source], options: options)
        #expect(plan.conflictCount == 1)

        let result = service.execute(plan, options: options)
        #expect(result.copied.isEmpty)
        #expect(result.skipped.count == 1)
        #expect(try String(contentsOfFile: existing, encoding: .utf8) == "old")
    }

    @Test("目标是同内容 → 计划阶段不复制但单列 alreadyPresent（幂等重跑可登记）")
    func identicalDestinationIsSkipped() async throws {
        let source = try makeSource(["a.CR3"], contents: ["a.CR3": "same"])
        let dest = try makeDestination()
        defer {
            try? FileManager.default.removeItem(atPath: source)
            try? FileManager.default.removeItem(atPath: dest)
        }
        let existing = (dest as NSString).appendingPathComponent("a.CR3")
        try Data("same".utf8).write(to: URL(fileURLWithPath: existing))

        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let plan = try await service.plan(
            sourcePaths: [source],
            options: IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        )
        #expect(plan.items.isEmpty)
        #expect(plan.skipped.isEmpty, "同内容目标不是“跳过源”，而是已落地目标")
        #expect(plan.alreadyPresent == [existing])
    }

    // MARK: - P0 / C1：日期与相机来自 EXIF

    @Test("摄取模板：EXIF DateTimeOriginal 决定目录，{camera} 用 Model")
    func planUsesExifDateAndCamera() async throws {
        let source = try makeSource(["a.CR3", "b.CR3"], contents: [:])
        let dest = try makeDestination()
        defer {
            try? FileManager.default.removeItem(atPath: source)
            try? FileManager.default.removeItem(atPath: dest)
        }
        // now 故意设成"今天"：若代码回退到导入时间，目录会变成 1970/01/01。
        let service = IngestService(
            now: { Date(timeIntervalSince1970: 0) },
            exif: IngestStubExif(date: "2024:05:01 10:20:30", model: "X-T5"))
        let plan = try await service.plan(
            sourcePaths: [source],
            options: IngestOptions(
                destinationRoot: dest,
                renameTemplate: "{yyyy}/{MM}/{dd}/{camera}-{seq:4}.{ext}"))
        #expect(plan.items.count == 2)
        for item in plan.items {
            let relative = String(item.destPath.dropFirst(dest.count + 1))
            #expect(relative.hasPrefix("2024/05/01/X-T5-"), "实际：\(relative)")
        }
    }

    @Test("摄取模板：没有 EXIF 时回退文件 mtime，不落到导入当天")
    func planFallsBackToMtime() async throws {
        let source = try makeSource(["a.CR3"], contents: [:])
        let dest = try makeDestination()
        defer {
            try? FileManager.default.removeItem(atPath: source)
            try? FileManager.default.removeItem(atPath: dest)
        }
        let file = (source as NSString).appendingPathComponent("a.CR3")
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: mtime], ofItemAtPath: file)

        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let plan = try await service.plan(
            sourcePaths: [source],
            options: IngestOptions(
                destinationRoot: dest, renameTemplate: "{yyyy}/{MM}/{dd}/{orig}.{ext}"))
        let first = try #require(plan.items.first)
        let relative = String(first.destPath.dropFirst(dest.count + 1))
        // 日期按本地时区解释：期望值同样用当前日历推导，避免 UTC+8 下跨日。
        let parts = Calendar(identifier: .gregorian)
            .dateComponents(in: .current, from: mtime)
        let expected = String(
            format: "%04d/%02d/%02d/", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        #expect(relative.hasPrefix(expected), "实际：\(relative)")
    }
    // MARK: - Review P0-2：replace 备份不得静默删除

    @Test("replace：发现上次遗留的 .gather-prev 备份时必须拒绝覆盖且不删备份")
    func replaceRefusesLeftoverBackup() async throws {
        let source = try makeSource(["a.jpg"], contents: ["a.jpg": "payload-new"])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let legacyOriginal = (dest as NSString).appendingPathComponent("a.jpg")
        try Data("payload-old".utf8).write(to: URL(fileURLWithPath: legacyOriginal))
        let leftover = legacyOriginal + ".gather-prev-legacy"
        try Data("payload-original".utf8).write(to: URL(fileURLWithPath: leftover))

        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        // 跨会话重复的键是"即将导入的源文件校验和"（库里已登记同内容的一份）。
        let incomingChecksum = try service.checksum(
            (source as NSString).appendingPathComponent("a.jpg"))
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}",
            duplicatePolicy: .replace, sessionId: "s1", sessionSourceRoot: dest)
        let plan = try await service.plan(
            sourcePaths: [source], options: options,
            libraryDuplicates: [incomingChecksum: SessionService.LibraryDuplicateTarget(
                photoId: "p1", sessionId: "s1", filepath: legacyOriginal)])
        let result = service.execute(plan, options: options)

        #expect(result.copied.isEmpty, "遗留备份存在时不得覆盖")
        #expect(result.failed.count == 1)
        #expect(result.failed.first?.message.contains("遗留的备份") == true)
        #expect(FileManager.default.fileExists(atPath: leftover), "用户原件备份绝不能被删除")
        let content = try String(contentsOfFile: legacyOriginal, encoding: .utf8)
        #expect(content == "payload-old", "原文件必须保持不动")
    }

    @Test("replace：无遗留备份时成功覆盖，且不留下 .gather-prev 残留")
    func replaceSucceedsAndCleansBackup() async throws {
        let source = try makeSource(["a.jpg"], contents: ["a.jpg": "payload-new"])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let original = (dest as NSString).appendingPathComponent("a.jpg")
        try Data("payload-old".utf8).write(to: URL(fileURLWithPath: original))

        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let incomingChecksum = try service.checksum(
            (source as NSString).appendingPathComponent("a.jpg"))
        let options = IngestOptions(
            destinationRoot: dest, renameTemplate: "{orig}.{ext}",
            duplicatePolicy: .replace, sessionId: "s1", sessionSourceRoot: dest)
        let plan = try await service.plan(
            sourcePaths: [source], options: options,
            libraryDuplicates: [incomingChecksum: SessionService.LibraryDuplicateTarget(
                photoId: "p1", sessionId: "s1", filepath: original)])
        let result = service.execute(plan, options: options)

        #expect(result.failed.isEmpty)
        #expect(result.replaced == [original])
        let content = try String(contentsOfFile: original, encoding: .utf8)
        #expect(content == "payload-new")
        let entries = try FileManager.default.contentsOfDirectory(atPath: dest)
        #expect(!entries.contains { $0.contains(".gather-prev") }, "成功路径必须清理备份")
    }

    // MARK: - Wave5（F4）：统一可导入白名单 + 不支持格式可见

    @Test("Wave5-F4：.iiq/.3fr 等可解码 RAW 能进 plan，.gif/.mov 计入分组，sidecar 不算")
    func planReportsUnsupportedFormatsAndAcceptsWideRawWhitelist() async throws {
        let source = try makeSource(
            [".DS_Store", "a.CR3", "b.IIQ", "c.3fr", "d.GIF", "e.mov", "f.xmp"],
            contents: [:])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        let plan = try await service.plan(sourcePaths: [source], options: options)

        #expect(plan.items.count == 3, "RAW 白名单必须覆盖 .CR3/.IIQ/.3fr")
        #expect(plan.items.map { ($0.sourcePath as NSString).lastPathComponent }.sorted()
            == ["a.CR3", "b.IIQ", "c.3fr"], "扩展名判定大小写不敏感")
        // .gif/.mov 进统计；.xmp sidecar 与隐藏文件不算"用户想导入的照片"。
        #expect(plan.unsupportedFormats.count == 2)
        #expect(plan.unsupportedFormats.extensions["gif"] == 1)
        #expect(plan.unsupportedFormats.extensions["mov"] == 1)
        #expect(!plan.unsupportedFormats.extensions.keys.contains("xmp"))
        #expect(!plan.unsupportedFormats.extensions.keys.contains("ds_store"))
        #expect(plan.unsupportedFormats.samplePaths.count == 2, "样例最多保留前 5 个")
    }

    @Test("Wave5-F4：执行结果带出不支持格式统计（结果区可见）")
    func executeCarriesUnsupportedFormats() async throws {
        let source = try makeSource(["a.CR3", "b.gif"], contents: [:])
        let dest = try makeDestination()
        defer {
            [source, dest].forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
        let service = IngestService(now: { Date(timeIntervalSince1970: 0) })
        let options = IngestOptions(destinationRoot: dest, renameTemplate: "{orig}.{ext}")
        let plan = try await service.plan(sourcePaths: [source], options: options)
        let result = service.execute(plan, options: options)

        #expect(result.copied.count == 1)
        #expect(result.unsupportedFormats.count == 1)
        #expect(result.unsupportedFormats.extensions["gif"] == 1)
        #expect(result.unsupportedFormats.samplePaths.first?.hasSuffix("b.gif") == true)
    }

    @Test("Wave5-F4：预检 DTO 旧载荷缺键时 unsupportedFormats 按空解码")
    func previewDecodesLegacyPayloadWithoutUnsupportedFormats() throws {
        let legacy = #"""
        {"totalCount":1,"newCount":1,"libraryDuplicateCount":0,
         "conflictCount":0,"unreadableCount":0,"policy":"skip"}
        """#
        let preview = try JSONDecoder().decode(
            SessionIngestPreview.self, from: Data(legacy.utf8))
        #expect(preview.unsupportedFormats.count == 0)
        #expect(preview.unsupportedFormats.extensions.isEmpty)
        #expect(preview.unsupportedFormats.samplePaths.isEmpty)
    }

}

/// P0 / C1：可注入的 EXIF 端口（只回拍摄日期与型号）。
private struct IngestStubExif: ExifProvider, @unchecked Sendable {
    var date: String?
    var model: String?

    func parse(filePath: String, isJpeg: Bool) async throws -> MetadataParseSegments? {
        var ifd0: [String: JSONValue] = [:]
        if let model { ifd0["Model"] = .string(model) }
        var exif: [String: JSONValue] = [:]
        if let date { exif["DateTimeOriginal"] = .string(date) }
        return MetadataParseSegments(
            ifd0: ifd0.isEmpty ? nil : .object(ifd0),
            exif: exif.isEmpty ? nil : .object(exif))
    }

}
