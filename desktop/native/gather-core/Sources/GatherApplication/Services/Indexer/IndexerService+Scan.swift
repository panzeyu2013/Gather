// desktop/native/gather-core/Sources/GatherApplication/Services/Indexer/IndexerService+Scan.swift
// P1-4 收口：IndexerService 按角色拆分（纯移动——方法体/错误/事务边界/顺序逐字未改）。
// 角色：全量/增量扫描（目录遍历 + 有界通道 + 批处理入库 + 缺失对账 + index_seq）
// 与 walk 事件通道（BoundedChannel 等价物）。
import Foundation
import GatherAnalysis
import GatherPersistence
import GatherProtocol
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

extension IndexerService {

    // ─────────────────────────── 扫描 ───────────────────────────

    /// TS: scanSession —— 全量/增量扫描 + 索引入库 + 缺失对账 + index_seq 游标。
    /// requestedPaths=nil 时走目录遍历（fullScan）；非 nil 时只处理候选路径。
    /// 由 metadata.scan workflow（WorkflowRegistry）直接调用。
    public func scanSession(
        sessionId: String,
        requestedPaths: [String]? = nil,
        context: JobRunContext? = nil
    ) async throws -> IndexScanResult {
        try await scanSession(
            sessionId: sessionId, scope: requestedPaths.map(MetadataScanScope.paths) ?? .directory,
            context: context).result
    }

