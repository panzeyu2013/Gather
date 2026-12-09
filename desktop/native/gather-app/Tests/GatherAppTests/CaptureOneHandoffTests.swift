// Regression coverage for exact Capture One document and variant handoff.
import Testing
import GatherProtocol
@testable import GatherHost
@testable import GatherUI

@Suite("Capture One document and variant handoff")
struct CaptureOneHandoffTests {
    private let document = CaptureOneHandoffDocument(
        scriptID: "target-session", name: "Shoot", path: "/shoot")
    private let photo = C1VariantWritebackItem(
        photoPath: "/shoot/portrait.raw", rating: 4, colorTag: 1, pick: true)

    @Test("Catalog copies with identical script IDs stay distinct")
    func distinguishesDocumentsByIdentity() async throws {
        let bridge = CaptureOneBridge(appleScriptRunner: { script in
            if script == CaptureOneBridge.processProbeScript { return "Capture One\n" }
            return "DOCUMENTS\ntarget-session\tShoot\t/old\ntarget-session\tShoot\t/shoot\nEND\n"
        })
        let docs = try await bridge.handoffDocuments()
        #expect(docs.map(\.path) == ["/old", "/shoot"])
        #expect(docs[0].scriptID == docs[1].scriptID)
        #expect(docs[0].id != docs[1].id)

        let lexical = CaptureOneHandoffDocument(scriptID: "/tmp/Shoot", name: "Shoot", path: "/tmp")
        let resolved = CaptureOneHandoffDocument(scriptID: "/private/tmp/Shoot", name: "Shoot", path: "/private/tmp")
        #expect(lexical.id == resolved.id)
    }

    @Test("A shared original path requires an explicit choice between variants")
    func requiresChoiceForMultipleVariants() async throws {
        let bridge = CaptureOneBridge(appleScriptRunner: { script in
            if script == CaptureOneBridge.processProbeScript { return "Capture One" }
            #expect(script.contains("every document whose id is gaDocumentID"))
            #expect(script.contains("target-session"))
            #expect(!script.contains("current document"))
            return """
            PREVIEW\tcollection-1\tAll Images
            1\tvariant-a\t/shoot/portrait.raw\t1\t2\t0\t1
            1\tvariant-b\t/shoot/portrait.raw\t2\t3\t4\t0
            END

            """
        })
        let preview = try await bridge.previewHandoff(document: document, paths: [photo.photoPath, "/shoot/missing.raw"])
        let photos = [photo, C1VariantWritebackItem(photoPath: "/shoot/missing.raw", rating: 3, colorTag: 0, pick: true)]
        #expect(preview.variants.map(\.count) == [2, 0])
        #expect(preview.targets(for: photos, choices: [:]).isEmpty)
        #expect(preview.targets(for: photos, choices: [0: "variant-a"]).first?.variant.id == "variant-a")
        #expect(preview.targets(for: photos, choices: [0: "variant-b"]).first?.variant.id == "variant-b")
    }

    @Test("Preview can match Capture One's equivalent macOS path spelling")
    func matchesPathAlias() async throws {
        let path = "/tmp/shoot/portrait.raw"
        let bridge = CaptureOneBridge(appleScriptRunner: { script in
            if script == CaptureOneBridge.processProbeScript { return "Capture One" }
            #expect(script.contains("/tmp/shoot/portrait.raw"))
            #expect(script.contains("/private/tmp/shoot/portrait.raw"))
            return "PREVIEW\tcollection-1\tCapture\n1\t1\t/private/tmp/shoot/portrait.raw\t1\t0\t0\t1\nEND\n"
        })
        let preview = try await bridge.previewHandoff(document: document, paths: [path])
        #expect(preview.variants.first?.first?.path == "/private/tmp/shoot/portrait.raw")
    }

