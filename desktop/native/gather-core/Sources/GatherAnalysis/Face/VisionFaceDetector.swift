#if canImport(Vision)
import CoreGraphics
import Foundation
import Vision

public enum FaceDetectionSource: String, Codable, Sendable {
    case vision
    case both
    case systemOnly
}

struct VisionFaceDetection {
    let image: CGImage
    let observation: VNFaceObservation
    /// Vision coordinates in the whole source image.
    let sourceBox: CGRect
    var source: FaceDetectionSource = .vision
}

enum VisionFaceDetector {
    /// Run the full image first. Overlapping tiles recover small faces in high-resolution
    /// scenes when the full image misses them or yields a small-face detection.
    static func detect(
        image: CGImage, confidence: Double, nmsThreshold: Double, limit: Int,
        systemFaces: [SystemFace], handler: VNImageRequestHandler,
        makeTileHandler: (CGImage) -> VNImageRequestHandler
    ) throws -> [VisionFaceDetection] {
        try Task.checkCancellation()
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        var candidates = try observations(using: handler)
            .filter { Double($0.confidence) >= confidence }
            .map { VisionFaceDetection(image: image, observation: $0, sourceBox: $0.boundingBox) }

        let smallFace = candidates.contains {
            min($0.sourceBox.width * width, $0.sourceBox.height * height) < 96
        }
        if min(width, height) >= 960, max(width, height) >= 1600, candidates.isEmpty || smallFace {
            let tileWidth = (width * 0.6).rounded(.up)
            let tileHeight = (height * 0.6).rounded(.up)
            for y in [0, height - tileHeight] {
                for x in [0, width - tileWidth] {
                    try Task.checkCancellation()
                    let region = CGRect(x: x, y: y, width: tileWidth, height: tileHeight)
                    guard let tile = image.cropping(to: region),
                          let faces = (try? autoreleasepool {
                              try observations(using: makeTileHandler(tile))
                          }) else { continue }
                    for face in faces where Double(face.confidence) >= confidence {
                        let box = face.boundingBox
                        // Skip results cut by an interior tile edge. The overlap usually
                        // gives the face a full view in the adjacent tile.
                        if (x > 0 && box.minX < 0.02) || (x + tileWidth < width && box.maxX > 0.98)
                            || (y > 0 && box.maxY > 0.98) || (y + tileHeight < height && box.minY < 0.02) {
                            continue
                        }
                        let sourceBox = CGRect(
                            x: (x + box.minX * tileWidth) / width,
                            y: (height - y - tileHeight + box.minY * tileHeight) / height,
                            width: box.width * tileWidth / width, height: box.height * tileHeight / height)
                        candidates.append(VisionFaceDetection(image: tile, observation: face, sourceBox: sourceBox))
                    }
                }
            }
        }

        // Confidence and pixel support determine which duplicate survives and which
        // faces reach the per-image inference budget.
        candidates.sort { a, b in
            if a.observation.confidence != b.observation.confidence {
                return a.observation.confidence > b.observation.confidence
            }
            return a.sourceBox.width * a.sourceBox.height > b.sourceBox.width * b.sourceBox.height
        }
        let overlapLimit = min(1, max(0, nmsThreshold))
        var selected: [VisionFaceDetection] = []
        for candidate in candidates {
            guard selected.allSatisfy({
                FaceQuality.intersectionOverUnion($0.sourceBox, candidate.sourceBox) <= overlapLimit
            }) else { continue }
            selected.append(candidate)
            if selected.count == limit { break }
        }
        return try mergeSystemDetections(systemFaces, with: selected, in: image, limit: limit, handler: handler)
    }

