// 图库按源侧车分组提交改名与移动。每个目录只扫描一次，按磁盘上的同名变体判断是否共享。
// 先登记可逆文件操作，再用一次事务迁移组内的照片、交付和绑定。失败时逆序补偿。
// 替换只允许覆盖批次外的非共享目标，原目标临时留存至事务成功。
import Foundation
import GatherProtocol
import GatherPersistence
import GatherDelivery

/// 盘上拍摄元数据（重命名 token 的日期/相机来源）。
public struct PhotoCaptureMetadata: Equatable, Sendable {
    public var date: Date?
    public var cameraModel: String?

    public init(date: Date? = nil, cameraModel: String? = nil) {
        self.date = date
        self.cameraModel = cameraModel
    }
}

public struct PhotoFileOpsService: Sendable {
    /// 路径迁移（photos.filepath/filename + sidecar 绑定 + 交付/关键词来源 + asset_files）
    /// 由宿主在**一个事务**内完成（生产 = AssetRepo.relocatePhotoPathsAfterMove）。
    public typealias Relocate = @Sendable (_ photoId: String, _ oldPath: String, _ newPath: String, _ sharesSidecar: Bool) throws -> Void
    /// EXIF 拍摄元数据读取接缝（生产 = ImageIO；测试注入固定值）。
    public typealias CaptureMetadataReader = @Sendable (_ filePath: String) async -> PhotoCaptureMetadata?

    /// 单批上限：一次误选不该把 UI 卡成分钟级（与 C1 变体写回同口径）。
    public static let maxItems = 500

    private let photoRepo: any PhotoRepository
    private let transactions: any TransactionRunner
    private let fileLock: XMPFileLock
    private let relocate: Relocate?
    private let captureMetadata: CaptureMetadataReader

    public init(
        photoRepo: any PhotoRepository,
        transactions: any TransactionRunner,
        fileLock: XMPFileLock,
        relocate: Relocate? = nil,
        captureMetadata: @escaping CaptureMetadataReader = { _ in nil }
    ) {
        self.photoRepo = photoRepo
        self.transactions = transactions
        self.fileLock = fileLock
        self.relocate = relocate
        self.captureMetadata = captureMetadata
    }

    // MARK: - 模板校验（纯函数，可测）

    /// 已知 token（不含花括号）；{seq:N} 单独按宽度校验。
    public static let knownTokens: Set<String> = [
        "yyyy", "MM", "dd", "HH", "mm", "ss", "orig", "ext", "camera", "seq",
    ]

    /// 模板里无法识别的 token（去重保序）；空数组 = 可执行。未闭合的 `{` 也计入。
    public static func invalidTokens(in template: String) -> [String] {
        var issues: [String] = []
        var index = template.startIndex
        while index < template.endIndex {
            guard let open = template[index...].firstIndex(of: "{") else { break }
            guard let close = template[open...].firstIndex(of: "}") else {
                let rest = String(template[open...])
                if !issues.contains(rest) { issues.append(rest) }
                break
            }
            let token = String(template[open...close])
            let body = String(template[template.index(after: open)..<close])
            let valid: Bool
            if body.hasPrefix("seq:") {
                let width = body.dropFirst(4)
                valid = !width.isEmpty && width.allSatisfy(\.isNumber)
                    && Int(width) != nil && width.count <= 3
            } else {
                valid = knownTokens.contains(body)
            }
            if !valid, !issues.contains(token) { issues.append(token) }
            index = template.index(after: close)
        }
        return issues
    }

    /// 重命名模板的路径安全：不允许目录分隔符/冒号（改名不是移动）。
    ///
    /// 冒号只检查 token 之外：{seq:3} 的冒号是 token 语法，不是路径分隔符。
    public static func isPathSafeTemplate(_ template: String) -> Bool {
        var inToken = false
        for character in template {
            switch character {
            case "{":
                inToken = true
            case "}":
                inToken = false
            case "/", "\\":
                return false
            case ":":
                if !inToken { return false }
            default:
                continue
            }
        }
        return true
    }

    // MARK: - 预览（只读）

    public func previewRename(_ input: PhotoRenamePreviewInput) async throws -> PhotoRenamePreview {
        let plan = try await renamePlan(input)
        return PhotoRenamePreview(
            sessionId: input.sessionId,
            items: plan.items.map(\.preview),
            invalidTokens: plan.invalidTokens,
            conflicts: plan.items.filter { $0.conflict != .none }.count,
            renameable: plan.items.filter { $0.conflict == .none }.count)
    }

