// 双轨分析、分组冲突与切换后身份迁移的集成回归。
import Foundation
import CoreGraphics
import Synchronization
import Testing
@testable import GatherAnalysis
import GatherPersistence
import GatherProtocol
import GatherTestSupport
@testable import GatherApplication

@Suite("Dual face analysis")
struct FaceDualTrackTests {
    @Test("Default analysis uses Vision and reuses unchanged observations", arguments: [nil, "unknown-engine"] as [String?])
    func defaultVisionPreservesCacheAndIncremental(_ storedBackend: String?) async throws {
        let harness = try Fixture(storedBackend: storedBackend)
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        #expect(harness.service.systemAnalyzerAvailable)
        #expect(harness.service.activeAnalysisBackend == .visionCoreML)

        #expect(try await harness.analyze().status == "done")
        let observationIds = try harness.faces.getObservations(harness.session).map(\.id)
        let cluster = try #require(harness.clusters().first)
        var phases: [String] = []
        #expect(try await harness.analyze { _, _, phase in phases.append(phase) }.status == "done")
        #expect(phases.last == "face.cached-clusters")

        try harness.addPhoto("three")
        #expect(try await harness.analyze().status == "done")
        let after = try harness.faces.getObservations(harness.session)
        #expect(harness.systemCalls == 0)
        #expect(after.count == 3 && Set(observationIds).isSubset(of: Set(after.map(\.id))))
        let updated = try #require(harness.clusters().first)
        #expect(updated.id == cluster.id && updated.memberCount == 3)
    }

    @Test("Fusion consumes duplicate tight native boxes and keeps the adjacent face")
    func associatesBoxesWithoutRequiringAgreement() {
        let vision = CGRect(x: 0.10, y: 0.10, width: 0.20, height: 0.20)
        let tight = CGRect(x: 0.14, y: 0.14, width: 0.12, height: 0.12)
        let adjacent = CGRect(x: 0.26, y: 0.10, width: 0.20, height: 0.20)
        let result = VisionFaceDetector.associate(vision: [vision], system: [tight, tight, adjacent])
        #expect(result.agreement == [0])
        #expect(result.unmatched == [adjacent])
    }

    @Test("A system-only face needs two trusted photos and cannot form or extend a core")
    func independentSupportForWeakDetection() throws {
        let anchor = EmbeddingEntry(observationId: 1, photoId: "a", embedding: [1, 0])
        let second = EmbeddingEntry(observationId: 2, photoId: "b", embedding: [1, 0])
        let supported = EmbeddingEntry(
            observationId: 3, photoId: "c", embedding: [1, 0], needsDetectorCorroboration: true)
        let conflicting = EmbeddingEntry(
            observationId: 4, photoId: "a", embedding: [1, 0], needsDetectorCorroboration: true)
        let marginal = EmbeddingEntry(
            observationId: 5, photoId: "d", embedding: [0.67, 0.7424], needsDetectorCorroboration: true)
        func groups(_ entries: [EmbeddingEntry]) throws -> FaceClusterResult {
            try FaceClusterer.groupIdentities(
                entries: entries, similarityThreshold: 0.65, minSamples: 2,
                coreQualityFloor: 0, ambiguityMargin: 0)
        }
        #expect(try groups([anchor, supported, conflicting]).clusters.isEmpty)
        let result = try groups([anchor, second, supported, conflicting, marginal])
        #expect(result.clusters.map { $0.map(\.observationId) } == [[1, 2, 3]])
        #expect(result.noise.map(\.observationId) == [4, 5])
    }

    @Test("Complete-link groups reject transitive bridges, duplicate captures and weak cores")
    func conservativeGrouping() throws {
        let bridge = Float(0.8)
        let lowQuality = EmbeddingEntry(observationId: 4, photoId: "d", embedding: [1, 0], quality: 0.1)
        let a = EmbeddingEntry(observationId: 1, photoId: "a", embedding: [1, 0])
        let b = EmbeddingEntry(observationId: 2, photoId: "b", embedding: [bridge, 0.6])
        let c = EmbeddingEntry(observationId: 3, photoId: "c", embedding: [0.28, 0.96])
        let duplicate = EmbeddingEntry(observationId: 5, photoId: "a", embedding: [1, 0])
        let result = try FaceClusterer.groupIdentities(
            entries: [c, b, lowQuality, duplicate, a], similarityThreshold: 0.65,
            minSamples: 2, coreQualityFloor: 0.35, ambiguityMargin: 0.01)
        #expect(result.clusters.map { $0.map(\.observationId) } == [[1, 2, 4]])
        #expect(result.noise.map(\.observationId) == [3, 5])
    }

