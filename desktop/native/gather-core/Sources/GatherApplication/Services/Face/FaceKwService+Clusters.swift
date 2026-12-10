// WP5b：FaceKwService 拆分（纯移动，行为不变）——Clusters（A/B/C 聚类管线）。
// 源：HEAD 95f0075 的 Services/FaceKwService.swift；仅调整跨文件访问级。

import Foundation
import GatherAnalysis
import GatherPersistence
import GatherDelivery
import GatherProtocol

extension FaceKwService {
    // ─────────────────────────── 内部 ───────────────────────────

    // ─────────────── 聚类（Cut 5 / 5c-2：B 锁外纯内存 + C 短事务） ───────────────

    /// A 阶段产出的迁移观察（尚未落库）。
    /// 模型迁移时旧观测必须保留到"全部照片都成功"之后（FaceIdentityArchitectureTests
    /// 的「失败/取消不发布半成品向量」契约）：A 只把结果放在内存，B 用覆盖层参与
    /// 聚类，C 才在同一个短事务里写入。观察 id 用负数临时占位，落库后按
    /// photoId + 序号回填真实 id。
    struct PreparedObservations {
        let observations: [FaceObservationInput]
        let sourceFileSize: Int64
        let sourceFileMtimeMs: Double
        /// 本次运行的 analysis_signature（0 张脸时 observations.first 为空，不能从输入反推）。
        let analysisSignature: String
        let complete: Bool
    }

    /// B 阶段的一次性只读快照：observations + feedback + 已有簇（含成员/绑定）
    /// + 人工反馈引用的人物行。读取在同一个读事务内完成；事务结束即释放连接锁，
    /// 随后的聚类是纯内存计算（不持 DB 锁）。
    private struct ClusterReadSnapshot {
        let observations: [FaceObservationRow]
        let feedback: [FaceIdentityFeedback]
        let clusters: [FaceClusterRow]
        let personRows: [String: PersonRow]
        let revision: String?
        let constraints: [FaceClusterConstraintRow]
        var hasConstraints: Bool { !constraints.isEmpty }
    }

    /// 聚类输入的统一视图（DB 行或 A 阶段待提交的迁移观察）。
    private struct ClusterObservation {
        let id: Int64
        let photoId: String
        let bbox: [Double]
        let confidence: Double
        let quality: Double
        let embedding: [Float]
        let analysisSignature: String
        let isSystemFace: Bool
    }

    /// 角色绑定迁移的只读投影（Persistence 的 FaceBindingDetail 没有公开构造器，
    /// 服务层从"已有簇（含绑定）"快照里自行组装；也省掉 getBindingsBySession 的
    /// 两次额外查询）。
    private struct ClusterBindingSnapshot {
        let clusterId: Int64
        let roleName: String
        let keywords: [String]
        let memberPhotoIds: [String]
    }

    /// 人工确认簇在 C 阶段要写的绑定（人物名/关键词在 B 阶段一次读完）。
    private struct ManualBindingWrite {
        let index: Int
        let personId: String
        let roleName: String
        let keywords: [String]
    }

    private struct ManualIdentityAssignments {
        var personByObservation: [Int: String] = [:]
        var unresolvedByPerson: [String: [FaceClusterMemberInput]] = [:]
        var reviewObservationIds = Set<Int>()
        var hasRejections = false
    }

    /// 全量路径的 C 阶段输入（B 内算完，C 只落库）。
    private struct FullClusterPlan {
        let clusterInputs: [FaceClusterInput]
        /// 每个新簇的查询向量集合（外层按簇、内层按成员）。
        let embeddingsByCluster: [[[Float]]]
        let manualBindings: [ManualBindingWrite]
        let previousBindings: [ClusterBindingSnapshot]
        let feedbackWasEmpty: Bool
    }

    /// B/C 共用入口：读快照（一个读事务）→ 纯内存聚类 → C 短事务落库。
    ///
    /// 失败边界（审计 §4.3/§4.4）：
    /// - A 已提交的照片级观测/状态保留（checkpoint = face_analysis_state）；
    /// - B 失败不改簇；只清 cluster_signature，避免下次把旧簇误判为最新；
    /// - C 的 index_seq 守卫失败 / 取消 → 整个 C 事务回滚，不留半套簇。
    func clusterStoredObservations(
        sessionId: String,
        photos: [PhotoProjectionRow],
        indexSeq: Int,
        eps: Double,
        minPts: Int,
        options: FaceClusterOptions,
        signature: String?,
        signal: JobAbortSignal?,
        clearOnEmpty: Bool,
        incremental: Bool = false,
        prepared: [String: PreparedObservations] = [:],
        removedPhotoIds: Set<String> = [],
        systemBackend: Bool = false,
        systemIdentityFaces: [String: [SystemFace]] = [:],
        onProgress: ((Int, Int) -> Void)? = nil
    ) throws {
        do {
            try runClusterStoredObservations(
                sessionId: sessionId, photos: photos, indexSeq: indexSeq, eps: eps,
                minPts: minPts, options: options, signature: signature, signal: signal,
                clearOnEmpty: clearOnEmpty, incremental: incremental,
                prepared: prepared, removedPhotoIds: removedPhotoIds, systemBackend: systemBackend,
                systemIdentityFaces: systemIdentityFaces, onProgress: onProgress)
        } catch {
            // A 与 C 之间失败的统一失效：观测可能已是新的，簇还是旧的；签名必须清空，
            // 否则下一次 analyze 的 "photosNeedingAnalysis.isEmpty && signatureMatches"
            // 快路径会永远跳过重聚类。
            try? faceRepo.clearClusterSignature(sessionId: sessionId)
            throw error
        }
    }