    // MARK: - 重命名（写盘 + 改库）

    public func renamePhotos(_ input: PhotoRenameInput) async throws -> PhotoRenameResult {
        guard !input.photoIds.isEmpty else { return PhotoRenameResult() }
        try validateBatch(count: input.photoIds.count)
        let plan = try await renamePlan(PhotoRenamePreviewInput(
            sessionId: input.sessionId, photoIds: input.photoIds, template: input.template))
        guard plan.invalidTokens.isEmpty else {
            throw GatherError.invalidParameter(
                field: "template",
                reason: "unknown rename token(s): \(plan.invalidTokens.joined(separator: ", "))")
        }
        var report = PhotoRenameResult()
        var transfers: [PlannedTransfer] = []
        for item in plan.items {
            switch item.conflict {
            case .notInSession, .missingSource, .invalidToken:
                report.failed.append(item.failure(message: item.conflict.rawValue))
            case .duplicateTarget:
                report.failed.append(item.failure(
                    message: "同批照片渲染到同一个目标路径，拒绝覆盖：\(item.newPath)"))
            case .targetExists:
                switch input.conflictPolicy {
                case .skip:
                    report.skipped += 1
                case .coexist:
                    transfers.append(item.transfer(target: Self.coexistingPath(target: item.newPath)))
                case .replace:
                    transfers.append(item.transfer(target: item.newPath, replace: true))
                }
            case .none:
                if Self.normalized(item.newPath) == Self.normalized(item.oldPath) {
                    report.skipped += 1
                } else {
                    transfers.append(item.transfer(target: item.newPath))
                }
            }
        }
        for outcome in try await execute(transfers) {
            report.renamed += outcome.renamed
            report.failed.append(contentsOf: outcome.failed)
            for (photoId, path) in outcome.newPaths { report.newPaths[photoId] = path }
        }
        return report
    }

    // MARK: - 移动（写盘 + 改库）

    public func movePhotos(_ input: PhotoMoveInput) async throws -> PhotoMoveResult {
        guard !input.photoIds.isEmpty else { return PhotoMoveResult() }
        try validateBatch(count: input.photoIds.count)
        let destination = try Self.validatedDestination(input.destinationRoot)
        let resolved = try resolvedPhotos(input.photoIds, sessionId: input.sessionId)
        var report = PhotoMoveResult()
        report.failed.append(contentsOf: resolved.failures)
        var transfers: [PlannedTransfer] = []
        var plannedTargets = Set<String>()
        for row in resolved.rows {
            let oldPath = row.oldPath
            guard FileManager.default.fileExists(atPath: oldPath) else {
                report.failed.append(PhotoFileOpFailure(
                    photoId: row.photoId, path: oldPath, message: "源文件不存在"))
                continue
            }
            let filename = (oldPath as NSString).lastPathComponent
            var target = (destination as NSString).appendingPathComponent(filename)
            if Self.normalized(target) == Self.normalized(oldPath) {
                report.skipped += 1
                continue
            }
            // 同批内部撞名（不同源目录的同名文件）一律失败，不看策略：
            // 同批两条照片不能互相覆盖（replace 只针对"磁盘上既有的其它文件"）。
            if plannedTargets.contains(Self.normalized(target)) {
                report.failed.append(PhotoFileOpFailure(
                    photoId: row.photoId, path: oldPath,
                    message: "同批照片的目标文件名相同，拒绝互相覆盖：\(target)"))
                continue
            }
            let collides = FileManager.default.fileExists(atPath: target)
            if collides {
                switch input.conflictPolicy {
                case .skip:
                    report.skipped += 1
                    continue
                case .coexist:
                    target = Self.coexistingPath(target: target, alsoTaken: plannedTargets)
                case .replace:
                    break
                }
            }
            plannedTargets.insert(Self.normalized(target))
            transfers.append(PlannedTransfer(
                photoId: row.photoId, sourcePath: oldPath, targetPath: target,
                replaceExisting: collides && input.conflictPolicy == .replace))
        }
        for outcome in try await execute(transfers) {
            report.moved += outcome.renamed
            report.failed.append(contentsOf: outcome.failed)
            for (photoId, path) in outcome.newPaths { report.newPaths[photoId] = path }
        }
        return report
    }

