import Foundation

/// Freshness for the group sets published by Duplicate and Navigation, including empty sets.
public struct GroupAnalysisRepo: Sendable {
    enum Kind: String {
        case duplicates
        case navigation
    }

    private let connection: DBConnection

    public init(connection: DBConnection) {
        self.connection = connection
    }

    func indexSeq(sessionId: String) throws -> Int? {
        try connection.prepare("SELECT index_seq FROM sessions WHERE id = ?")
            .get([.text(sessionId)])?[0].intValue.map(Int.init)
    }

    func currentFingerprint(sessionId: String, kind: Kind) throws -> String? {
        try connection.prepare("""
            SELECT a.fingerprint FROM group_analysis_state a
            JOIN sessions s ON s.id = a.session_id AND s.index_seq = a.index_seq
            WHERE a.session_id = ? AND a.kind = ?
            """).get([.text(sessionId), .text(kind.rawValue)])?[0].textValue
    }

    /// Legacy groups can still be displayed. A known older catalog revision is excluded.
    static func readableGroups(_ kind: Kind, session: String) -> String {
        """
        NOT EXISTS (
            SELECT 1 FROM group_analysis_state gas
            JOIN sessions gs ON gs.id = gas.session_id
            WHERE gas.kind = '\(kind.rawValue)' AND gas.session_id = \(session)
              AND gas.index_seq != gs.index_seq
        )
        """
    }

    /// Triage honors the latest successful duplicate scan, including a manually chosen
    /// Hamming threshold. The workflow uses its default only when a new scan is needed.
    public func hasCurrentDuplicates(sessionId: String) throws -> Bool {
        try currentFingerprint(sessionId: sessionId, kind: .duplicates) != nil
    }

    /// Call in the same transaction as the replacement of the groups.
    func publish(sessionId: String, kind: Kind, indexSeq: Int, fingerprint: String) throws {
        let changed = try connection.prepare("""
            INSERT INTO group_analysis_state(session_id, kind, index_seq, fingerprint)
            SELECT id, ?, index_seq, ? FROM sessions WHERE id = ? AND index_seq = ?
            ON CONFLICT(session_id, kind) DO UPDATE SET
                index_seq = excluded.index_seq, fingerprint = excluded.fingerprint
            """).run([.text(kind.rawValue), .text(fingerprint), .text(sessionId), .int(Int64(indexSeq))])
        guard changed == 1 else { throw GroupAnalysisInputsChanged() }
    }
}

public struct GroupAnalysisInputsChanged: Error, CustomStringConvertible {
    public init() {}

    public var description: String { "The catalog changed during group analysis. Retry on the current catalog." }
}