    private func runClusterStoredObservations(
        sessionId: String,
        photos: [PhotoProjectionRow],
        indexSeq: Int,
        eps: Double,
        minPts: Int,
        options: FaceClusterOptions,
        signature requestedSignature: String?,
        signal: JobAbortSignal?,
        clearOnEmpty: Bool,
        incremental: Bool,
        prepared: [String: PreparedObservations],
        removedPhotoIds: Set<String>,
        systemBackend: Bool,
        systemIdentityFaces: [String: [SystemFace]],
        onProgress: ((Int, Int) -> Void)?
    ) throws {
        if signal?.aborted ?? false { throw JobCancelledError() }
        let cancelCheck: (() throws -> Void)? = signal.map { signal in
            { if signal.aborted { throw JobCancelledError() } }
        }
        let snapshot = try readClusterSnapshot(sessionId: sessionId)
        let (observations, tempIdsByPhoto) = Self.clusterObservations(
            snapshot.observations, photos: photos, prepared: prepared, removedPhotoIds: removedPhotoIds)
        let useSystem = systemBackend || observations.contains(where: \.isSystemFace)
        let signatures = Set(observations.lazy.filter { !$0.isSystemFace }.map(\.analysisSignature))
        let spaces = Set(signatures.map {
            FaceIdentityPolicy.modelSpace(analysisSignature: $0)
        })
        guard spaces.count <= 1, !useSystem || spaces.isEmpty else {
            throw DBError.message("当前工作区包含不同人脸模型的向量，请先完成全量人脸分析")
        }
        let modelSpace = useSystem ? "" : spaces.first
        let signature = requestedSignature ?? (useSystem
            ? Self.systemClusterSignature(minPts: minPts)
            : Self.clusterSignature(eps: eps, minPts: minPts, options: options))
        let observationById = Dictionary(uniqueKeysWithValues: observations.map { ($0.id, $0) })
        let photoById = Dictionary(uniqueKeysWithValues: photos.lazy
            .filter { !removedPhotoIds.contains($0.id) && $0.status != "missing" }
            .map { ($0.id, $0.filepath) })

        let weakSignatures = signatures.filter { FaceIdentityPolicy.needsDetectorCorroboration(analysisSignature: $0) }
        let hints = try Self.systemIdentityHints(systemIdentityFaces, observations: observations, cancel: cancelCheck)
        var entries: [EmbeddingEntry] = []
        entries.reserveCapacity(observations.count)
        for observation in observations {
            let needsCorroboration = weakSignatures.contains(observation.analysisSignature)
            if observation.isSystemFace || needsCorroboration || observation.embedding.contains(where: { $0 != 0 }) {
                entries.append(EmbeddingEntry(
                    observationId: Int(observation.id),
                    photoId: observation.photoId,
                    embedding: observation.embedding,
                    // quality ≤ 0 = v34 迁移的旧行（或注入式假推理未提供质量）：按"不设限"
                    // 处理，否则升级后旧库会被质量门槛整库判成噪声；真实质量分恒 > 0。
                    quality: observation.quality > 0 ? observation.quality : 1,
                    needsDetectorCorroboration: needsCorroboration,
                    systemIdentityHint: hints[observation.id]))
            }
        }

        let manual = try Self.resolveManualIdentities(
            feedback: snapshot.feedback, entries: entries, observationById: observationById,
            photoById: photoById, personRows: snapshot.personRows, cancel: cancelCheck)
        let constraintsPermitIncremental = Self.canKeepManualBindings(manual, in: snapshot.clusters)
        if incremental && !useSystem && !snapshot.hasConstraints && !entries.isEmpty &&
            constraintsPermitIncremental && removedPhotoIds.isEmpty {
            try commitIncrementalClusters(
                sessionId: sessionId, indexSeq: indexSeq, signature: signature,
                entries: entries, observationById: observationById, photoById: photoById,
                existingRows: snapshot.clusters, modelSpace: modelSpace,
                eps: eps, minPts: minPts, options: options, signal: signal,
                cancelCheck: cancelCheck, onProgress: onProgress, revision: snapshot.revision)
            return
        }

        // Manual decisions survive changes to detection. Ambiguous new boxes remain
        // available for review and cannot inherit an existing name or become a core.
        var automatic: [EmbeddingEntry] = []
        var confirmed: [String: [EmbeddingEntry]] = [:]
        var review: [[EmbeddingEntry]] = []
        for entry in entries {
            if let identity = manual.personByObservation[entry.observationId] {
                confirmed[identity, default: []].append(entry)
            } else if manual.reviewObservationIds.contains(entry.observationId) {
                // Keep the face visible for reassignment, but never silently restore a rejected label.
                review.append([entry])
            } else { automatic.append(entry) }
        }
        let manualIds = Set(confirmed.keys).union(manual.unresolvedByPerson.keys).sorted()
        let automaticClusters: [[EmbeddingEntry]]
        if useSystem {
            let entities = Dictionary(uniqueKeysWithValues: observations.compactMap { observation in
                SystemFaceProvenance.entity(in: observation.analysisSignature)
                    .map { (Int(observation.id), $0) }
            })
            automaticClusters = try Self.systemGroups(
                automatic: automatic, all: entries, entities: entities, confirmed: manual.personByObservation,
                minPts: minPts, onProgress: onProgress, cancel: cancelCheck)
        } else {
            var options = options
            options.separations = Self.resolveSeparations(
                snapshot.constraints, observations: observations, byId: observationById)
            let clustered = try clusterProvider(automatic, eps, minPts, options, onProgress, cancelCheck)
            automaticClusters = clustered.clusters.filter { !$0.isEmpty }
            review.append(contentsOf: clustered.noise.filter(\.needsDetectorCorroboration).map { [$0] })
        }
        let resolvedClusters = automaticClusters + manualIds.map { confirmed[$0] ?? [] } + review
        let manualOffset = automaticClusters.count
        if signal?.aborted ?? false { throw JobCancelledError() }

        let clusterInputs = resolvedClusters.enumerated().map { index, cluster in
            var members = cluster.map {
                memberInput(for: $0, observationById: observationById, photoById: photoById)
            }
            let manualIndex = index - manualOffset
            if manualIds.indices.contains(manualIndex) {
                members.append(contentsOf: manual.unresolvedByPerson[manualIds[manualIndex]] ?? [])
            }
            return FaceClusterInput(label: "Person \(index + 1)", members: members)
        }
        // 人工绑定所需的 person.name / keywords 也来自 B 的快照（C 内零读取）。
        let latestKeywords = snapshot.feedback.reduce(into: [String: [String]]()) { keywords, correction in
            if correction.decision == "confirmed", let personId = correction.personId {
                keywords[personId] = correction.keywords
            }
        }
        var manualBindings: [ManualBindingWrite] = []
        for (offset, personId) in manualIds.enumerated() {
            guard let person = snapshot.personRows[personId] else { continue }
            let keywords = latestKeywords[personId] ?? Self.parseKeywords(person.keywords)
            manualBindings.append(ManualBindingWrite(
                index: manualOffset + offset, personId: personId,
                roleName: person.name, keywords: keywords))
        }
        let plan = FullClusterPlan(
            clusterInputs: clusterInputs,
            embeddingsByCluster: resolvedClusters.map { group in
                group.filter { !$0.needsDetectorCorroboration }.map(\.embedding)
            },
            manualBindings: manualBindings,
            previousBindings: Self.bindings(from: snapshot.clusters),
            feedbackWasEmpty: snapshot.feedback.isEmpty)
        try commitFullClusters(
            sessionId: sessionId, indexSeq: indexSeq, signature: signature, plan: plan,
            photos: photos, prepared: prepared, tempIdsByPhoto: tempIdsByPhoto,
            clearOnEmpty: clearOnEmpty, signal: signal, modelSpace: modelSpace,
            removedPhotoIds: removedPhotoIds, revision: snapshot.revision, hasConstraints: snapshot.hasConstraints)
    }