    // MARK: - 规划

    private struct ResolvedPhoto {
        let photoId: String
        let oldPath: String
    }

    private struct ResolvedPhotos {
        let rows: [ResolvedPhoto]
        let failures: [PhotoFileOpFailure]
    }

    private struct RenamePlanItem {
        let photoId: String
        let oldPath: String
        let oldFilename: String
        var newPath: String
        var newFilename: String
        var conflict: PhotoRenameConflict
        var sidecarPath: String?
        var newSidecarPath: String?

        var preview: PhotoRenamePreviewItem {
            PhotoRenamePreviewItem(
                photoId: photoId, oldPath: oldPath, oldFilename: oldFilename,
                newPath: newPath, newFilename: newFilename, conflict: conflict,
                sidecarPath: sidecarPath, newSidecarPath: newSidecarPath)
        }

        func failure(message: String) -> PhotoFileOpFailure {
            PhotoFileOpFailure(photoId: photoId, path: oldPath, message: message)
        }

        func transfer(target: String, replace: Bool = false) -> PlannedTransfer {
            PlannedTransfer(photoId: photoId, sourcePath: oldPath, targetPath: target, replaceExisting: replace)
        }
    }

    private struct RenamePlan {
        let items: [RenamePlanItem]
        let invalidTokens: [String]
    }

    private func renamePlan(_ input: PhotoRenamePreviewInput) async throws -> RenamePlan {
        let template = input.template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !template.isEmpty else {
            throw GatherError.invalidParameter(field: "template", reason: "rename template is empty")
        }
        let tokens = Self.invalidTokens(in: template)
        guard Self.isPathSafeTemplate(template) else {
            return RenamePlan(items: [], invalidTokens: tokens + ["<路径分隔符>"])
        }
        let resolved = try resolvedPhotos(input.photoIds, sessionId: input.sessionId)
        let batchSources = Set(resolved.rows.map { Self.normalized($0.oldPath) })
        var items: [RenamePlanItem] = []
        for (index, row) in resolved.rows.enumerated() {
            let filename = (row.oldPath as NSString).lastPathComponent
            var item = RenamePlanItem(
                photoId: row.photoId, oldPath: row.oldPath, oldFilename: filename,
                newPath: "", newFilename: "", conflict: .none,
                sidecarPath: nil, newSidecarPath: nil)
            let metadata = await captureMetadata(row.oldPath)
            let date = metadata?.date ?? Self.fileModificationDate(row.oldPath) ?? Date()
            var rendered = IngestRenameTemplate.expand(
                template, originalName: filename, date: date,
                sequence: index + 1, cameraModel: metadata?.cameraModel)
            rendered = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
            let originalExt = (filename as NSString).pathExtension
            let renderedExt = (rendered as NSString).pathExtension
            if renderedExt.isEmpty {
                if !originalExt.isEmpty { rendered += "." + originalExt }
            } else if renderedExt.caseInsensitiveCompare(originalExt) != .orderedSame {
                item.conflict = .invalidToken
            }
            let directory = (row.oldPath as NSString).deletingLastPathComponent
            let target = (directory as NSString).appendingPathComponent(rendered)
            item.newPath = target
            item.newFilename = rendered
            let sourceExists = FileManager.default.fileExists(atPath: row.oldPath)
            if !sourceExists {
                item.conflict = .missingSource
            } else if item.conflict == .none {
                if rendered.isEmpty || rendered == "." || rendered == ".."
                    || rendered.utf8.count > 255 || rendered.contains("/") {
                    item.conflict = .invalidToken
                } else if FileManager.default.fileExists(atPath: target),
                          !batchSources.contains(Self.normalized(target)) {
                    item.conflict = .targetExists
                }
            }
            let sidecar = TSPath.xmpSidecarPath(row.oldPath)
            if FileManager.default.fileExists(atPath: sidecar) {
                item.sidecarPath = sidecar
                item.newSidecarPath = TSPath.xmpSidecarPath(target)
            }
            items.append(item)
        }
        // 同批撞目标：两条都记 duplicateTarget（模板缺 {seq}/{orig} 之类的区分项）。
        var owners: [String: [Int]] = [:]
        for (index, item) in items.enumerated() where !item.newPath.isEmpty {
            owners[Self.normalized(item.newPath), default: []].append(index)
        }
        for (_, indices) in owners where indices.count > 1 {
            for index in indices where items[index].conflict == .none || items[index].conflict == .targetExists {
                items[index].conflict = .duplicateTarget
            }
        }
        if !tokens.isEmpty {
            for index in items.indices { items[index].conflict = .invalidToken }
        }
        for failure in resolved.failures {
            items.append(RenamePlanItem(
                photoId: failure.photoId, oldPath: failure.path, oldFilename: "",
                newPath: "", newFilename: "", conflict: .notInSession,
                sidecarPath: nil, newSidecarPath: nil))
        }
        return RenamePlan(items: items, invalidTokens: tokens)
    }