    /// A complete explicit scan returns coverage for the metadata stage.
    /// Nil retains the session-wide refresh for a full or incomplete scan.
    func scanSession(
        sessionId: String,
        scope: MetadataScanScope,
        context: JobRunContext?
    ) async throws -> (result: IndexScanResult, coverage: IndexMetadataCoverage?) {
        let session = try self.sessionRepo.get(id: sessionId)
        guard let session else { throw IndexerServiceError.sessionNotFound }
        let photos = try self.photoRepo.getBySessionProjection(sessionId: sessionId)
        let requestedPaths: [String]?
        switch scope {
        case .directory:
            requestedPaths = nil
        case .paths(let paths):
            requestedPaths = paths
        case .workspace:
            requestedPaths = session.sourcePath.isEmpty ? photos.map(\.filepath) : nil
        }
        // 扫描范围由调用方显式指定：
        //   requestedPaths == nil → 目录作用域：以 session.source_path 为根递归全树。
        //   requestedPaths != nil → 显式集合作用域：只处理给定路径（目录条目在其
        //                           自身范围内递归展开），绝不回退/扩张到 source_path。
        // 目录作用域要求 source_path 是「用户显式选择的目录」；历史实现会用所选
        // 文件的公共父目录充当 source_path，于是选 3 张照片等于递归扫描整个目录树，
        // 最坏可上溯到主目录。此处对不可接受的根显式失败，而不是照扫不误。
        if requestedPaths == nil {
            guard !session.sourcePath.isEmpty else { throw IndexerServiceError.noSourcePath }
            guard !ScanPath.isForbiddenRoot(session.sourcePath) else {
                throw IndexerServiceError.sourceRootForbidden
            }
        }
        // 缓存清扫会 DELETE 命中的 photos（级联删决策/人脸）。缓存目录若被配置成
        // 会话目录或其祖先，绝不能执行清扫——否则一次扫描就清空整个会话的裁片数据。
        let sessionRoot = session.sourcePath.isEmpty
            ? nil : ScanPath.canonical(session.sourcePath)
        // 只豁免会话根下的 _rejects；用户自己的 2024/_rejects 目录仍正常扫描。
        let rejectsRoot = sessionRoot.map { $0 + "/" + RejectedMover.folderName }
        let excludedRoots = managedCacheRoots().filter { cacheRoot in
            // source_path 为空（单文件/跨目录导入）时无法证明缓存根与会话照片
            // 不相交：宁可不清扫，也绝不能 DELETE 库行。
            guard let sessionRoot else { return false }
            let overlaps = Self.isWithinCanonicalPath(sessionRoot, root: cacheRoot)
            if overlaps {
                GatherLogger.log(
                    "metadata.scan: ignore unsafe cache root \(cacheRoot) (contains session root)",
                    level: .warn)
            }
            return !overlaps
        }
        /// 按归一化路径归约：首见者胜（getBySessionProjection 按 rowid 升序返回，
        /// 首见者即最早导入的行，与迁移的「保留 rowid 最小者」一致）；重复键单独
        /// 收集、随后显式上报。绝不会像旧实现那样用
        /// Dictionary(uniqueKeysWithValues:) 在脏数据上 trap。
        func reduceByNormalizedPath(_ photos: [(photo: PhotoProjectionRow, path: String)]) -> (
            byPath: [String: Int], duplicates: Set<String>
        ) {
            var byPath: [String: Int] = [:]
            byPath.reserveCapacity(photos.count)
            var duplicates: Set<String> = []
            for (index, row) in photos.enumerated() {
                guard let first = byPath.updateValue(index, forKey: row.path) else { continue }
                byPath[row.path] = first
                duplicates.insert(row.path)
            }
            return (byPath, duplicates)
        }

        var existing = photos.map { (photo: $0, path: ScanPath.canonical($0.filepath)) }
        var (existingByPath, duplicatePathKeys) = reduceByNormalizedPath(existing)
        // 生成缓存目录内的存量照片（缓存清扫）：事务内删除照片行 + 孤儿资产行。
        let generatedCachePhotos: [PhotoProjectionRow] = excludedRoots.isEmpty ? [] :
            existingByPath.values.compactMap { index in
                let row = existing[index]
                return excludedRoots.contains { Self.isWithinCanonicalPath(row.path, root: $0) } ? row.photo : nil
            }
        if !generatedCachePhotos.isEmpty {
            let photoIds = generatedCachePhotos.map(\.id)
            let fileIds = generatedCachePhotos.compactMap(\.assetFileId)
            try self.transactions.transaction {
                // person_photos.photo_id 是 ON DELETE RESTRICT（D-025）：缓存照片若已被
                // 标记身份，直接 DELETE photos 会让整个清扫事务回滚（FOREIGN KEY
                // constraint failed）。生成缓存是派生数据，先显式解除身份桥接再删照片，
                // 遵循 FK 顺序 person_photos → photos（顺序封在 IndexerRepo）。
                // role_bindings 不在此路径：本事务不删 session/face_clusters，用户绑定必须保留。
                try self.indexer.deletePersonPhotoBindings(photoIds: photoIds)
                try self.indexer.deletePhotos(photoIds: photoIds)
                try self.indexer.pruneSessionAssets(sessionId: sessionId)
                try self.indexer.pruneOrphanAssets(fileIds: fileIds)
            }
            let removedIds = Set(photoIds)
            existing.removeAll { removedIds.contains($0.photo.id) }
            (existingByPath, duplicatePathKeys) = reduceByNormalizedPath(existing)
        }
        func indexedFileStats(assetFileIds: Set<String>? = nil) throws -> [String: AssetFileStatRow] {
            let rows = try assetFileIds.map {
                try self.indexer.fileStats(sessionId: sessionId, assetFileIds: $0)
            } ?? self.indexer.fileStats(sessionId: sessionId)
            return Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        }

        var discoveredSet = Set<String>()
        var relinkedPhotoIds = Set<String>()
        var failed: [String] = []
        // 归一化后仍重复的路径是库层面的不一致（迁移每次启动都会收敛，此处是
        // 运行期兜底）：不崩、不静默——首见者参与扫描，重复键作为失败项上报。
        if !duplicatePathKeys.isEmpty {
            let sample = duplicatePathKeys.sorted().prefix(3).joined(separator: ", ")
            GatherLogger.log(
                "Indexer found \(duplicatePathKeys.count) duplicate normalized photo path(s) in session \(sessionId); keeping the earliest row: \(sample)",
                level: .warn
            )
            failed.append(contentsOf: duplicatePathKeys.sorted())
        }
        var discovered = 0
        var added = 0
        var skipped = 0
        // Wave5（F4）：不支持格式不再无声消失——按扩展名分组累积，扫描结束记一条
        // 汇总日志（IndexScanResult 的 DTO 不在本任务写作用域内，先不做字段扩展）。
        let unsupportedTally = UnsupportedFormatTally()
        // 内容变化的存量照片计数（连同 added/relinked/missing 驱动 index_seq）。
        var updatedExistingPhotos = 0
        // 提前声明：扫描中途取消/出错时 catch 路径需要判断是否发生过变更
        // （此时尚未做对账，保持空）。
        var missing: [PhotoProjectionRow] = []

        /// TS: scanBatch —— 一批文件的 stat/尺寸/checksum（并发 4）+ 单事务提交。
        let scanBatch: ([ScanFile], [String: AssetFileStatRow]) async throws -> Void = { files, fileStats in
            // batchAsync 的 worker 子任务（@Sendable）只读下面的快照；它们在本
            // 批次入口冻结为局部 let（构造后已无写者），避免并发闭包捕获 var。
            let existingByPathSnapshot = existingByPath
            let existingSnapshot = existing
            try context?.throwIfCancelled()
            // 懒校验模式：新/变文件只记尺寸，checksum 交给后台 checksum.backfill。
            // 方言保持原样（!= "false"，不是 == "1"）：存量库里的 "0"/"true"/"false"
            // 都会走这条判断，归一化属于独立决策（会翻存量语义），本轮不动。
            let lazyChecksum = self.settings.string(.lazyChecksum).lowercased() != "false"
            let results = try await batchAsync(files, concurrency: Self.scanBatchConcurrency) { file -> BatchOutcome in
                let filepath = file.path
                let normalized = file.normalized
                // stat 先行：目录列举与 stat 之间消失的文件不得进入 discoveredSet，
                // 否则末段永远不会把它对账为 missing（ghost photo）。
                let source: FileStat
                do {
                    source = try self.stat(filepath)
                } catch {
                    return BatchOutcome(normalized: normalized, item: .missing)
                }
                guard let photoIndex = existingByPathSnapshot[normalized] else {
                    do {
                        let dimensions = try self.getDimensions(filepath)
                        let checksum = lazyChecksum ? "" : try self.fileHasher(filepath)
                        return BatchOutcome(normalized: normalized, item: .new(
                            filepath: filepath, width: dimensions.width, height: dimensions.height,
                            checksum: checksum, fileSize: source.size, fileMtimeMs: source.mtimeMs,
                            fileIdentity: String(source.ino)
                        ))
                    } catch {
                        return BatchOutcome(normalized: normalized, item: .failed(filepath: filepath))
                    }
                }
                let photo = existingSnapshot[photoIndex].photo
                let indexed = photo.assetFileId.flatMap { fileStats[$0] }
                // 仅当基线证明文件确实变化才算 content-changed：无 asset_files
                // 行时用照片自身的索引 stat（checksum_file_size/mtime）作基线，
                // 否则每次重扫都 bump index_seq（TS 注释原话）。
                let contentChanged: Bool
                if let indexed {
                    contentChanged = indexed.fileSize != source.size
                        || abs(indexed.fileMtimeMs - source.mtimeMs) >= 1
                } else {
                    contentChanged = !(photo.checksumFileSize > 0
                        && Int64(photo.checksumFileSize) == source.size
                        && abs(photo.checksumFileMtimeMs - source.mtimeMs) < 1)
                }
                if !contentChanged && photo.status != "missing" && !(indexed?.checksum.isEmpty ?? true) {
                    return BatchOutcome(normalized: normalized, item: .unchanged)
                }
                do {
                    let dimensions = try self.getDimensions(filepath)
                    let needsChecksum = contentChanged || (indexed?.checksum.isEmpty ?? true)
                    let checksum: String
                    if needsChecksum {
                        checksum = lazyChecksum ? "" : try self.fileHasher(filepath)
                    } else {
                        checksum = indexed!.checksum
                    }
                    // 懒模式 + 未变化 + 快照 checksum 为空：不得清掉并发 backfill
                    // 刚写入的哈希（TS preserveChecksum 语义）。
                    let preserveChecksum = lazyChecksum && !contentChanged
                        && (indexed == nil || indexed!.checksum.isEmpty)
                    return BatchOutcome(normalized: normalized, item: .existing(
                        photoId: photo.id, assetFileId: photo.assetFileId,
                        width: dimensions.width, height: dimensions.height,
                        contentChanged: contentChanged, fileSize: source.size,
                        fileMtimeMs: source.mtimeMs, checksum: checksum,
                        preserveChecksum: preserveChecksum,
                        volumeId: "dev:\(source.dev)", fileIdentity: String(source.ino)
                    ))
                } catch {
                    return BatchOutcome(normalized: normalized, item: .failed(filepath: filepath))
                }
            }

            var newEntries: [NewEntry] = []
            // 本批路径/内容变化的照片：会话级失效（簇删除、导航组剪枝）每批一次。
            var batchAffectedPhotoIds = Set<String>()
            // 全部写在一个事务内（曾为每文件一事务 ≈ 每批 32 次 fsync）。
            try self.transactions.transaction {
                for outcome in results {
                    switch outcome.item {
                    case .missing:
                        // 不进入 discoveredSet：由末段对账为 missing。
                        break
                    case .failed(let filepath):
                        discoveredSet.insert(outcome.normalized)
                        failed.append(filepath)
                    case .unchanged:
                        discoveredSet.insert(outcome.normalized)
                        skipped += 1
                    case .new(let filepath, let width, let height, let checksum, let fileSize, let fileMtimeMs, let fileIdentity):
                        discoveredSet.insert(outcome.normalized)
                        let relocated: RelinkMovedFileResult?
                        do {
                            relocated = try self.assetRepo.relinkMovedFile(
                                newPath: filepath, checksum: checksum, fileSize: fileSize,
                                fileMtimeMs: fileMtimeMs, fileIdentity: fileIdentity
                            )
                        } catch {
                            // 单文件可恢复失败（XMP 写入中、sidecar 冲突等守卫）
                            // 不整批回滚；真实数据库错误才中止批事务。
                            if error is DBError { throw error }
                            failed.append(filepath)
                            continue
                        }
                        if let relocated, !relocated.photoIds.isEmpty {
                            for photoId in relocated.photoIds {
                                batchAffectedPhotoIds.insert(photoId)
                                relinkedPhotoIds.insert(photoId)
                                try self.photoRepo.updateIndexedFile(
                                    photoId: photoId, width: width, height: height, changed: true
                                )
                                try self.photoRepo.updateChecksum(
                                    photoId: photoId, checksum: checksum,
                                    fileSize: Int(fileSize), fileMtimeMs: fileMtimeMs
                                )
                            }
                            skipped += 1
                        } else {
                            newEntries.append(NewEntry(
                                filepath: filepath, width: width, height: height,
                                checksum: checksum, fileSize: fileSize, fileMtimeMs: fileMtimeMs
                            ))
                        }
                    case .existing(let photoId, let assetFileId, let width, let height, let contentChanged,
                                    let fileSize, let fileMtimeMs, let checksum, let preserveChecksum,
                                    let volumeId, let fileIdentity):
                        discoveredSet.insert(outcome.normalized)
                        if contentChanged {
                            updatedExistingPhotos += 1
                        }
                        try self.photoRepo.updateIndexedFile(
                            photoId: photoId, width: width, height: height, changed: contentChanged
                        )
                        // 懒模式 + 未变化 + 空快照 checksum：保留照片行已有值。
                        if !preserveChecksum {
                            try self.photoRepo.updateChecksum(
                                photoId: photoId, checksum: checksum,
                                fileSize: Int(fileSize), fileMtimeMs: fileMtimeMs
                            )
                        }
                        if let assetFileId {
                            let timestamp = nowISOString()
                            try self.indexer.updateAssetFile(
                                assetFileId: assetFileId,
                                volumeId: volumeId,
                                fileIdentity: fileIdentity,
                                fileSize: fileSize,
                                fileMtimeMs: fileMtimeMs,
                                checksum: checksum,
                                preserveChecksum: preserveChecksum,
                                timestamp: timestamp
                            )
                            if contentChanged {
                                for photoId in try self.indexer.photoIds(assetFileId: assetFileId) {
                                    batchAffectedPhotoIds.insert(photoId)
                                }
                                // 文件级清扫：先前照片删除留下的孤儿 analysis 行。
                                try self.indexer.deleteAssetAnalysis(assetFileId: assetFileId)
                                try self.indexer.updatePhotos(
                                    assetFileId: assetFileId,
                                    checksum: checksum,
                                    fileSize: fileSize,
                                    fileMtimeMs: fileMtimeMs,
                                    width: width,
                                    height: height,
                                    timestamp: timestamp
                                )
                            }
                        }
                    }
                }
            }
            // 批提交成功后做一次失效（提交失败则回滚，analysis 输入保持有效）。
            try self.invalidatePathDependentAnalysis(photoIds: Array(batchAffectedPhotoIds))
            if !newEntries.isEmpty {
                let inserted = try self.photoRepo.addPhotos(
                    sessionId: sessionId,
                    filepaths: newEntries.map { PhotoAddInput(filepath: $0.filepath, width: $0.width, height: $0.height) },
                    "index"
                )
                added += inserted.added
                skipped += inserted.skipped
                // addPhotos 返回每个新行的 id：checksum 无需重读整表写入
                // （TS：曾在此 getBySessionProjection，首导入 O(n²)）。
                for (index, entry) in newEntries.enumerated() {
                    guard index < inserted.ids.count, !inserted.ids[index].isEmpty else { continue }
                    try self.photoRepo.updateChecksum(
                        photoId: inserted.ids[index], checksum: entry.checksum,
                        fileSize: Int(entry.fileSize), fileMtimeMs: entry.fileMtimeMs
                    )
                }
                // 只预热本批真正插入的行（跳过 == 无新行，不重复提取 EXIF）。
                let insertedIds = inserted.ids.filter { !$0.isEmpty }
                if !insertedIds.isEmpty {
                    await self.warmMetadata(insertedIds)
                }
            }
        }

        // 扫描 + 终态提交整体受保护：批次提交后发生的取消/错误不得吞掉
        // index_seq bump。index_seq 是分析过期游标（sessions.index_seq vs
        // analysis_runs.index_seq）——批次已提交的新照片对已完成分析
        // （sim/fkw）的可见性完全依赖它推进；任何终态只要发生过真实变更
        // 都必须 bump（TS「任何批次提交后都 bump」语义）。
        do {
            // 本次扫描真正覆盖到的路径（显式集合展开后的并集）：末段用它决定
            // 哪些存量照片需要参与 missing 对账。
            var requestedCoverage = Set<String>()
            var readAllRequestedDirectories = true
            if let requestedPaths {
                // 显式集合作用域：扫描集合 == 调用方给定的路径集合，不因集合里
                // 出现目录而扩张到 source_path 全树。目录条目仅在自身范围内递归
                // 展开（符号链接目录不进入递归，与全树遍历同一规则）；文件条目
                // 按受支持扩展名过滤；缺失/不支持的条目只登记覆盖集，留给末段
                // 对账为 missing / 直接忽略。
                var candidates: [ScanFile] = []
                // 显式集合的入口规则（与 nil 分支同一错误语义）：
                //   ① 每个条目都做禁根校验 —— 混合选择「目录 + 文件」时用户同样
                //      可能把 home 或 / 传进来，绝不允许照递归；
                //   ② 归一化去重；
                //   ③ 祖先胜出：若条目 X 落在另一保留条目 Y 之内，丢弃 X
                //      （Y 的展开已覆盖 X），避免同一子树被扫两遍；
                //   ④ 剩余条目按路径排序，扫描顺序确定。
                var requestedRoots = Set<String>()
                for requested in requestedPaths {
                    let canonical = ScanPath.canonical(requested)
                    guard !ScanPath.isForbiddenRoot(canonical) else {
                        GatherLogger.log(
                            "metadata.scan: forbidden requested root \(canonical)",
                            level: .warn
                        )
                        throw IndexerServiceError.sourceRootForbidden
                    }
                    requestedRoots.insert(canonical)
                }
                let scanRoots = requestedRoots
                    .filter { !Self.hasRequestedAncestor($0, in: requestedRoots) }
                    .map { (depth: $0.split(separator: "/").count, path: $0) }
                    .sorted { ($0.depth, $0.path) < ($1.depth, $1.path) }
                    .map(\.path)
                let redundantRoots = requestedRoots.count - scanRoots.count
                if redundantRoots > 0 {
                    GatherLogger.log(
                        "metadata.scan: \(redundantRoots) requested path(s) already covered by an ancestor entry",
                        level: .warn
                    )
                }
                var queue = scanRoots
                while let filepath = queue.popLast() {
                    guard requestedCoverage.insert(filepath).inserted else { continue }
                    if excludedRoots.contains(where: { Self.isWithinCanonicalPath(filepath, root: $0) }) { continue }
                    if ScanPath.isDirectory(filepath) {
                        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: filepath) else {
                            readAllRequestedDirectories = false
                            continue
                        }
                        for name in entries.sorted() {
                            let full = ScanPath.canonical(filepath + "/" + name)
                            if let rejectsRoot, full == rejectsRoot { continue }
                            queue.append(full)
                        }
                        continue
                    }
                    guard PhotoFileTypes.isSupported(TSPath.extname(filepath)) else {
                        unsupportedTally.record(filepath: filepath)
                        continue
                    }
                    // stat 失败（列举与 stat 之间消失）不得进入 discoveredSet，
                    // 否则末段永远不会把它对账为 missing（ghost photo）。
                    if (try? self.stat(filepath))?.isFile == true {
                        candidates.append(ScanFile(path: filepath, normalized: filepath))
                        discovered += 1
                    }
                }
                if !candidates.isEmpty {
                    let assetFileIds = Set(candidates.compactMap { file in
                        existingByPath[file.normalized].flatMap { existing[$0].photo.assetFileId }
                    })
                    try await scanBatch(candidates, indexedFileStats(assetFileIds: assetFileIds))
                }
            } else {
                let fileStats = try indexedFileStats()
                // 生产者/消费者：walk 经有界通道流式产出，scanBatch 按 32 个一批消费。
                let channel = WalkChannel(capacity: Self.walkChannelCapacity)
                let producer = Task {
                    await Self.traverse(
                        directory: sessionRoot ?? ScanPath.canonical(session.sourcePath),
                        isRoot: true,
                        excludedRoots: excludedRoots,
                        rejectsRoot: rejectsRoot,
                        channel: channel,
                        // Wave5（F4）：并发生产者把"不支持格式"的路径回传统一记账。
                        onUnsupported: { path in unsupportedTally.record(filepath: path) }
                    )
                    channel.close()
                }
                // 消费者提前退出（错误/取消）时解除阻塞中的生产者（TS walk 的
                // finally close 语义）。
                defer { channel.close() }
                var pending: [ScanFile] = []
                var keepGoing = true
                while keepGoing {
                    let event: WalkEvent
                    do {
                        event = try await channel.pull()
                    } catch {
                        await producer.value
                        throw error
                    }
                    switch event {
                    case .done:
                        keepGoing = false
                    case .unreadableDirectory(let directory):
                        failed.append(directory)
                    case .file(let file):
                        try context?.throwIfCancelled()
                        discovered += 1
                        context?.updateProgress(JobProgressUpdate(
                            current: discovered, total: 0, phase: "index.scanning"
                        ))
                        pending.append(file)
                        if pending.count >= Self.scanBatchFiles {
                            try await scanBatch(pending, fileStats)
                            pending.removeAll(keepingCapacity: true)
                        }
                    }
                }
                if !pending.isEmpty { try await scanBatch(pending, fileStats) }
            }

            // 扫描期间可能有并发写者改 photos.filepath（淘汰移出）。existing 快照
            // 是旧路径，若直接 markMissing 会把已移走的行判成 missing 且此后不再
            // 对账（新路径在 _rejects 被排除）。按 id 重读当前路径再判。
            // For a small explicit scope, seek covered rows in import order.
            // A duplicate path may name several rows, so reconcile it from the full snapshot.
            let scopeRows = if requestedPaths != nil, duplicatePathKeys.isEmpty,
                               requestedCoverage.count < existing.count {
                requestedCoverage.lazy
                    .filter { !discoveredSet.contains($0) }
                    .compactMap { existingByPath[$0] }
                    .sorted()
                    .map { existing[$0] }
            } else {
                existing
            }
            var missingCandidates: [(photo: PhotoProjectionRow, normalized: String)] = []
            for (photo, normalized) in scopeRows {
                // 全树扫描覆盖每条存量路径；显式集合只覆盖展开后的并集——
                // 集合外的照片不属于本次扫描范围，不得误标 missing。
                guard requestedPaths == nil || requestedCoverage.contains(normalized),
                      !discoveredSet.contains(normalized), !relinkedPhotoIds.contains(photo.id) else { continue }
                // 淘汰件被移到 _rejects（已在库中改过 filepath）：全树扫描不遍历该目录，
                // 绝不能因此把它们判成 missing/offline。
                let inRejects = rejectsRoot.map {
                    Self.isWithinCanonicalPath(normalized, root: $0)
                } ?? false
                if !inRejects { missingCandidates.append((photo, normalized)) }
            }
            if !missingCandidates.isEmpty {
                var currentPaths: [String: String] = [:]
                if let rows = try? self.photoRepo.getLookupByIds(missingCandidates.map { $0.photo.id }) {
                    for row in rows where row.sessionId == sessionId { currentPaths[row.id] = row.filepath }
                }
                for candidate in missingCandidates {
                    let photo = candidate.photo
                    if let current = currentPaths[photo.id], current != photo.filepath,
                       ScanPath.canonical(current) != candidate.normalized {
                        continue
                    }
                    missing.append(photo)
                }
            }
            try self.photoRepo.markMissing(photoIds: missing.map(\.id))
            _ = try self.assetRepo.backfillSession(sessionId)
            // index_seq 是分析过期游标：仅在真实变更（新增/内容变/重链接/新增缺失）
            // 时 bump；空转扫描不得把分析标脏。
            let committedChanges = added > 0
                || updatedExistingPhotos > 0
                || !relinkedPhotoIds.isEmpty
                || !missing.isEmpty
            var finalCount = 0
            try self.transactions.transaction {
                // P2：侧栏照片数与工作区可见性同口径（归档件不计入）。
                finalCount = try self.photoRepo.countVisibleBySession(sessionId: sessionId)
                try self.sessionRepo.updatePhotoCount(id: sessionId, count: finalCount)
                if committedChanges {
                    _ = try self.sessionRepo.bumpIndexSeq(id: sessionId)
                }
            }
            if finalCount > 0 && session.status == "draft" {
                try self.sessionRepo.updateStatus(id: sessionId, status: "photos_loaded")
            }
            if !missing.isEmpty {
                try self.indexer.markAssetFilesOffline(
                    fileIds: missing.compactMap(\.assetFileId),
                    timestamp: nowISOString()
                )
            }
            // Wave5（F4）：不支持格式汇总（日志可见；DTO 扩展留给后续任务）。
            unsupportedTally.logSummary("metadata.scan")
            context?.updateProgress(JobProgressUpdate(current: discovered, total: discovered, phase: "index.done"))
            let result = IndexScanResult(
                sessionId: sessionId,
                discovered: discovered,
                added: added,
                skipped: skipped,
                missing: missing.count,
                failed: failed
            )
            // Keep an explicit empty selection empty. An incomplete scan or
            // truncated workspace retains the existing session-wide refresh.
            if case .paths(let paths) = scope,
               paths.isEmpty || (session.truncatedImport == 0 && readAllRequestedDirectories && failed.isEmpty) {
                let knownPaths = requestedCoverage.isEmpty ? [:] : Dictionary(
                    existing.lazy.map { ($0.photo.filepath, $0.path) }, uniquingKeysWith: { first, _ in first })
                return (result, IndexMetadataCoverage(paths: requestedCoverage, knownPaths: knownPaths))
            }
            return (result, nil)
        } catch {
            // 取消/失败路径同样推进已提交批次的 index_seq（独立事务，
            // best-effort 不掩盖原错误）：已导入照片对已完成分析可见。
            let committedChanges = added > 0
                || updatedExistingPhotos > 0
                || !relinkedPhotoIds.isEmpty
                || !missing.isEmpty
            if committedChanges {
                try? self.transactions.transaction {
                    _ = try self.sessionRepo.bumpIndexSeq(id: sessionId)
                }
            }
            throw error
        }
    }

    // ─────────────────────────── 遍历 ───────────────────────────

    /// Both arguments have already passed ScanPath.canonical.
    private static func isWithinCanonicalPath(_ path: String, root: String) -> Bool {
        root == "/" || path == root || path.hasPrefix(root + "/")
    }

    /// Roots have already been canonicalized. Walk slash boundaries so a sibling
    /// such as "shoot-2" is independent of "shoot".
    private static func hasRequestedAncestor(_ path: String, in roots: Set<String>) -> Bool {
        var prefix = path[...]
        while let slash = prefix.lastIndex(of: "/"), slash > prefix.startIndex {
            prefix = prefix[..<slash]
            if roots.contains(String(prefix)) { return true }
        }
        return false
    }

    /// TS: walk —— 顺序递归遍历（lstat 判目录，符号链接不进递归），
    /// 事件经有界通道流出；不可读非根目录产出 unreadableDirectory 事件，
    /// 不可读根直接抛错（rootError → channel.fail）。
    private static func traverse(
        directory: String,
        isRoot: Bool,
        excludedRoots: [String],
        rejectsRoot: String?,
        channel: WalkChannel,
        /// Wave5（F4）：不支持扩展名的文件路径回调（扫描报告用；nil = 不统计）。
        onUnsupported: (@Sendable (String) -> Void)? = nil
    ) async {
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: directory).sorted()
        } catch {
            if isRoot {
                channel.fail(error)
            } else {
                await channel.push(.unreadableDirectory(directory))
            }
            return
        }
        for name in entries {
            // 淘汰移动的落地目录：不是工作区照片，重扫不得把它们再登记回来。
            // 只跳过会话根下那一个，用户自有同名目录照常扫描。
            let full = directory + "/" + name
            let normalized = ScanPath.canonical(full)
            if normalized == rejectsRoot { continue }
            if excludedRoots.contains(where: { isWithinCanonicalPath(normalized, root: $0) }) { continue }
            if ScanPath.isDirectory(full) {
                await traverse(
                    directory: full, isRoot: false, excludedRoots: excludedRoots,
                    rejectsRoot: rejectsRoot, channel: channel,
                    onUnsupported: onUnsupported)
            } else if PhotoFileTypes.isSupported(TSPath.extname(name)) {
                await channel.push(.file(ScanFile(path: full, normalized: normalized)))
            } else if let onUnsupported {
                // Wave5（F4）：不支持的扩展名不再直接丢弃——交给统计（日志汇总）。
                onUnsupported(full)
            }
        }
    }
}

