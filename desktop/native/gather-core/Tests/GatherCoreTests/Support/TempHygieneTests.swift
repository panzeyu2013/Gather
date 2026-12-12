// desktop/native/gather-core/Tests/GatherCoreTests/Support/TempHygieneTests.swift
import Foundation
import GatherTestSupport
import Testing

@Suite
struct TempHygieneTests {
    // 用例只操作自己的模拟 TMPDIR，不修改进程环境或触碰其他并行用例。
    private let parent: URL
    private let files = FileManager.default

    init() throws {
        parent = URL(fileURLWithPath: try makeTempDir(prefix: "gather-hygiene"), isDirectory: true)
    }

    @Test
    func processDirectoryUsesConfiguredTempRoot() {
        let processRoot = parent.deletingLastPathComponent()
        #expect(processRoot.lastPathComponent.hasPrefix("gather-repo-tests-"))
        #expect(processRoot.deletingLastPathComponent().resolvingSymlinksInPath().path
            == testTempRoot().resolvingSymlinksInPath().path)
    }

    @Test
    func temporaryFileRewritesTruncateAndClose() throws {
        let path = try writeTempFile(in: parent.path, name: "photo.jpg")
        #expect(files.contents(atPath: path) == Data("fake-image-bytes".utf8))
        for data in [Data([0, 1, 2]), Data()] {
            #expect(try writeTempFile(in: parent.path, name: "photo.jpg", content: data) == path)
            #expect(files.contents(atPath: path) == data)
        }
    }

    @Test
    func temporaryFileRejectsInvalidPathsAndLinks() throws {
        let target = try writeTempFile(in: parent.path, name: "photo")
        try files.createSymbolicLink(atPath: parent.path + "/link", withDestinationPath: target)
        try files.linkItem(atPath: target, toPath: parent.path + "/alias")
        for name in ["", "../outside", "photo\0.jpg"] {
            #expect(throws: CocoaError.self) { try writeTempFile(in: parent.path, name: name, content: Data()) }
        }
        for name in ["alias", "link"] {
            #expect(throws: POSIXError.self) { try writeTempFile(in: parent.path, name: name, content: Data()) }
        }
        #expect(throws: POSIXError.self) { try writeTempFile(in: parent.path + "/missing", name: "photo") }
        #expect(files.contents(atPath: target) == Data("fake-image-bytes".utf8))
        #expect(try files.destinationOfSymbolicLink(atPath: parent.path + "/link") == target)
    }

    @Test
    func sweepOnlyRemovesTheCurrentOwner() throws {
        let owner = try TempHygiene(parent: parent)
        let first = try owner.makeDirectory(prefix: "case")
        let second = try owner.makeDirectory(prefix: "case")
        let other = try TempHygiene(parent: parent).makeDirectory(prefix: "case")
        let log = parent.appendingPathComponent("gather-user.log")
        try Data("keep".utf8).write(to: log)
        try files.createSymbolicLink(at: first.appendingPathComponent("link"), withDestinationURL: other)
        #expect(first != second)
        #expect(throws: CocoaError.self) { try owner.makeDirectory(prefix: "../outside") }
        owner.sweep(environment: [:])
        owner.sweep(environment: [:])
        #expect(!files.fileExists(atPath: first.deletingLastPathComponent().path))
        #expect(!files.fileExists(atPath: second.path))
        #expect(files.fileExists(atPath: other.path))
        #expect(try Data(contentsOf: log) == Data("keep".utf8))
    }

    @Test(arguments: ["TEST_LOG", "TEST_EVENT_STREAM"])
    func preservesOutputAncestorsAndSymbolicLinks(_ key: String) throws {
        let owner = try TempHygiene(parent: parent)
        let directory = try owner.makeDirectory(prefix: "case")
        let log = directory.appendingPathComponent("gather-run.log")
        try Data("keep".utf8).write(to: log)
        let alias = parent.appendingPathComponent("alias")
        let relative = directory.deletingLastPathComponent().lastPathComponent + "/" + directory.lastPathComponent
        try files.createSymbolicLink(atPath: alias.path, withDestinationPath: relative)
        let outward = directory.appendingPathComponent("out")
        try files.createSymbolicLink(atPath: outward.path, withDestinationPath: "../../")
        let chain = parent.appendingPathComponent("chain")
        try files.createSymbolicLink(at: chain, withDestinationURL: outward)
        for path in [log, alias.appendingPathComponent("gather-run.log"), outward, chain] {
            owner.sweep(environment: [key: path.path])
            #expect(try Data(contentsOf: log) == Data("keep".utf8))
        }
        owner.sweep(environment: [key: parent.appendingPathComponent("other.log").path])
        #expect(!files.fileExists(atPath: directory.path))
    }

    @Test
    func refusesReplacedRootsAndOwnerMarkers() throws {
        let owner = try TempHygiene(parent: parent)
        let root = try owner.makeDirectory(prefix: "case").deletingLastPathComponent()
        let marker = root.appendingPathComponent(".gather-temp-owner")
        let contents = Data("\(getpid())\n".utf8)
        #expect(try Data(contentsOf: marker) == contents)
        try Data("0\n".utf8).write(to: marker)
        owner.sweep(environment: [:])
        #expect(files.fileExists(atPath: root.path))
        try files.removeItem(at: marker)
        let external = parent.appendingPathComponent("copy")
        try contents.write(to: external)
        try files.createSymbolicLink(at: marker, withDestinationURL: external)
        owner.sweep(environment: [:])
        #expect(files.fileExists(atPath: marker.path))

        let original = parent.appendingPathComponent("renamed")
        try files.moveItem(at: root, to: original)
        try files.createSymbolicLink(at: root, withDestinationURL: original)
        #expect(throws: CocoaError.self) { try owner.makeDirectory(prefix: "redirected") }
        owner.sweep(environment: [:])
        #expect(files.fileExists(atPath: root.path))
        try files.removeItem(at: root)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        try contents.write(to: marker)
        owner.sweep(environment: [:])
        #expect(files.fileExists(atPath: marker.path))
    }
}