    private static func resolveManualIdentities(
        feedback: [FaceIdentityFeedback],
        entries: [EmbeddingEntry],
        observationById: [Int64: ClusterObservation],
        photoById: [String: String],
        personRows: [String: PersonRow],
        cancel: (() throws -> Void)?
    ) throws -> ManualIdentityAssignments {
        var result = ManualIdentityAssignments()
        guard !feedback.isEmpty else { return result }
        let correctionsByPhoto = Dictionary(grouping: feedback, by: \.photoId)
        let byPhoto = Dictionary(grouping: entries.lazy.filter { correctionsByPhoto[$0.photoId] != nil }, by: \.photoId)
        for (photoId, corrections) in correctionsByPhoto.sorted(by: { $0.key < $1.key }) {
            try cancel?()
            guard let path = photoById[photoId] else { continue }
            let faces = (byPhoto[photoId] ?? []).compactMap { observationById[Int64($0.observationId)] }
            let confirmed = corrections.filter {
                $0.decision == "confirmed" && $0.personId.flatMap { personRows[$0] } != nil
            }
            var candidatesByAnchor = [[(id: Int, score: Double)]]()
            var anchorsByCandidate: [Int: [(id: Int, score: Double)]] = [:]
            for (anchor, correction) in confirmed.enumerated() {
                let candidates = faces.compactMap { face -> (id: Int, score: Double)? in
                    let score = FaceIdentityPolicy.overlap(correction.bbox, face.bbox)
                    return score >= 0.5 ? (Int(face.id), score) : nil
                }
                for candidate in candidates {
                    anchorsByCandidate[candidate.id, default: []].append((anchor, candidate.score))
                }
                candidatesByAnchor.append(candidates)
            }

            for (anchor, correction) in confirmed.enumerated() {
                guard let personId = correction.personId else { continue }
                let candidates = candidatesByAnchor[anchor]
                if let observationId = unambiguousFaceMatch(candidates),
                   unambiguousFaceMatch(anchorsByCandidate[observationId] ?? []) == anchor {
                    result.personByObservation[observationId] = personId
                } else {
                    result.unresolvedByPerson[personId, default: []].append(
                        FaceClusterMemberInput(photoId: photoId, photoPath: path,
                                               bbox: correction.bbox, confidence: 0, observationId: nil))
                    result.reviewObservationIds.formUnion(candidates.map(\.id))
                }
            }

            for correction in corrections where correction.decision == "rejected" {
                result.hasRejections = true
                for face in faces where FaceIdentityPolicy.overlap(correction.bbox, face.bbox) >= 0.5 {
                    result.reviewObservationIds.insert(Int(face.id))
                }
            }
        }
        return result
    }

    private static func unambiguousFaceMatch(_ candidates: [(id: Int, score: Double)]) -> Int? {
        let ranked = candidates.sorted { $0.score > $1.score }
        guard let best = ranked.first,
              ranked.count == 1 || best.score - ranked[1].score >= 0.1 else { return nil }
        return best.id
    }

    /// A detector's entity ID is a hint only when both detectors uniquely agree on
    /// which face it refers to. Nearby or overlapping faces cannot share a hint.
    private static func systemIdentityHints(
        _ faces: [String: [SystemFace]],
        observations: [ClusterObservation],
        cancel: (() throws -> Void)?
    ) throws -> [Int64: String] {
        guard !faces.isEmpty else { return [:] }
        let byPhoto = Dictionary(grouping: observations, by: \.photoId)
        var hints: [Int64: String] = [:]
        for (photoId, systemFaces) in faces {
            try cancel?()
            guard let local = byPhoto[photoId] else { continue }
            var candidates = [[(id: Int, score: Double)]](repeating: [], count: local.count)
            var peers = [[(id: Int, score: Double)]](repeating: [], count: systemFaces.count)
            for (index, observation) in local.enumerated() {
                for (peer, face) in systemFaces.enumerated() {
                    let score = FaceIdentityPolicy.overlap(observation.bbox, face.bounds)
                    guard score >= 0.5 else { continue }
                    candidates[index].append((peer, score))
                    peers[peer].append((index, score))
                }
            }
            for (index, observation) in local.enumerated() {
                if let peer = unambiguousFaceMatch(candidates[index]),
                   unambiguousFaceMatch(peers[peer]) == index,
                   let entity = systemFaces[peer].entityId, !entity.isEmpty {
                    hints[observation.id] = entity
                }
            }
        }
        return hints
    }

    private static func resolveSeparations(
        _ constraints: [FaceClusterConstraintRow],
        observations: [ClusterObservation],
        byId: [Int64: ClusterObservation]
    ) -> [FaceIdentitySeparation] {
        let separate = constraints.filter { $0.kind == .separate }
        guard !separate.isEmpty else { return [] }
        let byPhoto = Dictionary(grouping: observations, by: \.photoId)
        func resolve(_ keys: [FaceClusterConstraintKey]) -> Set<Int> {
            var ids = Set<Int>()
            for key in keys {
                if byId[key.observationId]?.photoId == key.photoId {
                    ids.insert(Int(key.observationId))
                } else {
                    for observation in byPhoto[key.photoId] ?? []
                    where FaceIdentityPolicy.overlap(observation.bbox, key.bbox) >= 0.5 {
                        ids.insert(Int(observation.id))
                    }
                }
            }
            return ids
        }
        return separate.compactMap { constraint in
            let members = resolve(constraint.memberKeys)
            let peers = resolve(constraint.peerKeys)
            guard !members.isEmpty, !peers.isEmpty else { return nil }
            return FaceIdentitySeparation(members: members, peers: peers)
        }
    }