    /// 输入 photoIds → 库内行（保序）。缺行/跨会话：失败项，不猜路径。
    private func resolvedPhotos(
        _ photoIds: [String], sessionId: String
    ) throws -> ResolvedPhotos {
        let unique = Self.unique(photoIds)
        guard !unique.isEmpty else { return ResolvedPhotos(rows: [], failures: []) }
        let rows = try photoRepo.getLookupByIds(unique)
        var byID: [String: PhotoLookupRow] = [:]
        for row in rows { byID[row.id] = row }
        var resolved: [ResolvedPhoto] = []
        var failures: [PhotoFileOpFailure] = []
        for photoId in unique {
            guard let row = byID[photoId] else {
                failures.append(PhotoFileOpFailure(
                    photoId: photoId, path: "", message: "照片不在库内"))
                continue
            }
            guard row.sessionId == sessionId else {
                failures.append(PhotoFileOpFailure(
                    photoId: photoId, path: row.filepath, message: "照片不属于该工作区"))
                continue
            }
            guard (row.filepath as NSString).isAbsolutePath else {
                failures.append(PhotoFileOpFailure(
                    photoId: photoId, path: row.filepath, message: "登记路径不是绝对路径"))
                continue
            }
            resolved.append(ResolvedPhoto(photoId: photoId, oldPath: row.filepath))
        }
        return ResolvedPhotos(rows: resolved, failures: failures)
    }

    // MARK: - 执行（按 sidecar 组提交）

    private struct PlannedTransfer {
        let photoId: String
        let sourcePath: String
        let targetPath: String
        let replaceExisting: Bool
        var sidecarAction: SidecarAction = .none
        var sharesSidecar: Bool { sidecarAction != .move }
    }

    private enum SidecarAction: Equatable {
        case none
        /// 移动 sidecar（组内最后一个消费旧 xmp 的成员；DB 走 relocate 语义）。
        case move
        /// 复制 sidecar（还有兄弟/其它成员消费旧 xmp；DB 走 copy binding 语义）。
        case copy
    }

    private struct GroupOutcome {
        var renamed = 0
        var failed: [PhotoFileOpFailure] = []
        var newPaths: [String: String] = [:]
    }

    /// 同一批先取得源与目标的照片、侧车锁，再读目录。每个目录只枚举一次。
    private func execute(_ transfers: [PlannedTransfer]) async throws -> [GroupOutcome] {
        guard !transfers.isEmpty else { return [] }
        let paths = transfers.flatMap { [$0.sourcePath, $0.targetPath] }
        return try await fileLock.run(paths: paths + paths.map(TSPath.xmpSidecarPath)) {
            let files = try PhotoCompanions(paths: paths)
            let groups = Dictionary(grouping: transfers) { TSPath.xmpSidecarPath($0.sourcePath) }
            // 两个不同目录的同名文件即使扩展名不同，也不能在目标目录意外共享元数据。
            var owners: [String: Set<String>] = [:]
            for transfer in transfers {
                let target = XMPBackupNaming.fold(TSPath.xmpSidecarPath(transfer.targetPath))
                owners[target, default: []].insert(TSPath.xmpSidecarPath(transfer.sourcePath))
            }
            let conflicts = Set(owners.values.filter { $0.count > 1 }.flatMap { $0 })
            var visited = Set<String>()
            var results: [GroupOutcome] = []
            for transfer in transfers {
                let key = TSPath.xmpSidecarPath(transfer.sourcePath)
                guard visited.insert(key).inserted, var group = groups[key] else { continue }
                if conflicts.contains(key) {
                    results.append(GroupOutcome(failed: group.map {
                        PhotoFileOpFailure(photoId: $0.photoId, path: $0.sourcePath,
                                           message: "不同来源的照片共用同一目标侧车，拒绝合并")
                    }))
                    continue
                }
                let sources = Set(group.map(\.sourcePath))
                let shared = files.hasSibling(of: transfer.sourcePath, excluding: sources)
                // 留下兄弟时只有复制权。全组移出时，先复制分流的目标，最后移动原件和备份。
                guard let last = group.last else { continue }
                let lastTarget = TSPath.xmpSidecarPath(last.targetPath)
                var claimed = Set<String>()
                for i in group.indices {
                    let dest = TSPath.xmpSidecarPath(group[i].targetPath)
                    if claimed.insert(dest).inserted {
                        group[i].sidecarAction = !shared && dest == lastTarget ? .move : .copy
                    }
                }
                results.append(apply(group: group, files: files))
            }
            return results
        }
    }

