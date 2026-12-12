import Foundation

/// The import-order cursor is the first visible row of each logical asset.
enum VisibleAssetPageKeys {
    static let windowLimit = 800
    typealias Key = (gid: String, firstRowid: Int64)

    static func page(
        connection: DBConnection, sessionId: String, after cursor: Int64?,
        limit: Int, descending: Bool = false, inclusive: Bool = false
    ) throws -> [Key] {
        guard limit > 0 else { return [] }
        let comparison = (descending ? "<" : ">") + (inclusive ? "=" : "")
        let direction = descending ? "DESC" : "ASC"
        let cursorParams = cursor.map { [DBValue.int($0)] } ?? []
        if limit <= windowLimit {
            // Walk a bounded rowid window. The earlier-variant lookup uses the
            // session/asset expression index. A short page falls back to the
            // exact aggregate for sparse sessions and asset-heavy windows.
            let whereCursor = cursor == nil ? "" : "AND p.rowid \(comparison) ?"
            let rows = try connection.prepare("""
                WITH nearby AS MATERIALIZED (
                  SELECT p.rowid AS first_rowid, p.session_id, p.archived_at,
                         COALESCE(NULLIF(p.asset_id, ''), p.id) AS gid
                  FROM photos p NOT INDEXED
                  WHERE p.id IS NOT NULL \(whereCursor)
                  ORDER BY p.rowid \(direction)
                  LIMIT ?
                )
                SELECT n.gid, n.first_rowid
                FROM nearby n
                WHERE n.session_id = ? AND \(PhotoVisibility.visiblePredicate(alias: "n"))
                  AND NOT EXISTS (
                    SELECT 1 FROM photos earlier
                    WHERE earlier.session_id = n.session_id AND earlier.id IS NOT NULL
                      AND COALESCE(NULLIF(earlier.asset_id, ''), earlier.id) = n.gid
                      AND earlier.rowid < n.first_rowid
                      AND \(PhotoVisibility.visiblePredicate(alias: "earlier"))
                  )
                ORDER BY n.first_rowid \(direction)
                LIMIT ?
                """).query(cursorParams + [.int(Int64(limit * 8)), .text(sessionId), .int(Int64(limit))])
            if rows.count == limit { return keys(rows) }
        }

        let having = cursor == nil ? "" : "HAVING MIN(p.rowid) \(comparison) ?"
        let rows = try connection.prepare("""
            SELECT COALESCE(NULLIF(p.asset_id, ''), p.id) AS gid, MIN(p.rowid) AS first_rowid
            FROM photos p
            WHERE p.session_id = ? AND p.id IS NOT NULL AND \(PhotoVisibility.visiblePredicate())
            GROUP BY gid
            \(having)
            ORDER BY first_rowid \(direction)
            LIMIT ?
            """).query([.text(sessionId)] + cursorParams + [.int(Int64(limit))])
        return keys(rows)
    }

    private static func keys(_ rows: [DBRow]) -> [Key] {
        rows.map { (gid: $0[0].textValue ?? "", firstRowid: $0[1].intValue ?? 0) }
    }
}