    private static func canKeepManualBindings(
        _ assignments: ManualIdentityAssignments, in clusters: [FaceClusterRow]
    ) -> Bool {
        guard !assignments.hasRejections, assignments.reviewObservationIds.isEmpty else { return false }
        var personByObservation: [Int: String] = [:]
        var unresolvedByPerson: [String: Set<ManualFaceGeometry>] = [:]
        for cluster in clusters where cluster.binding != nil {
            guard let personId = cluster.matchedPersonId else { continue }
            for member in cluster.members ?? [] {
                if let observation = member.observationId {
                    personByObservation[Int(observation)] = personId
                } else {
                    unresolvedByPerson[personId, default: []].insert(
                        ManualFaceGeometry(photoId: member.photoId, bbox: parseBbox(member.bbox)))
                }
            }
        }
        return assignments.personByObservation.allSatisfy { personByObservation[$0.key] == $0.value }
            && assignments.unresolvedByPerson.allSatisfy { personId, anchors in
                anchors.allSatisfy {
                    unresolvedByPerson[personId]?.contains(ManualFaceGeometry(photoId: $0.photoId, bbox: $0.bbox)) == true
                }
            }
    }

    private struct ManualFaceGeometry: Hashable {
        let photoId: String
        let bbox: [Double]
    }

    /// B 阶段读快照（唯一读事务；不包含任何写）。
    private func readClusterSnapshot(sessionId: String) throws -> ClusterReadSnapshot {
        try transactions.transaction {
            let observations = try faceRepo.getObservations(sessionId)
            let feedback = try self.feedback.list(sessionId: sessionId)
            let clusters = try faceRepo.getClusters(sessionId, includeMembers: true)
            // 人工确认簇要在 C 里写 role_name/keywords：person 行（含 keywords）在
            // 读事务内一次取齐，B/C 都不再回读。确认身份通常个位数，逐条 get 可接受。
            let personIds = Set(feedback.filter { $0.decision == "confirmed" }.compactMap(\.personId))
            var personRows: [String: PersonRow] = [:]
            for personId in personIds {
                if let row = try personRepo.get(id: personId) { personRows[personId] = row }
            }
            return ClusterReadSnapshot(
                observations: observations, feedback: feedback,
                clusters: clusters, personRows: personRows,
                revision: try faceRepo.reviewRevision(sessionId: sessionId),
                constraints: try faceRepo.getConstraints(sessionId: sessionId))
        }
    }

    /// DB 行 + A 阶段迁移观察的合并视图。迁移照片的旧行被覆盖层替换；覆盖层追加在
    /// 未变化行之后（旧实现先 replace 再 getObservations，新行 id 恒更大），并分配
    /// 负数临时 id 供 C 回填。
    private static func clusterObservations(
        _ rows: [FaceObservationRow],
        photos: [PhotoProjectionRow],
        prepared: [String: PreparedObservations],
        removedPhotoIds: Set<String>
    ) -> (observations: [ClusterObservation], tempIdsByPhoto: [String: [Int64]]) {
        var observations: [ClusterObservation] = []
        observations.reserveCapacity(rows.count)
        let photoIds = Set(photos.map(\.id)).subtracting(removedPhotoIds)
        for row in rows where photoIds.contains(row.photoId) && prepared[row.photoId] == nil {
            observations.append(ClusterObservation(
                id: row.id,
                photoId: row.photoId,
                bbox: [row.bboxX, row.bboxY, row.bboxW, row.bboxH],
                confidence: row.confidence,
                quality: row.quality,
                embedding: floats(from: row.embedding),
                analysisSignature: row.analysisSignature,
                isSystemFace: row.modelId == SystemFaceAnalyzer.modelId))
        }
        var tempIdsByPhoto: [String: [Int64]] = [:]
        var nextTempId: Int64 = -1
        for photo in photos {
            guard let item = prepared[photo.id] else { continue }
            var tempIds: [Int64] = []
            tempIds.reserveCapacity(item.observations.count)
            for input in item.observations {
                let tempId = nextTempId
                nextTempId -= 1
                tempIds.append(tempId)
                observations.append(ClusterObservation(
                    id: tempId,
                    photoId: input.photoId,
                    bbox: [input.bboxX, input.bboxY, input.bboxW, input.bboxH],
                    confidence: input.confidence,
                    quality: input.quality,
                    embedding: input.embedding,
                    analysisSignature: input.analysisSignature ?? item.analysisSignature,
                    isSystemFace: input.modelId == SystemFaceAnalyzer.modelId))
            }
            tempIdsByPhoto[photo.id] = tempIds
        }
        return (observations, tempIdsByPhoto)
    }

    /// 已有簇（含绑定）→ 绑定迁移快照。
    private static func bindings(from clusters: [FaceClusterRow]) -> [ClusterBindingSnapshot] {
        clusters.compactMap { cluster in
            guard let binding = cluster.binding else { return nil }
            return ClusterBindingSnapshot(
                clusterId: cluster.id,
                roleName: binding.roleName,
                keywords: binding.keywords,
                memberPhotoIds: (cluster.members ?? []).map(\.photoId))
        }
    }

    private func validateFaceRevision(_ revision: String?, sessionId: String) throws {
        guard let revision else { return }
        guard try faceRepo.reviewRevision(sessionId: sessionId) == revision else {
            throw DBError.message("人物分组或人工复核已变化，请重新运行人脸分析")
        }
    }