// MARK: - 扫描载荷类型

struct IndexMetadataCoverage: Sendable {
    let paths: Set<String>
    let knownPaths: [String: String]
}

private struct ScanFile: Sendable {
    let path: String
    let normalized: String
}

/// 待入库新照片（TS scanBatch 的 newEntries 元素）。
private struct NewEntry {
    let filepath: String
    let width: Int
    let height: Int
    let checksum: String
    let fileSize: Int64
    let fileMtimeMs: Double
}

/// 单文件批处理结果（normalized 供串行阶段入 discoveredSet）。
private struct BatchOutcome {
    let normalized: String
    let item: BatchItem
}

private enum BatchItem {
    case new(filepath: String, width: Int, height: Int, checksum: String,
             fileSize: Int64, fileMtimeMs: Double, fileIdentity: String)
    case existing(photoId: String, assetFileId: String?, width: Int, height: Int,
                  contentChanged: Bool, fileSize: Int64, fileMtimeMs: Double,
                  checksum: String, preserveChecksum: Bool,
                  volumeId: String, fileIdentity: String)
    case unchanged
    case failed(filepath: String)
    case missing
}

/// 遍历事件（TS BoundedChannel 的元素 + onUnreadableDirectory 回调合流）。
private enum WalkEvent {
    case file(ScanFile)
    case unreadableDirectory(String)
    case done
}