    private static func mergeSystemDetections(
        _ systemFaces: [SystemFace], with vision: [VisionFaceDetection], in image: CGImage, limit: Int,
        handler: VNImageRequestHandler
    ) throws -> [VisionFaceDetection] {
        let systemBoxes = systemFaces.compactMap { face -> CGRect? in
            let box = face.bounds
            guard box.count == 4, box.allSatisfy(\.isFinite), box[2] > 0, box[3] > 0 else { return nil }
            let rectangle = CGRect(x: box[0], y: 1 - box[1] - box[3], width: box[2], height: box[3])
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            return rectangle.isEmpty || rectangle.isNull ? nil : rectangle
        }
        guard !systemBoxes.isEmpty else { return vision }
        let association = associate(vision: vision.map(\.sourceBox), system: systemBoxes)
        var result = vision
        for index in association.agreement { result[index].source = .both }

        // Keep Vision's box and landmarks when the two sources agree. Only new boxes
        // require a separate landmark request. The limit applies to the union.
        var extra: [CGRect] = []
        let budget = limit - result.count
        for box in association.unmatched where extra.count < budget {
            if extra.allSatisfy({ associationScore($0, box) == nil }) { extra.append(box) }
        }
        guard !extra.isEmpty else { return result }
        try Task.checkCancellation()

        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequest.currentRevision
        let seeds = extra.map { VNFaceObservation(requestRevision: request.revision, boundingBox: $0) }
        request.inputFaceObservations = seeds
        let refined = (try? handler.perform([request])) != nil ? request.results ?? [] : []
        try Task.checkCancellation()
        for (index, box) in extra.enumerated() {
            let best = refined
                .filter { $0.landmarks != nil }
                .compactMap { observation in
                    associationScore(observation.boundingBox, box).map { (observation, $0) }
                }.max { $0.1 < $1.1 }
            result.append(VisionFaceDetection(
                image: image, observation: best?.0 ?? seeds[index], sourceBox: box, source: .systemOnly))
        }
        return result
    }

    /// Resolve the same physical face once. A box compatible with a Vision detection
    /// is consumed even if another system box supplied the best one-to-one agreement.
    static func associate(vision: [CGRect], system: [CGRect]) -> (agreement: Set<Int>, unmatched: [CGRect]) {
        var pairs: [(vision: Int, system: Int, score: Double)] = []
        var overlappingSystem = Set<Int>()
        for (systemIndex, systemBox) in system.enumerated() {
            for (visionIndex, visionBox) in vision.enumerated() {
                guard let score = associationScore(visionBox, systemBox) else { continue }
                pairs.append((visionIndex, systemIndex, score))
                overlappingSystem.insert(systemIndex)
            }
        }
        var agreement = Set<Int>()
        var usedSystem = Set<Int>()
        for pair in pairs.sorted(by: {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.vision != $1.vision { return $0.vision < $1.vision }
            return $0.system < $1.system
        }) where !agreement.contains(pair.vision) && !usedSystem.contains(pair.system) {
            agreement.insert(pair.vision)
            usedSystem.insert(pair.system)
        }
        return (agreement, system.enumerated().compactMap { overlappingSystem.contains($0.offset) ? nil : $0.element })
    }

    private static func associationScore(_ lhs: CGRect, _ rhs: CGRect) -> Double? {
        let width = min(lhs.width, rhs.width)
        let height = min(lhs.height, rhs.height)
        guard width > 0, height > 0, abs(lhs.midX - rhs.midX) <= 0.30 * width,
              abs(lhs.midY - rhs.midY) <= 0.30 * height else { return nil }
        let iou = FaceQuality.intersectionOverUnion(lhs, rhs)
        if iou >= 0.45 { return iou }
        // Media Intelligence may emit a noticeably tighter box than Vision.
        let intersection = lhs.intersection(rhs)
        guard iou >= 0.32, !intersection.isNull else { return nil }
        let smallerArea = min(lhs.width * lhs.height, rhs.width * rhs.height)
        return intersection.width * intersection.height >= 0.85 * smallerArea ? iou : nil
    }

    private static func observations(using handler: VNImageRequestHandler) throws -> [VNFaceObservation] {
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequest.currentRevision
        do {
            try handler.perform([request])
        } catch {
            throw FaceEncoderError.visionRequestFailed(error.localizedDescription)
        }
        return request.results ?? []
    }
}
#endif
