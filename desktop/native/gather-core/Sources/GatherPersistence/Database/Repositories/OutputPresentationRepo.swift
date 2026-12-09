import Foundation
import GatherProtocol

/// 导出展示投影。数据库行在仓储边界转换成画廊和联系表共用的值类型。
public struct OutputPresentationRepo: OutputPresentationSource {
    private let connection: DBConnection

    public init(connection: DBConnection) {
        self.connection = connection
    }

    public func presentations(sessionId: String, photoIds: [String]) throws -> OutputPresentationSnapshot {
        var byId: [String: (item: DeliveryPresentationItem, foundMetadata: Bool)] = [:]
        byId.reserveCapacity(photoIds.count)
        for chunk in photoIds.chunked(by: 800) {
            let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
            var values: [DBValue?] = [.text(sessionId)]
            values.append(contentsOf: chunk.map { .text($0) })
            let rows = try connection.prepare("""
                SELECT p.id,
                       pmc.rating, pmc.label, pmc.keywords, pmc.date_taken,
                       pmc.width, pmc.height,
                       cd.decision, t.verdict,
                       pmc.iptc_json, pmc.id
                FROM photos p
                LEFT JOIN photo_metadata_cache pmc ON pmc.photo_id = p.id AND pmc.session_id = p.session_id
                LEFT JOIN culling_decisions cd
                       ON cd.photo_id = p.id AND cd.session_id = p.session_id
                LEFT JOIN triage_suggestions t ON t.photo_id = p.id AND t.session_id = p.session_id
                WHERE p.session_id = ? AND p.id IN (\(placeholders))
              """).query(values)
            for row in rows {
                let item = Self.decode(row)
                byId[item.photoId] = (item, row[10].intValue != nil)
            }
        }
        var missing = 0
        let items = photoIds.map { id in
            if byId[id]?.foundMetadata != true { missing += 1 }
            return byId[id]?.item ?? DeliveryPresentationItem(photoId: id, filename: "")
        }
        return OutputPresentationSnapshot(items: items, metadataMissing: missing)
    }

    private static func decode(_ row: DBRow) -> DeliveryPresentationItem {
        let descriptive: DescriptiveMetadata
        do {
            descriptive = try JSONValue.parse(row[9].textValue ?? "{}").decode(DescriptiveMetadata.self)
        } catch {
            descriptive = DescriptiveMetadata()
        }
        let keywords: [String]
        do {
            keywords = try JSONValue.parse(row[3].textValue ?? "[]").arrayValue ?? []
        } catch {
            keywords = []
        }
        let pick: PickState = switch row[7].textValue {
        case "keep": .picked
        case "reject": .rejected
        default: .unreviewed
        }
        let label = row[2].textValue ?? ""
        return DeliveryPresentationItem(
            photoId: row[0].textValue ?? "", filename: "",
            title: descriptive.title?.isEmpty == false ? descriptive.title : nil,
            caption: descriptive.caption?.isEmpty == false ? descriptive.caption : nil,
            rating: Int(row[1].intValue ?? 0),
            label: label.caseInsensitiveCompare("None") == .orderedSame ? "" : label,
            pick: pick, keywords: keywords,
            triageVerdict: row[8].textValue.flatMap(TriageVerdict.init(rawValue:)),
            captureTime: row[4].textValue,
            pixelWidth: Int(row[5].intValue ?? 0), pixelHeight: Int(row[6].intValue ?? 0))
    }
}