    @Test("A competing core just below the threshold still prevents an ambiguous assignment")
    func nearThresholdAmbiguity() throws {
        let entries = [
            EmbeddingEntry(observationId: 1, photoId: "a", embedding: [1, 0, 0]),
            EmbeddingEntry(observationId: 2, photoId: "b", embedding: [0, 1, 0]),
            EmbeddingEntry(observationId: 3, photoId: "c", embedding: [0.653, 0.647, 0.393]),
        ]
        let result = try FaceClusterer.groupIdentities(
            entries: entries, similarityThreshold: 0.65, minSamples: 2,
            coreQualityFloor: 0.35, ambiguityMargin: 0.01)
        #expect(result.clusters.isEmpty)
        #expect(result.noise.count == 3)
    }

    @Test("A near tie never becomes an incremental core")
    func ambiguousFacesStayUnassigned() throws {
        let vectors: [[Float]] = [
            [1, 0, 0], [0.6, 0.8, 0], [1, 0, 0],
            [0.8, 0.4, 0.4472136], [0.8, 0.4, -0.4472136], [0.8, -0.4, 0.4472136],
        ]
        let entries = vectors.enumerated().map { index, vector in
            EmbeddingEntry(observationId: index + 1, photoId: "\(index)", embedding: vector)
        }
        let initial = try FaceClusterer.groupIdentities(
            entries: Array(entries.dropLast()), similarityThreshold: 0.65, minSamples: 2,
            coreQualityFloor: 0.35, ambiguityMargin: 0.01)
        let established = try #require(initial.clusters.first)
        #expect(established.map(\.observationId) == [1, 3])
        #expect(initial.noise.map(\.observationId) == [2, 4, 5])
        let updated = try FaceClusterer.updateIdentityGroups(
            existing: [(clusterId: 10, entries: established)], newEntries: [try #require(entries.last)],
            similarityThreshold: 0.65, minSamples: 2, coreQualityFloor: 0.35, ambiguityMargin: 0.01)
        let rebuilt = try FaceClusterer.groupIdentities(
            entries: entries, similarityThreshold: 0.65, minSamples: 2,
            coreQualityFloor: 0.35, ambiguityMargin: 0.01)
        #expect(updated.noise.isEmpty)
        #expect(updated.assignments.first?.clusterId == 10)
        #expect(rebuilt.clusters.map { $0.map(\.observationId) } == [[1, 3, 6]])
    }

    @Test("Minimum group support is enforced for full and incremental grouping")
    func minimumGroupSupport() throws {
        let legacy = ClosureSettingsReader { $0 == .defaultMinSamples ? "1" : nil }
        #expect(FaceKwService.configuredMinimumSamples(from: legacy) == 2)
        #expect(throws: FaceKwServiceError.minClusterInvalid) {
            try validateFaceClusteringParameters(eps: 0.65, minPts: 1)
        }
        let first = EmbeddingEntry(observationId: 1, photoId: "a", embedding: [1, 0])
        let second = EmbeddingEntry(observationId: 2, photoId: "b", embedding: [1, 0])
        let entries = [first, second]
        let small = try FaceClusterer.groupIdentities(
            entries: entries, similarityThreshold: 0.65, minSamples: 2,
            coreQualityFloor: 0.35, ambiguityMargin: 0.01)
        let large = try FaceClusterer.groupIdentities(
            entries: entries, similarityThreshold: 0.65, minSamples: 20,
            coreQualityFloor: 0.35, ambiguityMargin: 0.01)
        let updated = try FaceClusterer.updateIdentityGroups(
            existing: [(clusterId: 7, entries: [first])], newEntries: [second],
            similarityThreshold: 0.65, minSamples: 3, coreQualityFloor: 0.35, ambiguityMargin: 0.01)
        #expect(small.clusters == [entries])
        #expect(large.clusters.isEmpty && large.noise == entries)
        #expect(updated.assignments.isEmpty && updated.noise == [second])
    }

