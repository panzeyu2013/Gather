// Host side of the document-bound Capture One handoff.
import Foundation
import GatherProtocol
import GatherUI

extension CaptureOneBridge {
    func handoffDocuments() async throws -> [CaptureOneHandoffDocument] {
        let appName = try await captureOneApplicationName()
        let report = try await runAppleScript(Self.handoffDocumentsScript(appName: appName))
        let lines = try Self.handoffLines(report)
        guard lines.first == "DOCUMENTS", lines.last == "END" else {
            throw Self.invalidHandoffReport
        }
        var seen = Set<String>()
        return try lines.dropFirst().dropLast().compactMap { line in
            let fields = Self.handoffFields(line)
            guard fields.count == 3 else { throw Self.invalidHandoffReport }
            guard !fields[0].isEmpty, !fields[2].isEmpty else { return nil }
            let document = CaptureOneHandoffDocument(scriptID: fields[0], name: fields[1], path: fields[2])
            return seen.insert(document.id).inserted ? document : nil
        }
    }

    func previewHandoff(
        document: CaptureOneHandoffDocument,
        paths: [String]
    ) async throws -> CaptureOneHandoffPreview {
        let appName = try await captureOneApplicationName()
        let report = try await runHandoffScript(
            Self.handoffPreviewScript(appName: appName, document: document, paths: paths))
        let lines = try Self.handoffLines(report)
        let header = Self.handoffFields(lines.first ?? "")
        guard header.count == 3, header[0] == "PREVIEW", !header[1].isEmpty, lines.last == "END" else {
            throw Self.invalidHandoffReport
        }

        var variants = Array(repeating: [CaptureOneHandoffVariant](), count: paths.count)
        for line in lines.dropFirst().dropLast() {
            let fields = Self.handoffFields(line)
            guard fields.count == 7,
                  let row = Int(fields[0]), row > 0, row <= paths.count,
                  !fields[1].isEmpty, !variants[row - 1].contains(where: { $0.id == fields[1] }),
                  ScanPath.canonical(fields[2]) == ScanPath.canonical(paths[row - 1]),
                  let position = Int(fields[3]), position > 0,
                  let rating = Int(fields[4]), (0...5).contains(rating),
                  let colorTag = Int(fields[5]), fields[6] == "0" || fields[6] == "1" else {
                throw Self.invalidHandoffReport
            }
            variants[row - 1].append(CaptureOneHandoffVariant(
                id: fields[1], path: fields[2], position: position, rating: rating, colorTag: colorTag,
                picked: fields[6] == "1"))
        }
        return CaptureOneHandoffPreview(
            collectionID: header[1], collectionName: header[2],
            variants: variants.map { $0.sorted { $0.position < $1.position } })
    }

    func performHandoff(
        document: CaptureOneHandoffDocument,
        collectionID: String,
        targets: [CaptureOneHandoffTarget],
        action: CaptureOneHandoffAction
    ) async throws -> CaptureOneHandoffResult {
        let requestedPaths = Set(targets.map { ScanPath.canonical($0.photo.photoPath) })
        guard !document.scriptID.isEmpty, !document.path.isEmpty, !collectionID.isEmpty, !targets.isEmpty,
              requestedPaths.count == targets.count,
              targets.allSatisfy({
                  !$0.variant.id.isEmpty && $0.variant.path.hasPrefix("/")
                      && ScanPath.canonical($0.photo.photoPath) == ScanPath.canonical($0.variant.path)
              }) else {
            throw CommandError.localized("交接目标已变化，请重新预检。")
        }
        if case .createAlbum(let name) = action,
           name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CommandError.localized("请输入 Capture One 相册名称。")
        }
        let appName = try await captureOneApplicationName()
        let report = try await runHandoffScript(Self.handoffMutationScript(
            appName: appName, document: document, collectionID: collectionID, targets: targets, action: action))
        let lines = try Self.handoffLines(report)
        switch action {
        case .writeJudgements:
            let statuses = lines.dropFirst().dropLast()
            guard lines.first == "WRITTEN", lines.last == "END", statuses.count == targets.count,
                  statuses.allSatisfy({ $0 == "0" || $0 == "1" }) else {
                throw Self.invalidHandoffReport
            }
            let unconfirmed = zip(targets, statuses).compactMap { target, status in
                status == "0" ? target.photo.photoPath : nil
            }
            return .judgements(written: targets.count - unconfirmed.count, unconfirmedPaths: unconfirmed)
        case .createAlbum(let name):
            let fields = Self.handoffFields(lines.first ?? "")
            guard lines.count == 1, fields.count == 4, fields[0] == "ALBUM",
                  let matched = Int(fields[1]), (0...targets.count).contains(matched),
                  let companions = Int(fields[2]), companions >= 0,
                  fields[3] == "false" || (fields[3] == "true" && matched == targets.count) else {
                throw Self.invalidHandoffReport
            }
            return .album(name: name, matched: matched, companions: companions, selectionConfirmed: fields[3] == "true")
        }
    }

    private static var invalidHandoffReport: CaptureOneBridgeError {
        .scriptFailed("unexpected Capture One handoff report")
    }

    private static func handoffFields(_ line: String) -> [String] {
        line.components(separatedBy: "\t").map(unescapeVariantField)
    }

    private static func handoffLines(_ report: String) throws -> [String] {
        var lines = report.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() } // osascript appends one newline.
        let failure = handoffFields(lines.first ?? "")
        guard failure.first == "ERROR" else { return lines }
        switch failure.dropFirst().first {
        case "document":
            throw CommandError.localized("目标 Capture One 文档已关闭或变化，请重新选择。")
        case "collection":
            throw CommandError.localized("Capture One 的目标集合已变化，请重新预检。")
        case "variant":
            throw CommandError.localized("Capture One 的目标变体已变化，请重新预检。")
        case "judgement":
            throw CommandError.localized("Capture One 的星级、色标或保留状态已变化，请重新预检。")
        case "album":
            throw CommandError.localized("Capture One 已有同名集合，请为本次交接使用其他相册名称。")
        case "albumVariants":
            throw CommandError.localized("同名相册的变体与当前预检不一致。请切换到该相册重新预检，或使用新相册名称。")
        default:
            throw invalidHandoffReport
        }
    }

    private func runHandoffScript(_ script: String) async throws -> String {
        if appleScriptRunner != nil || script.utf8.count < 32_000 {
            return try await runAppleScript(script, timeout: 60)
        }
        // Large selections can exceed the system argument limit. Pass the script as a file.
        let directory = TemporaryPaths.directory().appendingPathComponent(
            "Gather-CaptureOne-\(UUID().uuidString)", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let scriptFile = directory.appendingPathComponent("handoff.applescript")
        try Data(script.utf8).write(to: scriptFile, options: .atomic)
        return try await runProcess(executable: "/usr/bin/osascript", arguments: [scriptFile.path], timeout: 60)
    }
}
