import Foundation
import GatherProtocol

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
            // Probe the first row beyond the bounded window. Without an edge
            // even a short (or empty) page is final. Read both queries from
            // the caller's snapshot so inserts cannot move the boundary.
            let whereCursor = cursor == nil ? "WHERE 1" : "WHERE p.rowid \(comparison) ?"
            let boundary = try connection.prepare("""
                SELECT p.rowid FROM photos p NOT INDEXED \(whereCursor)
                ORDER BY p.rowid \(direction) LIMIT 1 OFFSET ?
                """).get(cursorParams + [.int(Int64(limit * 8))])?[0].intValue
            let edge = boundary == nil ? "" : "AND p.rowid \(descending ? ">" : "<") ?"
            let params = cursorParams + (boundary.map { [DBValue.int($0)] } ?? [])
            let rows = try connection.prepare("""
                SELECT COALESCE(NULLIF(p.asset_id, ''), p.id) AS gid, p.rowid
                FROM photos p NOT INDEXED
                \(whereCursor) \(edge)
                  AND p.session_id = ? AND p.id <> '' AND \(PhotoVisibility.visiblePredicate())
                  AND NOT EXISTS (
                    SELECT 1 FROM photos earlier
                    WHERE earlier.session_id = p.session_id AND earlier.id <> ''
                      AND COALESCE(NULLIF(earlier.asset_id, ''), earlier.id) = COALESCE(NULLIF(p.asset_id, ''), p.id)
                      AND earlier.rowid < p.rowid
                      AND \(PhotoVisibility.visiblePredicate(alias: "earlier"))
                  )
                ORDER BY p.rowid \(direction)
                LIMIT ?
                """).query(params + [.text(sessionId), .int(Int64(limit))])
            if rows.count == limit || boundary == nil { return keys(rows) }
        }

        let having = cursor == nil ? "" : "HAVING MIN(p.rowid) \(comparison) ?"
        let rows = try connection.prepare("""
            SELECT COALESCE(NULLIF(p.asset_id, ''), p.id) AS gid, MIN(p.rowid) AS first_rowid
            FROM photos p
            WHERE p.session_id = ? AND p.id <> '' AND \(PhotoVisibility.visiblePredicate())
            GROUP BY gid
            \(having)
            ORDER BY first_rowid \(direction)
            LIMIT ?
            """).query([.text(sessionId)] + cursorParams + [.int(Int64(limit))])
        return keys(rows)
    }

    /// 先选资产再展开全部可见变体。整页只排一次序，避免分块拼接时晚到的
    /// 变体被排在后续块之前。把资产键作为一个参数传入，页宽不受绑定数限制。
    static func expand(
        _ keys: [Key], connection: DBConnection, sessionId: String, descending: Bool = false
    ) throws -> (rows: [PhotoPageRow], cursor: Int64?) {
        guard let last = keys.last else { return ([], nil) }
        let selection = String(decoding: try RepoJSONCoding.encoder.encode(keys.map(\.gid)), as: UTF8.self)
        let rows = try connection.prepare("""
            SELECT \(PhotoRepo.photoPageColumns)
            FROM json_each(?) selected CROSS JOIN photos p
            WHERE p.session_id = ? AND p.id <> '' AND COALESCE(NULLIF(p.asset_id, ''), p.id) = selected.value
              AND \(PhotoVisibility.visiblePredicate())
            ORDER BY p.rowid \(descending ? "DESC" : "ASC")
            """).queryMapped([.text(selection), .text(sessionId)]) { try PhotoPageRow(row: $0) }
        return (rows, last.firstRowid)
    }

    private static func keys(_ rows: [DBRow]) -> [Key] {
        rows.map { (gid: $0[0].textValue ?? "", firstRowid: $0[1].intValue ?? 0) }
    }
}