    @Test("Batched screening retains threshold and ambiguity decisions")
    func screenedNearThreshold() throws {
        let existing = (0..<70).map { index in
            var vector = [Float](repeating: 0, count: 128)
            vector[index] = 1
            return (clusterId: index, entries: (0..<2).map { member in
                EmbeddingEntry(
                    observationId: index * 2 + member, photoId: "capture-\(index)-\(member)", embedding: vector)
            })
        }
        let incoming = [(0.651, 0.648), (0.651, 0.630), (0.649, 0.630), (0.66, 0.635)]
            .enumerated().map { index, scores in
                let a = Float(scores.0), b = Float(scores.1)
                var vector = [Float](repeating: 0, count: 128)
                vector[index * 2] = a
                vector[index * 2 + 1] = b
                vector[127] = (1 - a * a - b * b).squareRoot()
                return EmbeddingEntry(observationId: 200 + index, photoId: "query-\(index)", embedding: vector)
            }
        let update = try FaceClusterer.updateIdentityGroups(
            existing: existing, newEntries: incoming, similarityThreshold: 0.65,
            minSamples: 2, coreQualityFloor: 0.35, ambiguityMargin: 0.01)
        #expect(update.assignments.compactMap(\.clusterId) == [2, 6])
        #expect(update.noise.map(\.observationId) == [200, 202])
    }

    @Test("System proposals cannot regroup faces that co-occur or carry conflicting confirmations")
    func systemConflicts() throws {
        let entries = [
            EmbeddingEntry(observationId: 1, photoId: "p", embedding: []),
            EmbeddingEntry(observationId: 2, photoId: "p", embedding: []),
            EmbeddingEntry(observationId: 3, photoId: "q", embedding: []),
            EmbeddingEntry(observationId: 4, photoId: "r", embedding: []),
        ]
        let proposed = try FaceKwService.systemGroups(
            automatic: [entries[2], entries[3]], all: entries,
            entities: [1: "entity", 2: "entity", 3: "entity", 4: "entity"],
            confirmed: [1: "a", 2: "b"], minPts: 2, onProgress: nil, cancel: nil)
        #expect(proposed.map { $0.map(\.observationId) } == [[3], [4]])
    }

