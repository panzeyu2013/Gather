import Foundation
import GatherProtocol

extension AssetRepo {

    private typealias PendingPhoto = (rowid: Int64, id: String, filepath: String, checksum: String)

    private struct FileProbe {
        let absolute: String
        let volume: String
        let info: TSFileStat?

        init(_ path: String) {
            absolute = TSPath.resolve(path)
            info = tsStat(absolute)
            let root = TSPath.root(absolute)
            let device = info?.dev ?? tsStat(root)?.dev
            volume = device.map { "dev:\($0)" } ?? "path:\(root)"
        }
    }

    private struct ImportPlan {
        var files: [String: FileProbe] = [:]
        var missing: Set<String> = []
    }

    /// 先探测新照片和此前尚未关联资产的行。旧路径只有在探测时已缺失、
    /// 提交时文件身份仍匹配的情况下才允许重连。
    public func prepareBackfill(filepaths: [String], existingSession: String?) throws -> (String) throws -> Void {
        var paths = Set(filepaths)
        if let existingSession {
            let unlinked = try connection.prepare("""
                SELECT filepath FROM photos WHERE session_id = ?
                AND (asset_id IS NULL OR asset_file_id IS NULL)
                """).query([.text(existingSession)])
            paths.formUnion(unlinked.compactMap { $0[0].textValue })
        }
        var plan = ImportPlan()
        var identities: [String: [String]] = [:]
        for path in paths {
            try Task.checkCancellation()
            let probe = FileProbe(path)
            plan.files[path] = probe
            if let info = probe.info { identities[probe.volume, default: []].append(String(info.ino)) }
        }
        for (volume, ids) in identities {
            for chunk in ids.chunked(by: 500) {
                try Task.checkCancellation()
                let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
                let rows = try connection.prepare("""
                    SELECT normalized_path FROM asset_files
                    WHERE volume_id = ? AND file_identity != '' AND file_identity IN (\(placeholders))
                    """).query([.text(volume)] + chunk.map { .text($0) })
                for row in rows {
                    if let old = row[0].textValue, !paths.contains(old), !tsExists(old) { plan.missing.insert(old) }
                }
            }
        }
        return { [plan] sessionId in _ = try self.backfillSession(sessionId, plan: plan) }
    }

    public func backfillSession(_ sessionId: String) throws -> BackfillResult {
        try backfillSession(sessionId, plan: nil)
    }

    private func backfillSession(_ sessionId: String, plan: ImportPlan?) throws -> BackfillResult {
        var migrated: Int64 = 0
        var offline: Int64 = 0
        let total = Int64((try connection.prepare(
            "SELECT COUNT(*) AS count FROM photos WHERE session_id = ?"
        ).get([.text(sessionId)])?[0].intValue) ?? 0)
        let state = try connection.prepare(
            "SELECT last_photo_rowid FROM asset_backfill_state WHERE session_id = ?"
        ).get([.text(sessionId)])
        var cursor = state?[0].intValue ?? 0
        _ = try connection.prepare("""
            INSERT INTO asset_backfill_state (
              session_id, last_photo_rowid, total_photos, status, updated_at
            ) VALUES (?, ?, ?, 'running', ?)
            ON CONFLICT(session_id) DO UPDATE SET
              total_photos = excluded.total_photos,
              status = 'running',
              updated_at = excluded.updated_at
          """).run([.text(sessionId), .int(cursor), .int(total), .text(nowISOString())])

        do {
            while true {
                if plan != nil { try Task.checkCancellation() }
                let photos = try connection.prepare("""
                    SELECT rowid, id, filepath, checksum
                    FROM photos
                    WHERE session_id = ? AND rowid > ?
                      AND (asset_id IS NULL OR asset_file_id IS NULL)
                    ORDER BY rowid
                    LIMIT 250
                  """).queryMapped([.text(sessionId), .int(cursor)]) { row -> PendingPhoto in
                    (row[0].intValue ?? 0, row[1].textValue ?? "", row[2].textValue ?? "", row[3].textValue ?? "")
                }
                if photos.isEmpty {
                    guard cursor > 0, try connection.prepare("""
                        SELECT 1 FROM photos WHERE session_id = ? AND (asset_id IS NULL OR asset_file_id IS NULL) LIMIT 1
                        """).get([.text(sessionId)]) != nil else { break }
                    cursor = 0
                    continue
                }
                var batchMigrated: Int64 = 0
                var batchOffline: Int64 = 0
                try connection.transaction {
                    // 缓存只在本批事务内使用写连接，不占只读池。
                    let statements = DBStatementCache(limit: 16)
                    for photo in photos {
                        let result = try ensurePhoto(
                            sessionId: sessionId, photo: photo, plan: plan, statements: statements)
                        batchMigrated += result.migrated
                        batchOffline += result.offline
                        cursor = photo.rowid
                    }
                    _ = try connection.prepare("""
                        UPDATE asset_backfill_state
                        SET last_photo_rowid = ?, migrated_photos = migrated_photos + ?,
                            offline_files = offline_files + ?, updated_at = ?
                        WHERE session_id = ?
                      """).run([
                        .int(cursor), .int(batchMigrated), .int(batchOffline),
                        .text(nowISOString()), .text(sessionId),
                    ])
                }
                migrated += batchMigrated
                offline += batchOffline
            }
        } catch {
            _ = try? connection.prepare(
                "UPDATE asset_backfill_state SET status = 'failed', updated_at = ? WHERE session_id = ?"
            ).run([.text(nowISOString()), .text(sessionId)])
            throw error
        }
        let candidates = try createRawJpegCandidates(sessionId)
        _ = try connection.prepare("""
            UPDATE asset_backfill_state
            SET candidate_links = candidate_links + ?, status = 'completed', updated_at = ?
            WHERE session_id = ?
          """).run([.int(candidates), .text(nowISOString()), .text(sessionId)])
        return BackfillResult(migrated: migrated, offline: offline, candidates: candidates)
    }

