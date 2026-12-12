// Capture One handoff data shared by the culling controls and the host bridge.
import Foundation
import GatherProtocol

package struct CaptureOneHandoffDocument: Equatable, Identifiable, Sendable {
    package let scriptID: String
    package let name: String
    package let path: String

    package static func bindingKey(sessionId: String) -> String {
        "gather.captureOneHandoff.document.\(sessionId)"
    }

    // Capture One can expose the same internal identifier for copies of a catalog.
    // Length-prefix it so the stored identity is an unambiguous ID/path pair.
    package var id: String {
        let identifier = scriptID.hasPrefix("/") ? ScanPath.canonical(scriptID) : scriptID
        let location = path.hasPrefix("/") ? ScanPath.canonical(path) : path
        return "\(identifier.utf8.count):\(identifier)\(location)"
    }

    package init(scriptID: String, name: String, path: String) {
        self.scriptID = scriptID
        self.name = name
        self.path = path
    }
}

package struct CaptureOneHandoffVariant: Equatable, Identifiable, Sendable {
    package let id: String
    package let path: String
    package let position: Int
    package let rating: Int
    package let colorTag: Int
    package let picked: Bool

    package init(id: String, path: String, position: Int, rating: Int, colorTag: Int, picked: Bool) {
        self.id = id
        self.path = path
        self.position = position
        self.rating = rating
        self.colorTag = colorTag
        self.picked = picked
    }
}

package struct CaptureOneHandoffPreview: Equatable, Sendable {
    package let collectionID: String
    package let collectionName: String
    // One entry per requested photo, in request order.
    package let variants: [[CaptureOneHandoffVariant]]

    package init(collectionID: String, collectionName: String, variants: [[CaptureOneHandoffVariant]]) {
        self.collectionID = collectionID
        self.collectionName = collectionName
        self.variants = variants
    }

    func targets(
        for photos: [C1VariantWritebackItem],
        choices: [Int: String]
    ) -> [CaptureOneHandoffTarget] {
        guard photos.count == variants.count else { return [] }
        return photos.indices.compactMap { index in
            let candidates = variants[index]
            let variant = candidates.count == 1
                ? candidates.first
                : candidates.first { $0.id == choices[index] }
            return variant.map { CaptureOneHandoffTarget(photo: photos[index], variant: $0) }
        }
    }
}

package struct CaptureOneHandoffTarget: Equatable, Sendable {
    package let photo: C1VariantWritebackItem
    package let variant: CaptureOneHandoffVariant
}

package enum CaptureOneHandoffAction: Equatable, Sendable {
    case writeJudgements
    case createAlbum(name: String)
}

package enum CaptureOneHandoffResult: Equatable, Sendable {
    case judgements(written: Int, unconfirmedPaths: [String])
    case album(name: String, matched: Int, companions: Int, selectionConfirmed: Bool)
}

@MainActor
package protocol CaptureOneHandoffBridging: AnyObject {
    func handoffDocuments() async throws -> [CaptureOneHandoffDocument]
    func previewHandoff(document: CaptureOneHandoffDocument, paths: [String]) async throws -> CaptureOneHandoffPreview
    func performHandoff(
        document: CaptureOneHandoffDocument,
        collectionID: String,
        targets: [CaptureOneHandoffTarget],
        action: CaptureOneHandoffAction
    ) async throws -> CaptureOneHandoffResult
}

extension CullingViewModel {
    func captureOneHandoffItems(keptOnly: Bool) async throws -> [C1VariantWritebackItem] {
        if !keptOnly, variantWritebackCrossPageCount == 0 {
            return variantWritebackItems
        }

        let filters = keptOnly ? CullingFilters(pickStates: [.picked]) : nil
        var remaining = selectedPhotoIds
        var items: [C1VariantWritebackItem] = []
        var seenPaths = Set<String>()
        var cursor: CullingPageCursor?
        repeat {
            try Task.checkCancellation()
            let query = try CullingPageQuery(
                sessionId: sessionId,
                scope: keptOnly ? .filtered : .all,
                filters: filters,
                cursor: cursor,
                limit: 500)
            let batch = try await cullingAPI.page(query)
            let assets = keptOnly
                ? batch.assets.filter { $0.state.pickState == .picked }
                : batch.assets.filter { remaining.remove($0.photo.id) != nil }
            items.append(contentsOf: Self.c1WritebackItems(from: assets, seenPaths: &seenPaths))
            if !keptOnly, remaining.isEmpty { break }
            cursor = batch.nextCursor
        } while cursor != nil

        if !keptOnly, !remaining.isEmpty {
            throw CommandError.localized("部分选中照片已不在工作区，请重新选择。")
        }
        return items
    }
}