    @Test("System analysis persists boxes, reuses its snapshot and reclusters without the analyzer")
    func systemRoundTrip() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        let result = try await harness.analyze()
        #expect(result.status == "done")
        let rows = try harness.faces.getObservations(harness.session)
        #expect(rows.count == 2)
        #expect(rows.allSatisfy {
            $0.modelId == SystemFaceAnalyzer.modelId && $0.embeddingDim == 0 && $0.embedding.isEmpty
        })
        #expect(try harness.clusters().map { $0.members?.count } == [2])
        _ = try await harness.analyze()
        #expect(harness.systemCalls == 1)
        #expect(try await harness.service.analyze(
            sessionId: harness.session, detectorPath: "", encoderPath: "", minPts: 3).status == "done")
        #expect(harness.systemCalls == 1)
        #expect(try harness.clusters().map { $0.members?.count } == [1, 1])
        try await harness.service.recluster(sessionId: harness.session, eps: 0.9, minPts: 3)
        #expect(harness.systemCalls == 1)
        #expect(try harness.clusters().map { $0.members?.count } == [1, 1])
    }

    @Test("System analysis clears observations for a missing photo without an analysis state")
    func systemClearsMissingLegacyObservation() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        #expect(try await harness.analyze().status == "done")
        try harness.faces.deleteAnalysisStateByPhoto(sessionId: harness.session, photoId: "one")
        try FileManager.default.removeItem(atPath: harness.paths[0])

        #expect(try await harness.analyze().status == "done")
        #expect(harness.systemCalls == 2)
        #expect(try harness.faces.getObservations(harness.session).map(\.photoId) == ["two"])
        #expect(try harness.clusters().map { $0.members?.count } == [1])
    }

    @Test("Automatic fallback replaces the whole model space and preserves confirmed identity")
    func fallbackPreservesIdentity() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        _ = try await harness.analyze()
        let original = try #require(harness.clusters().first)
        try harness.service.bindCluster(
            sessionId: harness.session, clusterId: original.id, roleName: "Confirmed Person", keywords: ["person"])
        let personId = try #require(harness.clusters().first?.matchedPersonId)
        #expect(try harness.people.getAllEmbeddings().isEmpty)
        harness.backend = .automatic
        harness.failSystemAnalysis = true
        try Data("modified".utf8).write(to: URL(fileURLWithPath: harness.paths[0]))

        let result = try await harness.analyze()
        #expect(result.status == "done")
        #expect(harness.systemCalls == 2)
        let clusters = try harness.clusters()
        #expect(clusters.first?.matchedPersonId == personId)
        #expect(clusters.first?.binding?.roleName == "Confirmed Person")
        #expect(clusters.first?.members?.count == 2)
        #expect(try harness.faces.getObservations(harness.session).allSatisfy {
            $0.modelId != SystemFaceAnalyzer.modelId && !$0.embedding.isEmpty
        })
    }

    @Test("Automatic uses system detection only and retains low-evidence faces for review")
    func fusionPersistsReviewEvidence() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        harness.backend = .automatic
        harness.systemOnly = true
        let result = try await harness.analyze()
        #expect(result.status == "done")
        #expect(harness.systemModes == [.detection])
        let observations = try harness.faces.getObservations(harness.session)
        #expect(observations.count == 2)
        #expect(observations.allSatisfy {
            FaceIdentityPolicy.modelSpace(analysisSignature: $0.analysisSignature) != ""
            && FaceIdentityPolicy.needsDetectorCorroboration(analysisSignature: $0.analysisSignature)
        })
        let clusters = try harness.clusters()
        #expect(clusters.count == 2)
        #expect(clusters.allSatisfy { $0.matchedPersonId == nil && $0.members?.count == 1 })
        let review = try harness.service.review(FaceReviewInput(sessionId: harness.session))
        #expect(review.items.allSatisfy { $0.flags.contains(.systemOnlyDetection) })
        #expect(review.items.count == 2)

        // A temporary native failure on a new file preserves reusable fused rows.
        let path = try writeTempFile(in: harness.directory, name: "three.jpg")
        try insertPhoto(harness.db, id: "three", sessionId: harness.session, filepath: path)
        harness.failSystemAnalysis = true
        harness.systemOnly = false
        _ = try await harness.analyze()
        let refreshed = try harness.faces.getObservations(harness.session)
        #expect(refreshed.count == 3)
        #expect(Set(observations.map(\.id)).isSubset(of: Set(refreshed.map(\.id))))
    }

    @Test("A partial native result falls back per photo and retries just that photo")
    func selectiveFallbackAndRetry() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        harness.backend = .fused
        harness.unavailableNativePhotos = ["one"]
        harness.nativeBoxes["two"] = [] // Successfully analyzed with no system detections.

        #expect(try await harness.analyze().status == "done")
        let old = try harness.faces.getObservations(harness.session)
        let one = try #require(old.first { $0.photoId == "one" })
        let two = try #require(old.first { $0.photoId == "two" })
        #expect(!one.analysisSignature.contains("systemDetection"))
        #expect(two.analysisSignature.contains("systemDetection"))

        harness.unavailableNativePhotos = []
        #expect(try await harness.analyze().status == "done")
        let refreshed = try harness.faces.getObservations(harness.session)
        #expect(harness.systemModes == [.detection, .detection])
        #expect(harness.systemRequests == [Set(["one", "two"]), Set(["one"])])
        #expect(refreshed.allSatisfy { $0.analysisSignature.contains("systemDetection") })
        #expect(refreshed.first { $0.photoId == "two" }?.id == two.id)
        #expect(refreshed.first { $0.photoId == "one" }?.id != one.id)
    }

    @Test("A completed grouping with no clusters is reused")
    func emptyGroupingIsCached() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        harness.backend = .visionCoreML
        harness.embeddings["two"] = [0, 1]
        _ = try await harness.analyze()
        #expect(try harness.clusters().isEmpty)
        var phases: [String] = []
        _ = try await harness.analyze { _, _, phase in phases.append(phase) }
        #expect(phases.last == "face.cached-clusters")
    }

    @Test("Only explicit fusion uses uniquely matched cached grouping hints", arguments: [
        "valid", "ambiguous", "failure", "automatic", "vision"
    ])
    func advisorySystemGrouping(mode: String) async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        harness.backend = mode == "automatic" ? .automatic : mode == "vision" ? .visionCoreML : .fused
        let photos = ["one", "two", "three", "four"]
        let vectors = splitIdentityVectors(diagonal: 0.66)
        harness.embeddings = Dictionary(uniqueKeysWithValues: zip(photos, vectors.map { $0.map(Double.init) }))
        for photo in photos.dropFirst(2) { try harness.addPhoto(photo) }
        if mode == "ambiguous" { harness.nativeBoxes["one"] = [Fixture.box, Fixture.box] }
        if mode == "failure" { harness.failGroupingHints = true }

        #expect(try await harness.analyze().status == "done")
        let expected: [SystemFaceAnalysisMode] = switch mode {
        case "vision": []
        case "automatic": [.detection]
        default: [.detection, .cachedGroupingHints]
        }
        #expect(harness.systemModes == expected)
        let clusters = try harness.clusters()
        #expect(clusters.count == (mode == "valid" ? 1 : 2))
        #expect(clusters.allSatisfy { $0.binding == nil && $0.matchedPersonId == nil })
        #expect(clusters.flatMap { $0.members ?? [] }.count == 4)
        #expect(try await harness.analyze().status == "done")
        #expect(harness.systemModes == expected)
    }

    @Test("Weak system detections remain in face review and are excluded from culling focus")
    func tentativeFacesDoNotEnterCulling() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        harness.backend = .fused
        harness.weakPhotos = ["one"]
        _ = try await harness.analyze()
        #expect(try harness.faces.faceBoxes(sessionId: harness.session, photoIds: ["one", "two"]).count == 2)
        let focusBoxes = try harness.faces.faceBoxes(
            sessionId: harness.session, photoIds: ["one", "two"], includeReviewCandidates: false)
        #expect(focusBoxes.map(\.photoId) == ["two"])
    }

    @Test("An existing weak candidate is rechecked without rebuilding unrelated groups")
    func weakReviewIsIncremental() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        harness.backend = .fused
        harness.weakPhotos = ["three"]
        harness.embeddings = ["three": [0, 1], "four": [0, 1], "five": [0, 1]]
        try harness.addPhoto("three")
        _ = try await harness.analyze()
        let old = try harness.clusters()
        let established = try #require(old.first { $0.members?.count == 2 })
        let pending = try #require(old.first { $0.members?.map(\.photoId) == ["three"] })
        try harness.addPhoto("four")
        try harness.addPhoto("five")
        _ = try await harness.analyze()
        let clusters = try harness.clusters()
        #expect(clusters.count == 2)
        #expect(clusters.first { $0.id == established.id }?.members?.map(\.id) == established.members?.map(\.id))
        #expect(!clusters.contains { $0.id == pending.id })
        #expect(clusters.contains { Set(($0.members ?? []).map(\.photoId)) == ["three", "four", "five"] })
    }

    @Test("A missed detection leaves its manual photo projection and can resolve again")
    func missedFaceKeepsConfirmation() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        try await harness.bindVisionGroup()
        harness.backend = .macOS
        harness.nativeBoxes["one"] = []
        #expect(try await harness.analyze().status == "done")
        let bound = try #require(harness.clusters().first { $0.binding != nil })
        let missed = try #require(bound.members?.first { $0.photoId == "one" })
        #expect(missed.observationId == nil)
        #expect(try harness.confirmedPhotos() == ["one", "two"])
        #expect(try FaceFeedbackRepo(connection: harness.db).list(sessionId: harness.session).count == 2)

        harness.backend = .visionCoreML
        _ = try await harness.analyze()
        let restored = try #require(harness.clusters().first { $0.binding != nil })
        #expect(restored.matchedPersonId == bound.matchedPersonId)
        #expect(restored.members?.filter { $0.observationId != nil }.count == 2)
        try FileManager.default.removeItem(atPath: harness.paths[0])
        _ = try await harness.analyze()
        #expect(try harness.confirmedPhotos() == ["two"])
    }

    @Test("An ambiguous old confirmation cannot be copied to two detected faces")
    func confirmationIsOneToOne() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        try await harness.bindVisionGroup()
        let left = [0.12, 0.15, 0.185, 0.26]
        let right = [0.245, 0.15, 0.185, 0.26]
        #expect(FaceIdentityPolicy.overlap(left, Fixture.box) >= 0.5)
        #expect(FaceIdentityPolicy.overlap(right, Fixture.box) >= 0.5)
        harness.backend = .macOS
        harness.nativeBoxes["one"] = [left, right]
        _ = try await harness.analyze()
        let clusters = try harness.clusters()
        let bound = try #require(clusters.first { $0.binding != nil })
        let members = (bound.members ?? []).filter { $0.photoId == "one" }
        #expect(members.count == 1 && members.first?.observationId == nil)
        let unassigned = clusters.filter { $0.binding == nil }.flatMap { $0.members ?? [] }
        #expect(unassigned.count == 2)
        #expect(unassigned.allSatisfy { $0.photoId == "one" && $0.observationId != nil })
    }

    @Test("Cross-workspace reuse publishes observations and cluster links together")
    func reusePublishesClusterLinks() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        try insertSession(harness.db, "source")
        for (index, path) in harness.paths.enumerated() {
            let photoId = index == 0 ? "one" : "two"
            let assetId = "shared-\(index)"
            try insertAssetFile(harness.db, id: assetId, normalizedPath: path)
            try insertPhoto(harness.db, id: "source-\(photoId)", sessionId: "source", filepath: path)
            _ = try harness.db.prepare("UPDATE photos SET asset_file_id = ? WHERE id IN (?, ?)")
                .run([.text(assetId), .text(photoId), .text("source-\(photoId)")])
        }
        harness.backend = .visionCoreML
        _ = try await harness.analyze()
        let original = try #require(harness.clusters().first)
        let initialLinks = (original.members ?? []).compactMap(\.observationId).sorted()
        #expect(initialLinks.count == 2)
        harness.backend = .fused
        _ = try await harness.service.analyze(sessionId: "source", detectorPath: "", encoderPath: "")

        let cancelled = try await harness.analyze { _, _, phase in
            if phase == "face.detect" { harness.service.cancel(sessionId: harness.session) }
        }
        #expect(cancelled.status == "cancelled")
        #expect(try harness.clusters().first?.members?.compactMap(\.observationId).sorted() == initialLinks)
        #expect(try harness.faces.getObservations(harness.session).map(\.id) == initialLinks)

        var phases: [String] = []
        #expect(try await harness.analyze { _, _, phase in phases.append(phase) }.status == "done")
        let refreshed = try harness.faces.getObservations(harness.session)
        let links = try #require(harness.clusters().first?.members).compactMap(\.observationId)
        #expect(phases.last == "face.done" && harness.systemCalls == 1)
        #expect(Set(links) == Set(refreshed.map(\.id)) && links.count == 2)
        #expect(refreshed.allSatisfy { $0.analysisSignature.contains("systemDetection") })
    }

    @Test("A cancelled system run preserves published observations and user confirmations")
    func cancellationPreservesSnapshot() async throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        _ = try await harness.analyze()
        let original = try #require(harness.clusters().first)
        try harness.service.bindCluster(
            sessionId: harness.session, clusterId: original.id, roleName: "Confirmed Person", keywords: [])
        let observations = try harness.faces.getObservations(harness.session).map(\.id)
        try Data("modified".utf8).write(to: URL(fileURLWithPath: harness.paths[0]))

        let result = try await harness.analyze { _, _, phase in
            if phase == "face.system-detect" { harness.service.cancel(sessionId: harness.session) }
        }
        #expect(result.status == "cancelled")
        #expect(try harness.faces.getObservations(harness.session).map(\.id) == observations)
        #expect(try harness.clusters().first?.binding?.roleName == "Confirmed Person")
    }

    @Test("Face cache removal targets the deleted workspace's index")
    func cacheRemoval() throws {
        let harness = try Fixture()
        defer { try? FileManager.default.removeItem(atPath: harness.directory) }
        let root = URL(fileURLWithPath: harness.directory, isDirectory: true)
        let selected = SystemFaceAnalyzer.workingDirectory(for: harness.session, under: root)
        let other = SystemFaceAnalyzer.workingDirectory(for: "other-workspace", under: root)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        harness.service.discardSystemFaceCache(sessionId: harness.session)
        #expect(!FileManager.default.fileExists(atPath: selected.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    private final class Fixture {
        let db: DBConnection
        let directory: String
        let paths: [String]
        let session: String
        let faces: FaceRepo
        let people: PersonRepo
        private(set) var systemCalls = 0
        private(set) var systemModes: [SystemFaceAnalysisMode] = []
        private(set) var systemRequests: [Set<String>?] = []
        private final class BackendSetting: Sendable {
            let value: Mutex<String?>

            init(_ storedValue: String?) {
                value = Mutex(storedValue)
            }
        }
        private let selection: BackendSetting
        var backend: FaceAnalysisBackend {
            get { selection.value.withLock { $0.flatMap(FaceAnalysisBackend.init(rawValue:)) ?? .defaultBackend } }
            set { selection.value.withLock { $0 = newValue.rawValue } }
        }
        var systemOnly = false
        var weakPhotos: Set<String> = []
        var embeddings: [String: [Double]] = [:]
        var nativeBoxes: [String: [[Double]]] = [:]
        var unavailableNativePhotos: Set<String> = []
        var failSystemAnalysis = false
        var failGroupingHints = false

        lazy var service = FaceKwService(
            photoRepo: PhotoRepo(connection: db), sessionRepo: SessionRepo(connection: db),
            faceRepo: faces, personRepo: people, connection: db,
            settings: ClosureSettingsReader { [selection] key in
                key == .faceAnalysisBackend ? selection.value.withLock { $0 } : nil
            },
            decodeProvider: { path, _ in
                Data(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent.utf8)
            },
            inferenceProvider: { [weak self] data, _, _ in
                data.map { bytes in
                    let photo = String(decoding: bytes, as: UTF8.self)
                    let weak = self?.systemOnly == true || self?.weakPhotos.contains(photo) == true
                    return FaceInferenceItem(observations: [
                        FaceInferenceObservation(
                            bbox: Self.box, confidence: 0.95, embedding: self?.embeddings[photo] ?? [1, 0],
                            quality: 0.9, detectionSource: weak ? .systemOnly : .vision)
                    ])
                }
            },
            systemFaceDirectory: URL(fileURLWithPath: directory),
            systemAnalyzer: { [weak self] assets, _, _, mode, requestedPhotoIds, cancelled, progress, _ in
                guard let self else { throw CancellationError() }
                systemCalls += 1
                systemModes.append(mode)
                systemRequests.append(requestedPhotoIds)
                if failSystemAnalysis || (mode == .cachedGroupingHints && failGroupingHints) {
                    throw SystemFaceAnalysisError.incompleteResult
                }
                progress?(assets.count, assets.count)
                if cancelled() { throw CancellationError() }
                return Dictionary(uniqueKeysWithValues: assets.filter {
                    requestedPhotoIds?.contains($0.photoId) != false && !unavailableNativePhotos.contains($0.photoId)
                }.map {
                    let boxes = nativeBoxes[$0.photoId] ?? [Self.box]
                    return ($0.photoId, boxes.map { SystemFace(bounds: $0, entityId: "opaque") })
                })
            }
        )

        static let box: [Double] = [0.15, 0.15, 0.25, 0.26]

        init(storedBackend: String? = FaceAnalysisBackend.macOS.rawValue) throws {
            selection = BackendSetting(storedBackend)
            let db = try makeTestDB()
            self.db = db
            directory = try makeTempDir(prefix: "gather-dual-face")
            session = try SessionRepo(connection: db).create(name: "Face test", source: "local").id
            faces = FaceRepo(connection: db)
            people = PersonRepo(connection: db)
            var paths: [String] = []
            for id in ["one", "two"] {
                let path = try writeTempFile(in: directory, name: "\(id).jpg")
                try insertPhoto(db, id: id, sessionId: session, filepath: path)
                paths.append(path)
            }
            self.paths = paths
        }

        func analyze(_ progress: FaceKwService.ProgressHandler? = nil) async throws -> FaceAnalysisResult {
            try await service.analyze(sessionId: session, detectorPath: "", encoderPath: "", onProgress: progress)
        }

        func clusters() throws -> [FaceClusterRow] {
            try faces.getClusters(session, includeMembers: true)
        }

        func addPhoto(_ id: String) throws {
            let path = try writeTempFile(in: directory, name: "\(id).jpg")
            try insertPhoto(db, id: id, sessionId: session, filepath: path)
        }

        func bindVisionGroup() async throws {
            backend = .visionCoreML
            _ = try await analyze()
            let cluster = try #require(clusters().first)
            try service.bindCluster(sessionId: session, clusterId: cluster.id, roleName: "Confirmed A", keywords: ["person"])
        }

        func confirmedPhotos() throws -> [String] {
            try db.prepare("SELECT photo_id FROM person_photos WHERE session_id = ? ORDER BY photo_id")
                .query([.text(session)]).compactMap { $0[0].textValue }
        }
    }
}
