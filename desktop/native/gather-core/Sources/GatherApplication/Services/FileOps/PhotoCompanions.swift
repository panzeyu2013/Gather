import Foundation
import GatherProtocol
import GatherDelivery

/// 每成功一次移动或复制就登记一次，之后的任意一步抛错都能撤回之前的动作。
struct PhotoFileAction {
    let source: String
    let target: String
    let isCopy: Bool
}

/// 按物理目录和文件名查找伴随文件。工作区外的变体也可能使用同一份侧车。
struct PhotoCompanions {
    private var sidecars: [String: String] = [:]
    private var photos: [String: Set<String>] = [:]
    private var backups: [String: [String]] = [:]

    init(paths: [String], manager: FileManager = .default) throws {
        for (directory, members) in Dictionary(grouping: paths, by: TSPath.dirname) {
            let stems = Set(members.map { XMPBackupNaming.fold(TSPath.stem($0)) })
            for name in try manager.contentsOfDirectory(atPath: directory) {
                if let backup = XMPBackupNaming.source(of: name) {
                    guard stems.contains(XMPBackupNaming.fold(TSPath.stem(backup.base))) else { continue }
                    let key = Self.key(directory, backup.base)
                    backups[key, default: []].append(TSPath.join(directory, name))
                    continue
                }
                guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { continue }
                let stem = String(name[..<dot]).lowercased()
                guard stems.contains(stem) else { continue }
                let key = Self.key(directory, stem)
                let ext = name[dot...].lowercased()
                if ext == ".xmp" {
                    guard sidecars[key] == nil else {
                        throw GatherError.invalidParameter(field: "sidecar", reason: "同名侧车不唯一")
                    }
                    sidecars[key] = TSPath.join(directory, name)
                } else if PhotoFileTypes.supportedExtensions.contains(ext) {
                    photos[key, default: []].insert(TSPath.join(directory, name))
                }
            }
        }
    }

    private static func key(_ directory: String, _ name: String) -> String {
        TSPath.join(directory, XMPBackupNaming.fold(name))
    }

    func sidecar(for path: String) -> String? {
        sidecars[Self.key(TSPath.dirname(path), TSPath.stem(path))]
    }

    func hasSibling(of path: String, excluding paths: Set<String>) -> Bool {
        let key = Self.key(TSPath.dirname(path), TSPath.stem(path))
        return photos[key]?.contains { !paths.contains($0) } ?? false
    }

    func moveBackups(
        from source: String, to target: String, moveSidecar: Bool,
        manager: FileManager, actions: inout [PhotoFileAction]
    ) throws {
        var carriers: [(String, String)] = []
        if moveSidecar { carriers.append((TSPath.xmpSidecarPath(source), TSPath.xmpSidecarPath(target))) }
        if MetadataTargetPolicy.isJPEG(source) { carriers.append((source, target)) }
        for (old, new) in carriers {
            let key = Self.key(TSPath.dirname(old), TSPath.basename(old))
            for original in (backups[key] ?? []).sorted() {
                let destination = XMPBackupNaming.relocated(
                    backupPath: original, oldXMPPath: old, newXMPPath: new)
                guard original != destination else { continue }
                guard !manager.fileExists(atPath: destination) else {
                    throw RejectedMover.MoveError.backupConflict(destination)
                }
                _ = try DeliveryBackupPath.validate(xmpPath: old, backupPath: original)
                try manager.moveItem(atPath: original, toPath: destination)
                actions.append(PhotoFileAction(source: original, target: destination, isCopy: false))
            }
        }
    }
}