    private func apply(group: [PlannedTransfer], files: PhotoCompanions) -> GroupOutcome {
        var outcome = GroupOutcome()
        guard !group.isEmpty else { return outcome }
        var actions: [PhotoFileAction] = []
        var replacedBackups: [(backup: String, target: String)] = []
        do {
            let targets = Set(group.map(\.targetPath))
            for transfer in group {
                let destinationXMP = TSPath.xmpSidecarPath(transfer.targetPath)
                if transfer.sidecarAction != .none {
                    let hasTarget = files.sidecar(for: transfer.targetPath) != nil
                        || FileManager.default.fileExists(atPath: destinationXMP)
                    let wouldReplaceShared = files.hasSibling(of: transfer.targetPath, excluding: targets)
                    guard (!hasTarget || transfer.replaceExisting) && !wouldReplaceShared else {
                        throw GatherError.invalidParameter(
                            field: "target", reason: "目标已有同名照片或侧车，无法安全合并：\(destinationXMP)")
                    }
                }
                let directory = (transfer.sourcePath as NSString).deletingLastPathComponent
                let temp = (directory as NSString).appendingPathComponent(
                    ".gather-renaming-\(newUUIDString())")
                try FileManager.default.moveItem(atPath: transfer.sourcePath, toPath: temp)
                let moveIndex = actions.count
                actions.append(PhotoFileAction(
                    source: transfer.sourcePath, target: temp, isCopy: false))
                if transfer.replaceExisting,
                   FileManager.default.fileExists(atPath: transfer.targetPath) {
                    let backup = transfer.targetPath + ".gather-replaced-\(newUUIDString())"
                    try FileManager.default.moveItem(atPath: transfer.targetPath, toPath: backup)
                    replacedBackups.append((backup: backup, target: transfer.targetPath))
                    // 被替换目标的 sidecar 也要一起备份：否则随后的 sidecar 移动会
                    // 直接撞上既有文件（moveItem 抛错）或覆盖掉它（用户旧元数据）。
                    if transfer.sidecarAction != .none,
                       let targetSidecar = files.sidecar(for: transfer.targetPath) {
                        let sidecarBackup = targetSidecar + ".gather-replaced-\(newUUIDString())"
                        try FileManager.default.moveItem(
                            atPath: targetSidecar, toPath: sidecarBackup)
                        replacedBackups.append((backup: sidecarBackup, target: targetSidecar))
                    }
                }
                try FileManager.default.moveItem(atPath: temp, toPath: transfer.targetPath)
                actions[moveIndex] = PhotoFileAction(
                    source: transfer.sourcePath, target: transfer.targetPath, isCopy: false)
                if transfer.sidecarAction != .none,
                   let sidecar = files.sidecar(for: transfer.sourcePath) {
                    let copy = transfer.sidecarAction == .copy
                    if copy {
                        try FileManager.default.copyItem(atPath: sidecar, toPath: destinationXMP)
                    } else {
                        try FileManager.default.moveItem(atPath: sidecar, toPath: destinationXMP)
                    }
                    actions.append(PhotoFileAction(source: sidecar, target: destinationXMP, isCopy: copy))
                }
                try files.moveBackups(
                    from: transfer.sourcePath, to: transfer.targetPath,
                    moveSidecar: !transfer.sharesSidecar, manager: .default, actions: &actions)
            }
            // 同组数据库变更只提交一次。文件 IO 全部在事务外，失败时无需反向改写已提交行。
            try transactions.transaction {
                for transfer in group {
                    if let relocate {
                        try relocate(transfer.photoId, transfer.sourcePath,
                                     transfer.targetPath, transfer.sharesSidecar)
                    } else {
                        try photoRepo.updateFilepath(
                            photoId: transfer.photoId, filepath: transfer.targetPath)
                    }
                }
            }
            for transfer in group {
                outcome.renamed += 1
                outcome.newPaths[transfer.photoId] = transfer.targetPath
            }
            for entry in replacedBackups where FileManager.default.fileExists(atPath: entry.backup) {
                do { try FileManager.default.removeItem(atPath: entry.backup) } catch {
                    GatherLogger.log(
                        "file ops: remove replaced backup failed: \(error)", level: .warn)
                }
            }
        } catch {
            var rollbackErrors: [String] = []
            // 1) 先撤文件（后进先出）
            for action in actions.reversed() {
                guard FileManager.default.fileExists(atPath: action.target) else { continue }
                do {
                    if action.isCopy {
                        try FileManager.default.removeItem(atPath: action.target)
                    } else {
                        try FileManager.default.moveItem(atPath: action.target, toPath: action.source)
                    }
                } catch {
                    rollbackErrors.append("\(action.target) → \(action.source): \(error)")
                }
            }
            // 2) 再恢复被替换的既有文件
            for entry in replacedBackups.reversed()
            where FileManager.default.fileExists(atPath: entry.backup) {
                do {
                    try FileManager.default.moveItem(atPath: entry.backup, toPath: entry.target)
                } catch {
                    rollbackErrors.append("\(entry.backup) → \(entry.target): \(error)")
                }
            }
            var message = String(describing: error)
            if !rollbackErrors.isEmpty {
                message += "；回滚失败（需人工恢复）：" + rollbackErrors.joined(separator: " | ")
            }
            outcome.failed = group.map {
                PhotoFileOpFailure(
                    photoId: $0.photoId, path: $0.sourcePath, message: message)
            }
        }
        return outcome
    }