/// TS: BoundedChannel —— 有界通道：生产者在缓冲满时等待（背压），消费者在
/// 空时等待；fail 向消费者抛根级错误；close 正常结束。单生产者顺序遍历 +
/// 单消费者（scanSession），锁内 drain 语义与 TS 一致。
///
/// 线程安全说明（Swift 6 `Sendable`）：生产者在独立 Task 里写通道，消费者在
/// scanSession 里读；全部可变状态（`buffer`/`pullers`/`pushers`/`closed`/`failure`）
/// 只在 `lock`（NSLock）临界区内读写。锁纪律无法被编译器静态验证，故标注
/// `@unchecked`（与同仓 BatchCursor 一致）。
private final class WalkChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [WalkEvent] = []
    private var pullers: [CheckedContinuation<WalkEvent, Error>] = []
    private var pushers: [CheckedContinuation<Void, Never>] = []
    private var closed = false
    private var failure: Error?
    private let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
    }

    /// push 的锁内判定（多值判定 → 私有 enum，同 ScanSlotDecision）。
    private enum PushSlotDecision {
        /// 通道已关闭：直接返回。
        case closed
        /// 缓冲已满：调用方 await 等待后重试。
        case waitForCapacity
        /// 已入队并 drain。
        case enqueued
    }

    /// 同步锁临界区辅助（Swift 6 并发检查：async 上下文不可直接拿 NSLock）。
    private func enqueueOrWaitLocked(_ event: WalkEvent) -> PushSlotDecision {
        lock.lock()
        defer { lock.unlock() }
        if closed { return .closed }
        if buffer.count >= capacity { return .waitForCapacity }
        buffer.append(event)
        drainLocked()
        return .enqueued
    }

    /// 同步锁临界区辅助（Swift 6 并发检查：async 上下文不可直接拿 NSLock）。
    /// 返回 true = 已登记等待（由 drainLocked/close/fail 唤醒）；false = 条件已满足，
    /// 调用方立即 resume。
    private func parkPusherLocked(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if closed || buffer.count < capacity { return false }
        pushers.append(continuation)
        return true
    }

    func push(_ event: WalkEvent) async {
        while true {
            switch enqueueOrWaitLocked(event) {
            case .closed:
                return
            case .enqueued:
                return
            case .waitForCapacity:
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if !parkPusherLocked(continuation) {
                        continuation.resume()
                    }
                }
            }
        }
    }

    /// pull 的锁内判定（多值判定 → 私有 enum，同 ScanSlotDecision）。
    private enum PullSlotDecision {
        /// 已有事件（已 drain）：立即交付。
        case delivered(WalkEvent)
        /// 已关闭：failure 非 nil 抛错，否则交付 .done。
        case closed(Error?)
        /// 未关闭但无事件：调用方 await 等待。
        case wait
    }

    /// pull 登记等待的锁内判定（多值判定 → 私有 enum，同 ScanSlotDecision）。
    private enum PullParkDecision {
        /// 已登记 continuation，等待 drain/close/fail 唤醒。
        case parked
        /// 已有事件（已 drain）：立即交付。
        case delivered(WalkEvent)
        /// 已关闭：failure 非 nil 抛错，否则交付 .done。
        case closed(Error?)
    }

    /// 同步锁临界区辅助（Swift 6 并发检查：async 上下文不可直接拿 NSLock）。
    private func takeOrWaitLocked() -> PullSlotDecision {
        lock.lock()
        defer { lock.unlock() }
        if let event = buffer.isEmpty ? nil : buffer.removeFirst() {
            drainLocked()
            return .delivered(event)
        }
        if closed { return .closed(failure) }
        return .wait
    }

    /// 同步锁临界区辅助（Swift 6 并发检查：async 上下文不可直接拿 NSLock）。
    private func parkPullerLocked(_ continuation: CheckedContinuation<WalkEvent, Error>) -> PullParkDecision {
        lock.lock()
        defer { lock.unlock() }
        if let event = buffer.isEmpty ? nil : buffer.removeFirst() {
            drainLocked()
            return .delivered(event)
        }
        if closed { return .closed(failure) }
        pullers.append(continuation)
        return .parked
    }

    func pull() async throws -> WalkEvent {
        switch takeOrWaitLocked() {
        case .delivered(let event):
            return event
        case .closed(let error):
            if let error { throw error }
            return .done
        case .wait:
            break
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<WalkEvent, Error>) in
            switch parkPullerLocked(continuation) {
            case .parked:
                break
            case .delivered(let event):
                continuation.resume(returning: event)
            case .closed(let error):
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: .done)
                }
            }
        }
    }

    func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let waitingPullers = pullers
        let waitingPushers = pushers
        pullers.removeAll()
        pushers.removeAll()
        lock.unlock()
        for puller in waitingPullers { puller.resume(returning: .done) }
        for pusher in waitingPushers { pusher.resume() }
    }

    func fail(_ error: Error) {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        failure = error
        closed = true
        buffer.removeAll()
        let waitingPullers = pullers
        let waitingPushers = pushers
        pullers.removeAll()
        pushers.removeAll()
        lock.unlock()
        for puller in waitingPullers { puller.resume(throwing: error) }
        for pusher in waitingPushers { pusher.resume() }
    }

    /// 锁内：把事件派给等待的消费者，容量回落后唤醒等待的生产者。
    private func drainLocked() {
        while !pullers.isEmpty && !buffer.isEmpty {
            let puller = pullers.removeFirst()
            let event = buffer.removeFirst()
            puller.resume(returning: event)
        }
        while !pushers.isEmpty && buffer.count < capacity {
            pushers.removeFirst().resume()
        }
    }
}
