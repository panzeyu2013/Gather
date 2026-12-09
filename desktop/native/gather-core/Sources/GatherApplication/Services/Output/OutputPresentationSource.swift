import Foundation
import GatherProtocol

extension OutputService {
    /// 展示元数据：顺序与 outputs 一致；失败/缺行降级为空字段并计入 metadataMissing。
    func loadPresentations(
        sessionId: String,
        outputs: [(photoId: String, url: URL, name: String)],
        errors: inout [String]
    ) -> OutputPresentationSnapshot {
        guard !outputs.isEmpty else { return OutputPresentationSnapshot() }
        let snapshot: OutputPresentationSnapshot
        do {
            snapshot = try presentationSource.presentations(
                sessionId: sessionId, photoIds: outputs.map(\.photoId))
        } catch {
            // 取数失败不是交付失败：元数据只是"锦上添花"，成片已经写盘。
            errors.append("presentation: " + String(describing: error))
            GatherLogger.log("output presentation source failed", level: .warn)
            return OutputPresentationSnapshot(
                items: outputs.map {
                    DeliveryPresentationItem(
                        photoId: $0.photoId, filePath: $0.url.path, filename: $0.url.lastPathComponent)
                },
                metadataMissing: outputs.count)
        }
        return OutputPresentationSnapshot(
            items: Self.merge(outputs: outputs, presentations: snapshot),
            metadataMissing: snapshot.metadataMissing)
    }

    /// 把"真正写出的成片"与展示元数据合成一张表：成品名/路径以写盘结果为准。
    ///
    /// Wave2：展示用的 filename 一律取**裸文件名**（子目录不进 caption/画廊标题；
    /// manifest 的审计路径另用 relativeOutputName）。
    private static func merge(
        outputs: [(photoId: String, url: URL, name: String)],
        presentations: OutputPresentationSnapshot
    ) -> [DeliveryPresentationItem] {
        var byId: [String: DeliveryPresentationItem] = [:]
        for item in presentations.items { byId[item.photoId] = item }
        return outputs.map { output in
            guard var item = byId[output.photoId] else {
                return DeliveryPresentationItem(
                    photoId: output.photoId, filePath: output.url.path,
                    filename: output.url.lastPathComponent)
            }
            item.photoId = output.photoId
            item.filePath = output.url.path
            item.filename = output.url.lastPathComponent
            return item
        }
    }
}