    // ─────────────────────────── 私有：RAW/JPEG 候选 ───────────────────────────

    private func createRawJpegCandidates(_ sessionId: String) throws -> Int64 {
        typealias PairFile = (id: String, filename: String, normalizedPath: String, fileExtension: String)
        let files = try connection.prepare("""
            SELECT af.id, af.filename, af.normalized_path, af.extension
            FROM asset_files af
            JOIN asset_members am ON am.file_id = af.id
            JOIN session_assets sa ON sa.asset_id = am.asset_id
            WHERE sa.session_id = ?
              AND af.extension IN (\(Self.sqlExtensionList(Self.rawExtensions.union(Self.rawPairingExtensions))))
          """).queryMapped([.text(sessionId)]) { row -> PairFile in
            (row[0].textValue ?? "", row[1].textValue ?? "", row[2].textValue ?? "", row[3].textValue ?? "")
        }
        guard files.contains(where: { Self.rawPairingExtensions.contains($0.fileExtension) }) else { return 0 }

        struct PairingKey: Hashable {
            let directory: String
            let stem: String
        }
        func pairingKey(_ file: PairFile, stem: String) -> PairingKey {
            PairingKey(directory: TSPath.dirname(file.normalizedPath).lowercased(), stem: stem)
        }
        var rawStems = Set<String>()
        var candidatesByKey: [PairingKey: (raws: [PairFile], counterparts: [PairFile])] = [:]
        for file in files where Self.rawExtensions.contains(file.fileExtension) {
            let stem = TSPath.stem(file.filename).lowercased()
            rawStems.insert(stem)
            candidatesByKey[pairingKey(file, stem: stem), default: ([], [])].raws.append(file)
        }
        guard !rawStems.isEmpty else { return 0 }
        for file in files where Self.rawPairingExtensions.contains(file.fileExtension) {
            let stem = TSPath.stem(file.filename).lowercased()
            guard rawStems.contains(stem) else { continue }
            candidatesByKey[pairingKey(file, stem: stem)]?.counterparts.append(file)
        }
        let pairedGroups = candidatesByKey.filter { !$0.value.counterparts.isEmpty }
        // One endpoint of each possible pair suffices. Query both columns to
        // keep historical links in either orientation and in every status.
        let fileIds = pairedGroups.values.flatMap { group in
            (group.raws.count <= group.counterparts.count ? group.raws : group.counterparts).map(\.id)
        }
        guard !fileIds.isEmpty else { return 0 }
        var existingPairs = Set<String>()
        for chunk in fileIds.chunked(by: 500) {
            let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
            var values: [DBValue?] = chunk.map { .text($0) }
            values.append(contentsOf: chunk.map { .text($0) })
            let rows = try connection.prepare("""
                SELECT left_file_id, right_file_id FROM asset_link_candidates
                WHERE left_file_id IN (\(placeholders)) OR right_file_id IN (\(placeholders))
              """).query(values)
            for row in rows {
                let left = row[0].textValue ?? ""
                let right = row[1].textValue ?? ""
                existingPairs.insert("\(left)\u{0}\(right)")
                existingPairs.insert("\(right)\u{0}\(left)")
            }
        }
        let candidateInsert = try connection.prepare("""
            INSERT INTO asset_link_candidates (id, left_file_id, right_file_id, relation_type, confidence, evidence_json, status, created_at, updated_at)
            VALUES (?, ?, ?, 'raw_jpeg', ?, ?, ?, ?, ?)
          """)
        var created: Int64 = 0
        for (groupKey, group) in pairedGroups {
            for raw in group.raws {
                for jpeg in group.counterparts {
                    if existingPairs.contains("\(raw.id)\u{0}\(jpeg.id)") { continue }
                    let timestamp = nowISOString()
                    let unambiguous = group.raws.count == 1 && group.counterparts.count == 1
                    let candidateId = newUUIDString()
                    let evidence = JSONValue.object([
                        "basename": JSONValue.string(groupKey.stem),
                        "sameDirectory": JSONValue.bool(true),
                        "sameSession": JSONValue.bool(true),
                        "unambiguous": .bool(unambiguous),
                        "requiresManualConfirmation": JSONValue.bool(true),
                        // 配对侧的实际角色：RAW+HEIC / RAW+TIFF 与 RAW+JPEG 语义不同，
                        // 手动确认时需要看到到底是哪一对。
                        "leftRole": JSONValue.string(memberRole(raw.fileExtension)),
                        "rightRole": JSONValue.string(memberRole(jpeg.fileExtension)),
                    ])
                    _ = try candidateInsert.run([
                        .text(candidateId), .text(raw.id), .text(jpeg.id), .real(unambiguous ? 0.85 : 0.7),
                        .text(try JSONValue.stringify(evidence)), .text("pending"), .text(timestamp), .text(timestamp),
                    ])
                    created += 1
                }
            }
        }
        return created
    }