    @Test("Session variant IDs can repeat across two originals")
    func scopesVariantIDsToTheirOriginal() async throws {
        let otherPath = "/shoot/other.raw"
        let bridge = CaptureOneBridge(appleScriptRunner: { script in
            if script == CaptureOneBridge.processProbeScript { return "Capture One" }
            if script.contains("PREVIEW") {
                return "PREVIEW\tcollection-1\tCapture\n1\t1\t/shoot/portrait.raw\t1\t0\t0\t1\n"
                    + "2\t1\t/shoot/other.raw\t1\t0\t0\t1\nEND\n"
            }
            return "ALBUM\t2\t0\ttrue\n"
        })
        let other = C1VariantWritebackItem(photoPath: otherPath, rating: 4, colorTag: 0, pick: true)
        let preview = try await bridge.previewHandoff(document: document, paths: [photo.photoPath, otherPath])
        let targets = preview.targets(for: [photo, other], choices: [:])
        #expect(targets.map(\.variant.id) == ["1", "1"])
        let result = try await bridge.performHandoff(
            document: document, collectionID: preview.collectionID, targets: targets, action: .createAlbum(name: "Picks"))
        #expect(result == .album(name: "Picks", matched: 2, companions: 0, selectionConfirmed: true))
    }

    @Test("Writes use the bound document, collection, and chosen variant with readback")
    func writesExactTarget() async throws {
        let bridge = CaptureOneBridge(appleScriptRunner: { script in
            if script == CaptureOneBridge.processProbeScript { return "Capture One" }
            #expect(script.contains("target-session"))
            #expect(script.contains("collection-1"))
            #expect(script.contains("variant-b"))
            #expect(script.contains("if (id of gaTarget as text) is not"))
            #expect(script.contains("if rating of gaTarget is (item 3 of gaRow)"))
            #expect(!script.contains("current document"))
            #expect(!script.contains("reload metadata"))
            return "WRITTEN\n1\nEND\n"
        })
        let result = try await bridge.performHandoff(
            document: document, collectionID: "collection-1", targets: [target()], action: .writeJudgements)
        #expect(result == .judgements(written: 1, unconfirmedPaths: []))
    }

    @Test("A document or variant change stops the handoff", arguments: ["document", "collection", "variant", "judgement"])
    func refusesStalePreflight(reason: String) async throws {
        let bridge = CaptureOneBridge(appleScriptRunner: { script in
            if script == CaptureOneBridge.processProbeScript { return "Capture One" }
            return "ERROR\t\(reason)\n"
        })
        await #expect(throws: CommandError.self) {
            _ = try await bridge.performHandoff(
                document: document, collectionID: "collection-1", targets: [target()], action: .writeJudgements)
        }
    }

    @Test("An album adds variant references and checks exact membership on retries")
    func verifiesAlbumMembership() async throws {
        let bridge = CaptureOneBridge(appleScriptRunner: { script in
            if script == CaptureOneBridge.processProbeScript { return "Capture One" }
            #expect(script.contains("make new collection at end of collections of gaDocument"))
            #expect(script.contains("add inside gaAlbum variants gaTargets"))
            #expect(script.contains("path of parent image of gaMember"))
            #expect(script.contains("id of gaMember"))
            #expect(script.contains("if not gaCreated and not gaComplete"))
            #expect(script.contains("position of gaMember"))
            #expect(script.contains("albumVariants"))
            #expect(!script.contains("move inside"))
            #expect(script.contains("select gaDocument variants gaAlbumTargets"))
            return "ALBUM\t1\t1\ttrue\n"
        })
        let result = try await bridge.performHandoff(
            document: document, collectionID: "collection-1", targets: [target()], action: .createAlbum(name: "Gather Picks"))
        #expect(result == .album(name: "Gather Picks", matched: 1, companions: 1, selectionConfirmed: true))
    }

    @Test("A malformed report cannot confirm a write or silently omit a photo")
    func refusesIncompleteWriteReceipt() async throws {
        let bridge = CaptureOneBridge(appleScriptRunner: { script in
            if script == CaptureOneBridge.processProbeScript { return "Capture One" }
            return "WRITTEN\nEND\n"
        })
        await #expect(throws: CaptureOneBridgeError.self) {
            _ = try await bridge.performHandoff(
                document: document, collectionID: "collection-1", targets: [target()], action: .writeJudgements)
        }
    }

    private func target() -> CaptureOneHandoffTarget {
        CaptureOneHandoffTarget(photo: photo, variant: CaptureOneHandoffVariant(
            id: "variant-b", path: photo.photoPath, position: 2, rating: 3, colorTag: 4, picked: false))
    }
}