    // MARK: - 路径与校验工具

    private func validateBatch(count: Int) throws {
        guard count <= Self.maxItems else {
            throw GatherError.invalidParameter(
                field: "photoIds",
                reason: "too many photos in one batch (\(count) > \(Self.maxItems))")
        }
    }

    /// 移动目标目录校验：绝对路径、标准化后存在、非禁根。
    static func validatedDestination(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, (trimmed as NSString).isAbsolutePath else {
            throw GatherError.invalidParameter(
                field: "destinationRoot", reason: "a non-empty absolute destination is required")
        }
        let normalized = (trimmed as NSString).standardizingPath
        guard !ScanPath.isForbiddenRoot(normalized) else {
            throw GatherError.invalidParameter(
                field: "destinationRoot", reason: "forbidden destination root: \(normalized)")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw GatherError.invalidParameter(
                field: "destinationRoot", reason: "destination is not an existing directory")
        }
        return normalized
    }

    /// 撞名共存：`name-2.ext` / `name-3.ext`（同 RejectedMover 口径）。
    static func coexistingPath(
        target: String, alsoTaken: Set<String> = []
    ) -> String {
        let directory = (target as NSString).deletingLastPathComponent
        let filename = (target as NSString).lastPathComponent
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var index = 2
        while true {
            let candidateName = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            let candidate = (directory as NSString).appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: candidate),
               !FileManager.default.fileExists(atPath: TSPath.xmpSidecarPath(candidate)),
               !alsoTaken.contains(normalized(candidate)) {
                return candidate
            }
            index += 1
            if index > 10_000 { return candidate }
        }
    }

    /// 渲染日期回退：EXIF 读不到时用文件修改时间（比"现在"更接近拍摄时刻）。
    static func fileModificationDate(_ path: String) -> Date? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            return attributes[.modificationDate] as? Date
        } catch {
            return nil
        }
    }

    static func normalized(_ path: String) -> String {
        TSPath.normalize(path)
    }

    static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for value in values where !value.isEmpty && seen.insert(value).inserted {
            out.append(value)
        }
        return out
    }
}