    // ─────────────────────────── 私有：单照片 ───────────────────────────

    private func ensurePhoto(
        sessionId: String,
        photo: PendingPhoto,
        plan: ImportPlan?,
        statements: DBStatementCache
    ) throws -> (migrated: Int64, offline: Int64) {
        let probe: FileProbe
        if let plan {
            guard let measured = plan.files[photo.filepath] else {
                // 预检后新出现的待回填行由下一次扫描处理，当前批次不在事务中补做 IO。
                throw PersistenceError(code: .ASSET_RELINK_NO_VERIFIED_FILE)
            }
            probe = measured
        } else {
            probe = FileProbe(photo.filepath)
        }
        let absolute = probe.absolute
        let normalizedPath = TSPath.normalize(absolute)
        let extensionWithDot = TSPath.extname(absolute).lowercased()
        let fileSize = probe.info?.size ?? 0
        let mtimeMs = probe.info?.mtimeMs ?? 0
        let fileIdentity = probe.info.map { String($0.ino) } ?? ""
        let onlineStatus = probe.info == nil ? "offline" : "online"
        let volumeId = probe.volume
        let timestamp = nowISOString()

        // 先按卷和 inode 唯一定位。缺失时沿索引跳到下一个卷，逐卷点查路径。
        // 直接 WHERE normalized_path 会为每个新文件扫一遍整张资产表。
        let prior = try statements.statement(connection, """
            SELECT id, normalized_path FROM asset_files WHERE id = COALESCE(
                (SELECT id FROM asset_files WHERE volume_id = ? AND file_identity != '' AND file_identity = ?),
                (WITH RECURSIVE volumes(volume) AS (
                    SELECT MIN(volume_id) FROM asset_files
                    UNION ALL
                    SELECT (SELECT MIN(volume_id) FROM asset_files WHERE volume_id > volumes.volume)
                    FROM volumes WHERE volume IS NOT NULL
                )
                SELECT id FROM asset_files WHERE volume_id IN (SELECT volume FROM volumes)
                  AND normalized_path = ? ORDER BY updated_at DESC LIMIT 1)
            )
            """).get([.text(volumeId), .text(fileIdentity), .text(normalizedPath)])
        let fileId = prior?[0].textValue ?? newUUIDString()
        if let previousPath = prior?[1].textValue {
            _ = try statements.statement(connection, """
                UPDATE asset_files
                SET volume_id = ?, file_identity = CASE WHEN ? != '' THEN ? ELSE file_identity END,
                    normalized_path = ?, filename = ?, extension = ?,
                    file_size = ?, file_mtime_ms = ?,
                    checksum = CASE WHEN ? != '' THEN ? ELSE checksum END, online_status = ?,
                    last_seen_at = ?, updated_at = ?
                WHERE id = ?
              """).run([
                .text(volumeId), .text(fileIdentity), .text(fileIdentity), .text(normalizedPath),
                .text(TSPath.basename(absolute)), .text(extensionWithDot), .int(fileSize), .real(mtimeMs),
                .text(photo.checksum), .text(photo.checksum), .text(onlineStatus),
                .text(timestamp), .text(timestamp), .text(fileId),
            ])
            if !previousPath.isEmpty, previousPath != normalizedPath,
               plan?.missing.contains(previousPath) ?? !tsExists(previousPath) {
                try retargetPhotosPath(assetFileId: fileId, path: normalizedPath, timestamp: timestamp)
            }
        } else {
            _ = try statements.statement(connection, """
                INSERT INTO asset_files (
                  id, volume_id, file_identity, normalized_path, filename, extension, media_type,
                  file_size, file_mtime_ms, checksum, online_status, last_seen_at, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
              """).run([
                .text(fileId), .text(volumeId), .text(fileIdentity), .text(normalizedPath),
                .text(TSPath.basename(absolute)), .text(extensionWithDot),
                .text(mediaType(extensionWithDot)),
                .int(fileSize), .real(mtimeMs), .text(photo.checksum), .text(onlineStatus),
                .text(timestamp), .text(timestamp), .text(timestamp),
            ])
        }

        let status = onlineStatus == "online" ? "active" : "offline_unverified"
        let assetId: String
        if let current = try statements.statement(connection,
            "SELECT asset_id FROM asset_members WHERE file_id = ?"
        ).get([.text(fileId)])?[0].textValue {
            assetId = current
            _ = try statements.statement(connection, "UPDATE assets SET status = ?, updated_at = ? WHERE id = ?")
                .run([.text(status), .text(timestamp), .text(assetId)])
        } else {
            assetId = newUUIDString()
            _ = try statements.statement(connection,
                "INSERT INTO assets (id, status, created_at, updated_at) VALUES (?, ?, ?, ?)"
            ).run([.text(assetId), .text(status), .text(timestamp), .text(timestamp)])
            _ = try statements.statement(connection,
                "INSERT INTO asset_members (asset_id, file_id, member_role, is_primary, binding_source) VALUES (?, ?, ?, 1, ?)"
            ).run([.text(assetId), .text(fileId), .text(memberRole(extensionWithDot)), .text("backfill")])
        }
        _ = try statements.statement(connection, """
            INSERT INTO session_assets (session_id, asset_id, display_file_id, import_order, added_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(session_id, asset_id) DO UPDATE SET display_file_id = excluded.display_file_id
          """).run([
            .text(sessionId), .text(assetId), .text(fileId), .int(photo.rowid), .text(timestamp),
        ])
        _ = try statements.statement(connection, "UPDATE photos SET asset_id = ?, asset_file_id = ? WHERE id = ?")
            .run([.text(assetId), .text(fileId), .text(photo.id)])

        let sidecarPath = TSPath.xmpSidecarPath(absolute)
        let bindingId = newUUIDString()
        _ = try statements.statement(connection, """
            INSERT INTO sidecar_bindings (id, xmp_path, normalized_xmp_path, binding_rule, created_at, updated_at)
            VALUES (?, ?, ?, 'same_basename', ?, ?)
            ON CONFLICT(normalized_xmp_path) DO UPDATE SET updated_at = excluded.updated_at
          """).run([
            .text(bindingId), .text(sidecarPath), .text(TSPath.normalize(sidecarPath)),
            .text(timestamp), .text(timestamp),
        ])
        let binding = try statements.statement(connection,
            "SELECT id FROM sidecar_bindings WHERE normalized_xmp_path = ?"
        ).get([.text(TSPath.normalize(sidecarPath))])
        _ = try statements.statement(connection,
            "INSERT OR IGNORE INTO sidecar_binding_files (sidecar_binding_id, file_id) VALUES (?, ?)"
        ).run([.text(binding?[0].textValue ?? ""), .text(fileId)])

        return (migrated: 1, offline: onlineStatus == "online" ? 0 : 1)
    }

    /// Set → SQL IN 列表（排序保证 SQL 文本稳定，便于语句缓存）。
    private static func sqlExtensionList(_ values: Set<String>) -> String {
        values.sorted().map { "'\($0)'" }.joined(separator: ", ")
    }

    private func mediaType(_ extensionWithDot: String) -> String {
        if Self.bitmapExtensions.contains(extensionWithDot) { return "image" }
        if Self.rawExtensions.contains(extensionWithDot) { return "raw" }
        if Self.renderedExtensions.contains(extensionWithDot) { return "image" }
        return "unknown"
    }

    private func memberRole(_ extensionWithDot: String) -> String {
        if Self.rawExtensions.contains(extensionWithDot) { return "raw" }
        if [".jpg", ".jpeg", ".heic", ".heif"].contains(extensionWithDot) { return "camera_jpeg" }
        if [".tif", ".tiff"].contains(extensionWithDot) { return "rendered_tiff" }
        return "unknown"
    }
}