    static func systemGroups(
        automatic: [EmbeddingEntry],
        all: [EmbeddingEntry],
        entities: [Int: String],
        confirmed: [Int: String],
        minPts: Int,
        onProgress: ((Int, Int) -> Void)?,
        cancel: (() throws -> Void)?
    ) throws -> [[EmbeddingEntry]] {
        var photosByEntity: [String: Set<String>] = [:]
        var peopleByEntity: [String: Set<String>] = [:]
        var unsafe = Set<String>()
        for entry in all {
            try cancel?()
            guard let entity = entities[entry.observationId] else { continue }
            if !photosByEntity[entity, default: []].insert(entry.photoId).inserted {
                unsafe.insert(entity)
            }
            if let personId = confirmed[entry.observationId] {
                peopleByEntity[entity, default: []].insert(personId)
                if peopleByEntity[entity, default: []].count > 1 { unsafe.insert(entity) }
            }
        }
        var groups: [String: [EmbeddingEntry]] = [:]
        var review: [[EmbeddingEntry]] = []
        for (index, entry) in automatic.enumerated() {
            try cancel?()
            if let entity = entities[entry.observationId], !unsafe.contains(entity) {
                groups[entity, default: []].append(entry)
            } else {
                review.append([entry])
            }
            if index.isMultiple(of: 32) { onProgress?(index + 1, automatic.count) }
        }
        var accepted: [[EmbeddingEntry]] = []
        for group in groups.values {
            let ordered = group.sorted { $0.observationId < $1.observationId }
            if ordered.count >= minPts { accepted.append(ordered) }
            else { review.append(contentsOf: ordered.map { [$0] }) }
        }
        onProgress?(automatic.count, automatic.count)
        return (accepted + review).sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return ($0.first?.observationId ?? 0) < ($1.first?.observationId ?? 0)
        }
    }

    /// C 阶段（全量）：一个短事务落库 + 一个 best-effort 的身份/匹配阶段。
    private func commitFullClusters(
        sessionId: String,
        indexSeq: Int,
        signature: String,
        plan: FullClusterPlan,
        photos: [PhotoProjectionRow],
        prepared: [String: PreparedObservations],
        tempIdsByPhoto: [String: [Int64]],
        clearOnEmpty: Bool,
        signal: JobAbortSignal?,
        modelSpace: String?,
        removedPhotoIds: Set<String>,
        revision: String?,
        hasConstraints: Bool
    ) throws {
        let pathById = Dictionary(uniqueKeysWithValues: photos.map { ($0.id, $0.filepath) })
        var newClusterIds: [Int64] = []
        var constraintsMovedFaces = false
        try transactions.transaction {
            guard try sessionRepo.getIndexSeq(id: sessionId) == indexSeq else {
                throw DBError.message("工作区内容已变化，请重新运行人脸分析")
            }
            try validateFaceRevision(revision, sessionId: sessionId)
            if signal?.aborted ?? false { throw JobCancelledError() }

            for photoId in removedPhotoIds {
                guard let path = pathById[photoId], case .missing = Self.sourceStat(path) else {
                    throw DBError.message("分析期间原始照片已变化，请重新运行人脸分析")
                }
                try faceRepo.deleteObservationsByPhoto(sessionId: sessionId, photoId: photoId)
                try faceRepo.deleteAnalysisStateByPhoto(sessionId: sessionId, photoId: photoId)
            }

            // 迁移观察在 C 内落库：任一步失败整事务回滚，旧观测/旧簇/旧绑定保持原样。
            var realIdByTemp: [Int64: Int64] = [:]
            for photoId in prepared.keys.sorted() {
                guard let result = prepared[photoId], let path = pathById[photoId],
                      case let .ok(size, mtime) = Self.sourceStat(path),
                      size == result.sourceFileSize, mtime == result.sourceFileMtimeMs else {
                    throw DBError.message("分析期间原始照片已变化，请重新运行人脸分析")
                }
                let ids = try faceRepo.replaceObservationsByPhoto(
                    sessionId: sessionId, photoId: photoId, observations: result.observations)
                if result.complete {
                    try faceRepo.upsertAnalysisState(
                        sessionId: sessionId, photoId: photoId,
                        sourceFileSize: result.sourceFileSize,
                        sourceFileMtimeMs: result.sourceFileMtimeMs,
                        analysisSignature: result.analysisSignature)
                }
                for (index, tempId) in (tempIdsByPhoto[photoId] ?? []).enumerated() where index < ids.count {
                    realIdByTemp[tempId] = ids[index]
                }
            }

            if plan.clusterInputs.isEmpty {
                // 分析成功但无脸时不应留下陈旧集群；全失败 run 则保留（TS 注释）。
                if clearOnEmpty {
                    try faceRepo.clearClusterMembers(sessionId: sessionId)
                    try faceRepo.deleteUnboundClusters(sessionId: sessionId)
                }
                try faceRepo.upsertClusterSignature(sessionId: sessionId, signature: signature)
                return
            }

            // 幂等重放（Cut 5 / 5c-2）：目标状态与库中现有簇逐行一致时只推进签名。
            // recluster 同参数重跑不再"删全表重插"（簇 id / 绑定 / UI 选中都不抖动）；
            // 成员或反馈变化时走下面的替换路径（旧语义不变）。
            if prepared.isEmpty, removedPhotoIds.isEmpty, plan.feedbackWasEmpty, !hasConstraints,
               let current = try? faceRepo.getClusters(sessionId, includeMembers: true),
               Self.clusterRowsMatch(plan.clusterInputs, current) {
                try faceRepo.upsertClusterSignature(sessionId: sessionId, signature: signature)
                newClusterIds = current.map(\.id)
                return
            }

            // 新结果就绪才替换旧集群（TS 注释 689-693）：用户绑定的角色经成员
            // 重叠迁移，否则重新聚类后绑定会静默消失。删旧 + 建新 + 迁移同事务，
            // 避免中途失败留下半套簇（审计 P1「聚类替换非原子」）。
            try faceRepo.deleteClustersBySession(sessionId)
            let resolvedInputs = plan.clusterInputs.map { input in
                FaceClusterInput(
                    label: input.label,
                    members: input.members.map { member in
                        FaceClusterMemberInput(
                            photoId: member.photoId,
                            photoPath: member.photoPath,
                            bbox: member.bbox,
                            confidence: member.confidence,
                            // 迁移观察的临时 id 在同一个事务里已回填为真实行 id。
                            observationId: member.observationId.flatMap { realIdByTemp[$0] ?? $0 })
                    })
            }
            let ids = try faceRepo.saveClusters(sessionId: sessionId, clusters: resolvedInputs)
            // Backend changes require face-level feedback. Photo-only overlap can map
            // an older binding onto a different person who appeared in the same photo.
            if prepared.isEmpty && plan.feedbackWasEmpty && !plan.previousBindings.isEmpty {
                let membersByCluster = ids.enumerated().map { index, clusterId in
                    (
                        clusterId: clusterId,
                        photoIds: Set(
                            plan.clusterInputs[index].members.map(\.photoId).filter { !$0.isEmpty }
                        )
                    )
                }
                migrateBindings(plan.previousBindings, newMembers: membersByCluster)
            }
            for manual in plan.manualBindings where manual.index < ids.count {
                try faceRepo.updateBinding(
                    clusterId: ids[manual.index], roleName: manual.roleName,
                    keywords: manual.keywords)
                try faceRepo.setClusterMatch(
                    clusterId: ids[manual.index], personId: manual.personId, confidence: 1)
            }
            let restoredNames = Set(try faceRepo.getBindingsBySession(sessionId).map(\.roleName))
            for binding in plan.previousBindings where !restoredNames.contains(binding.roleName) {
                let orphan = try faceRepo.saveClusters(sessionId: sessionId, clusters: [
                    FaceClusterInput(label: binding.roleName, members: [])
                ])[0]
                try faceRepo.updateBinding(clusterId: orphan, roleName: binding.roleName, keywords: binding.keywords)
            }
            let constraintReport = try applyClusterConstraints(sessionId: sessionId)
            constraintsMovedFaces = constraintReport.separateApplied > 0 || constraintReport.togetherApplied > 0
            if signal?.aborted ?? false { throw JobCancelledError() }
            try faceRepo.upsertClusterSignature(sessionId: sessionId, signature: signature)
            newClusterIds = ids
        }

        // C2（txn2，best-effort）：身份投影 + 跨会话重识别都不再决定本次分析成败。
        // 旧实现把两者放在分析事务里，匹配建议写失败会连带回滚整批簇；阶段化后
        // 落库已完成，失败只记日志（下次重算可复原，与增量路径同口径）。
        var matchInputs = newClusterIds.enumerated().map { index, clusterId in
            (clusterId: clusterId, embeddings: plan.embeddingsByCluster[index])
        }
        if constraintsMovedFaces && modelSpace != "" {
            do {
                matchInputs = try readMatchInputsAfterConstraints(sessionId: sessionId)
            } catch {
                matchInputs = []
                GatherLogger.log("Could not load face groups for identity matching: \(error)", level: .warn)
            }
        }
        try reconcileAndMatch(
            sessionId: sessionId, clusters: matchInputs, modelSpace: modelSpace,
            reconcileEvenWhenEmpty: constraintsMovedFaces || plan.clusterInputs.isEmpty)
    }

    private func readMatchInputsAfterConstraints(
        sessionId: String
    ) throws -> [(clusterId: Int64, embeddings: [[Float]])] {
        let (observations, clusters) = try transactions.transaction {
            (try faceRepo.getObservations(sessionId), try faceRepo.getClusters(sessionId, includeMembers: true))
        }
        let embedding = Dictionary(uniqueKeysWithValues: observations.lazy.filter {
            !FaceIdentityPolicy.needsDetectorCorroboration(analysisSignature: $0.analysisSignature)
        }.map { ($0.id, $0.embedding) })
        return clusters.filter { $0.binding == nil }.map { cluster in
            let vectors = (cluster.members ?? []).compactMap { member in
                member.observationId.flatMap { embedding[$0] }.map(Self.floats(from:))
            }
            return (cluster.id, vectors)
        }
    }

    /// C2：身份投影（短事务）+ 跨库匹配（读/算/写各自短语句，不持长事务）。
    private func reconcileAndMatch(
        sessionId: String,
        clusters: [(clusterId: Int64, embeddings: [[Float]])],
        modelSpace: String?,
        reconcileEvenWhenEmpty: Bool
    ) throws {
        if reconcileEvenWhenEmpty || !clusters.isEmpty {
            do {
                try transactions.transaction {
                    try personRepo.reconcileSession(sessionId: sessionId)
                }
            } catch {
                GatherLogger.log(
                    "Face analysis: person reconciliation failed (best-effort) \(error)",
                    level: .warn)
            }
        }
        guard !clusters.isEmpty else { return }
        do {
            try matchClustersAgainstLibrary(
                sessionId: sessionId, clusters: clusters, modelSpace: modelSpace)
        } catch {
            GatherLogger.log(
                "Face analysis: cross-session match failed (best-effort) \(error)", level: .warn)
        }
    }

    /// 目标簇与库中现有簇逐行一致（标签 + 成员顺序 + 照片/观察 id/置信度）。
    /// 只用于 C 的幂等重放判定：不一致时必须走完整替换，不能跳过绑定迁移。
    private static func clusterRowsMatch(
        _ inputs: [FaceClusterInput],
        _ rows: [FaceClusterRow]
    ) -> Bool {
        guard inputs.count == rows.count else { return false }
        for (input, row) in zip(inputs, rows) {
            let members = row.members ?? []
            guard row.label == input.label, members.count == input.members.count else { return false }
            for (expected, actual) in zip(input.members, members) {
                guard actual.photoId == expected.photoId,
                      actual.observationId == expected.observationId,
                      actual.confidence == expected.confidence else { return false }
            }
        }
        return true
    }

    /// 增量聚类落库（analyze 且 face_incremental_clustering = "1"、签名未变、
    /// 库里已有簇时）。语义：
    /// - 已有簇行、id、matched_person_id、role_bindings 一律保留（不删不重建，
    ///   因此用户绑定不会像全量那样被冲掉）；
    /// - 本次读到、且未被任何已有簇成员引用的观测是"新增/变化"集合：命中某簇质心
    ///   的追加为该簇成员，未命中的只对彼此跑全量同参 DBSCAN 产出新簇；
    /// - 引用已消失观测的"幽灵成员行"在**落库事务内**清理（删除推迟到最后，取消
    ///   不落库）：重推理会替换观察行（新 id），不清理会让同一张照片同时留下旧成员
    ///   行与新成员行（簇大小虚高），而全量路径本来就会丢弃这些行；
    /// - 跨会话身份匹配只对新簇做，已有簇的 matched_person_id 不重算；
    ///   person_photos 由 reconcileSession 按绑定+成员幂等重放（best-effort）。
    ///
    /// Keep established core groups and recheck only unconfirmed system-only members
    /// plus new faces. Publish membership changes in the same transaction as the signature.
    private func commitIncrementalClusters(
        sessionId: String,
        indexSeq: Int,
        signature: String,
        entries: [EmbeddingEntry],
        observationById: [Int64: ClusterObservation],
        photoById: [String: String],
        existingRows: [FaceClusterRow],
        modelSpace: String?,
        eps: Double,
        minPts: Int,
        options: FaceClusterOptions,
        signal: JobAbortSignal?,
        cancelCheck: (() throws -> Void)?,
        onProgress: ((Int, Int) -> Void)?,
        revision: String?
    ) throws {
        if signal?.aborted ?? false { throw JobCancelledError() }
        let entryByObservationId = Dictionary(
            uniqueKeysWithValues: entries.map { (Int64($0.observationId), $0) })

        // Bound faces are kept as anchors. Unbound weak members are reconsidered
        // against the updated cores, including candidates awaiting review as singletons.
        var covered = Set<Int64>()
        var ghostMemberIds: [Int64] = []
        var clustersToClean = Set<Int64>()
        var priorWeak: [Int: (entry: EmbeddingEntry, clusterId: Int64, memberId: Int64, singleton: Bool)] = [:]
        var existing: [(clusterId: Int, entries: [EmbeddingEntry])] = []
        var suggestedPersonIds: [Int: String] = [:]
        for row in existingRows {
            try cancelCheck?()
            var members: [EmbeddingEntry] = []
            let savedMembers = row.members ?? []
            for member in savedMembers {
                if row.binding != nil, member.observationId == nil, photoById[member.photoId] != nil {
                    continue
                }
                guard let observationId = member.observationId,
                      let entry = entryByObservationId[observationId],
                      covered.insert(observationId).inserted
                else {
                    ghostMemberIds.append(member.id)
                    if row.binding == nil { clustersToClean.insert(row.id) }
                    continue
                }
                if row.binding == nil, entry.needsDetectorCorroboration {
                    priorWeak[entry.observationId] = (entry, row.id, member.id, savedMembers.count == 1)
                } else {
                    members.append(entry)
                }
            }
            if row.binding == nil, !members.isEmpty {
                existing.append((clusterId: Int(row.id), entries: members))
                suggestedPersonIds[Int(row.id)] = row.matchedPersonId
            }
        }
        let newEntries = entries.filter { !covered.contains(Int64($0.observationId)) }
        let groupingChanged = !newEntries.isEmpty || !ghostMemberIds.isEmpty
        if !groupingChanged, try faceRepo.getClusterSignature(sessionId) == signature { return }

        let incremental = if groupingChanged {
            try FaceClusterer.updateIdentityGroups(
                existing: existing, newEntries: newEntries + priorWeak.values.map(\.entry),
                similarityThreshold: eps, minSamples: minPts,
                coreQualityFloor: options.coreQualityFloor, ambiguityMargin: options.ambiguityMargin,
                suggestedPersonIds: suggestedPersonIds,
                onProgress: onProgress, isCancelled: cancelCheck)
        } else {
            IncrementalClusterResult(assignments: [], noise: [])
        }
        if signal?.aborted ?? false { throw JobCancelledError() }

        // Publish ghost removal, consolidation and new assignments together.
        var appendedMembers: [(clusterId: Int64, members: [FaceClusterMemberInput])] = []
        var newClusters: [FaceClusterInput] = []
        var newClusterEntries: [[EmbeddingEntry]] = []
        let labelBase = existingRows.count
        func propose(_ entries: [EmbeddingEntry], to target: Int64?, pending: Bool = false) {
            let changed = entries.filter { entry in
                guard let previous = priorWeak[entry.observationId] else { return true }
                if target == previous.clusterId || (pending && previous.singleton) { return false }
                ghostMemberIds.append(previous.memberId)
                clustersToClean.insert(previous.clusterId)
                return true
            }
            guard !changed.isEmpty else { return }
            let members = changed.map { memberInput(for: $0, observationById: observationById, photoById: photoById) }
            if let target {
                appendedMembers.append((target, members))
            } else {
                newClusters.append(FaceClusterInput(
                    label: "Person \(labelBase + newClusters.count + 1)", members: members))
                newClusterEntries.append(changed)
            }
        }
        for assignment in incremental.assignments {
            propose(assignment.entries, to: assignment.clusterId.map(Int64.init))
        }
        for entry in incremental.noise where entry.needsDetectorCorroboration {
            propose([entry], to: nil, pending: true)
        }
        let rowsById = incremental.merges.isEmpty
            ? [:] : Dictionary(uniqueKeysWithValues: existingRows.map { ($0.id, $0) })
        let ghosts = incremental.merges.isEmpty ? [] : Set(ghostMemberIds)
        var createdClusterIds: [Int64] = []
        try transactions.transaction {
            guard try sessionRepo.getIndexSeq(id: sessionId) == indexSeq else {
                throw DBError.message("工作区内容已变化，请重新运行人脸分析")
            }
            try validateFaceRevision(revision, sessionId: sessionId)
            if signal?.aborted ?? false { throw JobCancelledError() }
            if !ghostMemberIds.isEmpty {
                try deleteClusterMembers(ids: ghostMemberIds)
            }
            for merge in incremental.merges {
                try cancelCheck?()
                let source = Int64(merge.sourceClusterId)
                let target = Int64(merge.targetClusterId)
                guard let sourceRow = rowsById[source], let targetRow = rowsById[target],
                      sourceRow.binding == nil, targetRow.binding == nil else {
                    throw DBError.message("人脸簇已变化，请重新运行人脸分析")
                }
                let memberIds = (sourceRow.members ?? []).map(\.id).filter { !ghosts.contains($0) }
                let moved = try faceRepo.moveClusterMembers(
                    memberIds: memberIds, toClusterId: target,
                    sessionId: sessionId, expectedClusterId: source)
                guard moved == memberIds.count else {
                    throw DBError.message("人脸簇成员已变化，请重新运行人脸分析")
                }
                if targetRow.matchedPersonId == nil, let personId = sourceRow.matchedPersonId {
                    try faceRepo.setClusterMatch(
                        clusterId: target, personId: personId, confidence: sourceRow.matchConfidence)
                }
                clustersToClean.insert(source)
            }
            if !appendedMembers.isEmpty {
                // 语句准备与 bbox JSON 编码都在 Repo 内（与 saveClusters 同一实现）。
                try faceRepo.appendClusterMembers(
                    sessionId: sessionId,
                    groups: appendedMembers.map { (clusterId: $0.clusterId, members: $0.members) }
                )
            }
            if !newClusters.isEmpty {
                createdClusterIds = try faceRepo.saveClusters(sessionId: sessionId, clusters: newClusters)
            }
            if !clustersToClean.isEmpty {
                _ = try faceRepo.deleteEmptyUnboundClusters(ids: clustersToClean.sorted())
            }
            try faceRepo.upsertClusterSignature(sessionId: sessionId, signature: signature)
        }

        // 3) 身份桥接与跨会话建议只针对新簇；已有簇的 matched_person_id 不被覆盖。
        //    Best-effort：落库已完成，桥接失败只记日志（下次重算可复原）。
        if groupingChanged {
            try reconcileAndMatch(
                sessionId: sessionId,
                clusters: createdClusterIds.enumerated().map { index, clusterId in
                    (clusterId: clusterId, embeddings: newClusterEntries[index]
                        .filter { !$0.needsDetectorCorroboration }.map(\.embedding))
                },
                modelSpace: modelSpace,
                reconcileEvenWhenEmpty: true)
        }
    }

    /// 增量成员落库输入（bbox/confidence 取自观察行；照片路径缺失回落空串，同全量）。
    private func memberInput(
        for entry: EmbeddingEntry,
        observationById: [Int64: ClusterObservation],
        photoById: [String: String]
    ) -> FaceClusterMemberInput {
        let observation = observationById[Int64(entry.observationId)]
        return FaceClusterMemberInput(
            photoId: entry.photoId,
            photoPath: photoById[entry.photoId] ?? "",
            bbox: observation?.bbox ?? [0, 0, 0, 0],
            confidence: observation?.confidence ?? 0,
            observationId: Int64(entry.observationId))
    }

    /// 按成员行 id 删除（幽灵成员清理；分批防 SQLite 参数上限）。
    private func deleteClusterMembers(ids: [Int64]) throws {
        try faceRepo.deleteClusterMembers(ids: ids)
    }

    private static func parseKeywords(_ raw: String) -> [String] {
        (try? JSONValue.parse(raw))?.arrayElements?.compactMap(\.stringValue) ?? []
    }

    /// TS: migrateBindings —— 按照片 id 重叠度把角色绑定挂回新集群；重叠降序
    /// 认领（竞争由更优匹配者获胜）；消失的脸对应的绑定被丢弃。Best-effort：
    /// 迁移失败不得使分析本身失败。
    private func migrateBindings(
        _ previousBindings: [ClusterBindingSnapshot],
        newMembers: [(clusterId: Int64, photoIds: Set<String>)]
    ) {
        var candidates: [(binding: ClusterBindingSnapshot, clusterId: Int64, overlap: Int)] = []
        for binding in previousBindings {
            let memberPhotos = Set(binding.memberPhotoIds)
            for candidate in newMembers {
                var overlap = 0
                for photoId in candidate.photoIds where memberPhotos.contains(photoId) {
                    overlap += 1
                }
                if overlap > 0 {
                    candidates.append((binding, candidate.clusterId, overlap))
                }
            }
        }
        candidates.sort { $0.overlap > $1.overlap }
        var claimedClusters = Set<Int64>()
        var migratedBindings = Set<Int64>()
        for candidate in candidates {
            if claimedClusters.contains(candidate.clusterId) { continue }
            if migratedBindings.contains(candidate.binding.clusterId) { continue }
            claimedClusters.insert(candidate.clusterId)
            migratedBindings.insert(candidate.binding.clusterId)
            do {
                try faceRepo.updateBinding(
                    clusterId: candidate.clusterId,
                    roleName: candidate.binding.roleName,
                    keywords: candidate.binding.keywords
                )
            } catch {
                GatherLogger.log("Failed to migrate role binding after re-clustering \(error)", level: .warn)
            }
        }
    }

    /// 聚类调参：
    /// - `face_core_quality`（默认 0.35）：低于此质量的脸不能成为核心点。0.35 的标定依据——
    ///   96px 以上清晰正脸 ≈ 0.9，30px 但清晰 ≈ 0.6，明显模糊/侧倾 < 0.3；门槛只影响
    ///   "谁能带簇"，低质量脸仍会被吸收为边界点（见 FaceClusterer）。
    /// - `face_core_retry_min_samples`：保留给使用旧 DBSCAN 的注入式 provider。
    static func clusterOptions(from settings: any SettingsReading) -> FaceClusterOptions {
        let floor = min(max(settings.double(.faceCoreQuality), 0), 1)
        let retry = settings.int(.faceCoreRetryMinSamples)
        return FaceClusterOptions(
            coreQualityFloor: floor, retryMinSamples: retry >= 2 ? retry : nil,
            ambiguityMargin: max(0, settings.double(.faceMatchMargin)))
    }

    /// `face_incremental_clustering`（默认 "1" = 开；只有逐字 "1" 视为开，其余
    /// （含 "0"/"true"/空串）一律关闭）：开启且聚类签名未变、库里已有簇时，analyze
    /// 走增量路径保留已有簇 id 与用户绑定；首次分析、签名变化、recluster 命令与
    /// 全失败 run 仍走全量。用字符串而非 getNumber 判定：避免 "true"/"1" 两种写法
    /// 的解析歧义（键值由设置界面下拉写入，取值域就是 "1"/"0"）。
    static func incrementalClusteringEnabled(_ settings: any SettingsReading) -> Bool {
        settings.bool(.faceIncrementalClustering)
    }

    /// 聚类策略版本和全部阈值共同决定缓存是否可用。
    static func clusterSignature(
        eps: Double, minPts: Int, options: FaceClusterOptions
    ) -> String {
        "vision-face-v5:\(eps):\(minPts):q\(options.coreQualityFloor)"
            + ":r\(options.retryMinSamples.map(String.init) ?? "-"):margin\(options.ambiguityMargin)"
    }
}
