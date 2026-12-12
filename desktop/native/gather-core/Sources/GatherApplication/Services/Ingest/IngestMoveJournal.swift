import CryptoKit
import Foundation
import GatherProtocol

enum MoveIngestTransition {
    case planSaved, replacementHeld, outputPublished, registered, sourceHeld, sourceRemoved
}

struct MoveFileProof: Codable, Equatable {
    let version: FileVersion
    let checksum: String
}

struct MoveArtifact: Codable {
    let source: String
    let proof: MoveFileProof
    /// Primary first, optional secondary second. Paths are fixed before publication.
    let destinations: [String]
}

struct MoveRecord: Codable {
    let photo: MoveArtifact
    let sidecar: MoveArtifact?
    let oldDestination: MoveFileProof?
    let wasPresent: Bool

    var artifacts: [MoveArtifact] { [photo] + (sidecar.map { [$0] } ?? []) }
    var target: String { photo.destinations[0] }
}

struct MoveManifest: Codable {
    static let format = 1
    let version: Int
    let operation: UUID
    let sourcePaths: [String]
    let options: IngestOptions
    let records: [MoveRecord]
    let directories: [MoveDirectoryProof]
    let initialResult: IngestResult
    /// Present only after registration and all applicable source cleanup have finished.
    /// These proofs cover the output directories needed to replay a completed operation.
    var completedDestinationDirectories: [MoveDirectoryProof]? = nil

    func ownedPath(for path: String, kind: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
        let name = ".gather-move-\(operation.uuidString.lowercased())-\(kind)-\(digest)"
        return (TSPath.dirname(path) as NSString).appendingPathComponent(name)
    }
}

extension MoveJournal {
    static func load(at url: URL) throws -> MoveManifest? {
        guard let version = try FileVersion.existing(at: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        try version.requireUnchanged(at: url.path)
        let manifest = try JSONValueCoding.decoder.decode(MoveManifest.self, from: data)
        guard manifest.version == MoveManifest.format else {
            throw MoveRecoveryError("Unsupported move journal version.")
        }
        try synchronize(url)
        return manifest
    }
}
