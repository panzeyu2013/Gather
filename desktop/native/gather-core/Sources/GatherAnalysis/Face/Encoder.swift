// Swift 人脸编码：Vision 检测、五点几何对齐与采集质量 → SFace CoreML 身份特征。
// 默认模型随应用离线分发；自定义 CoreML 模型必须满足 112×112 图像输入契约。
// 运行时规格包含权重、预处理和版本；换模型必须重编码，不能混用向量空间。
// VisionFeaturePrintEmbedder 仅用于旧方案基准对照。

#if canImport(Vision)
import Foundation
import Vision
import CoreGraphics

/// 单张人脸的编码结果（对齐 TS FaceInferenceObservation）。
public struct FaceEncodeResult: Equatable, Sendable {
    /// 归一化 x, y, width, height（左上原点）。
    public let bbox: [Double]
    public let confidence: Double
    /// L2 归一化身份 embedding（内置 SFace 为 128 维；自定义模型以实际为准）。
    public let embedding: [Double]
    /// 综合质量 [0,1]（FaceQuality.composite）。
    public let quality: Double
    /// bbox 短边像素（PhotoPrism FACE_SIZE 同义）。
    public let faceSizePx: Double
    /// 头部滚转角（度）；关键点缺失时为 0。
    public let rollDegrees: Double
    /// Vision 人脸采集质量（0..1）；请求失败或未匹配到框时为 nil。
    public let captureQuality: Double?
    /// true = 走了 5 点对齐；false = 关键点缺失，按 bbox 回退裁剪。
    public let aligned: Bool
    /// 产出该 embedding 的模型标识与版本（来自 embedder.spec；随换模型而变，
    /// 落库到 face_observations.model_id/model_version）。
    public let modelId: String
    public let modelVersion: String
    public let detectionSource: FaceDetectionSource

    public init(
        bbox: [Double],
        confidence: Double,
        embedding: [Double],
        quality: Double = 0,
        faceSizePx: Double = 0,
        rollDegrees: Double = 0,
        captureQuality: Double? = nil,
        aligned: Bool = false,
        modelId: String = FaceEncoder.modelId,
        modelVersion: String = FaceEncoder.modelVersion,
        detectionSource: FaceDetectionSource = .vision
    ) {
        self.bbox = bbox
        self.confidence = confidence
        self.embedding = embedding
        self.quality = quality
        self.faceSizePx = faceSizePx
        self.rollDegrees = rollDegrees
        self.captureQuality = captureQuality
        self.aligned = aligned
        self.modelId = modelId
        self.modelVersion = modelVersion
        self.detectionSource = detectionSource
    }
}

public enum FaceEncoderError: Error, Equatable {
    case cannotCreateImageSource
    case visionRequestFailed(String)
    case invalidEmbedding
}

/// Vision 人脸编码器（重写自 face-encoder.ts 的 ArcFace ONNX 编码）。
public enum FaceEncoder {
    /// 历史 FeaturePrint 标识，供旧数据与显式基准读取；生产规格来自 embedder.spec。
    public static let embeddingSpec = "vision-featureprint-rev2-aligned112-v1"
    public static let modelId = "vision-featureprint"
    public static let modelVersion = "rev2-aligned112-v1"
    /// 对齐人脸边长（ArcFace 模板）。
    public static let alignedFaceSize = FaceAlignmentTemplate.size

    /// 一次编码的完整结果：成功的人脸 + **编码失败数**。
    /// 为什么必须单独报失败：此前逐脸 `try?` 吞掉错误，上层会把"检测到脸但全部编码失败"
    /// 当成"这张照片真的没有脸"，于是写 analysis_state（不再重试）并清掉旧簇与人工绑定
    /// （对抗审查阻断项 2：模型配置错一次就会静默摧毁用户工作）。
    public struct FaceEncodeBatch: Equatable, Sendable {
        public let faces: [FaceEncodeResult]
        /// 检测到、但嵌入失败的人脸数（模型不可用、输入不受支持、输出维度不符等）。
        public let encodeFailures: Int
        /// 通过置信度筛选的人脸总数（= 成功 + 失败）。
        public var detectedFaces: Int { faces.count + encodeFailures }

        public init(faces: [FaceEncodeResult], encodeFailures: Int) {
            self.faces = faces
            self.encodeFailures = encodeFailures
        }
    }

    /// 编码图片中的所有人脸。imageData 为任意 ImageIO 可解码图片字节。
    public static func encodeFaces(
        in imageData: Data,
        confidenceThreshold: Double = 0.5,
        maxDetections: Int = 100,
        embeddingDim: Int = 512,
        embedder: FaceEmbeddingProvider? = nil
    ) throws -> [FaceEncodeResult] {
        try encodeFacesDetailed(
            in: imageData, confidenceThreshold: confidenceThreshold,
            maxDetections: maxDetections, embeddingDim: embeddingDim, embedder: embedder
        ).faces
    }

    /// 带失败计数的编码入口（推理管线用；`encodeFaces` 是丢弃该计数的便捷重载）。
    public static func encodeFacesDetailed(
        in imageData: Data,
        confidenceThreshold: Double = 0.5,
        maxDetections: Int = 100,
        embeddingDim: Int = 512,
        embedder: FaceEmbeddingProvider? = nil,
        nmsThreshold: Double = 0.4,
        systemFaces: [SystemFace] = []
    ) throws -> FaceEncodeBatch {
        return try encodeFacesDetailed(
            in: decodeImage(imageData), confidenceThreshold: confidenceThreshold, maxDetections: maxDetections,
            embedder: embedder, nmsThreshold: nmsThreshold, systemFaces: systemFaces, buffers: nil)
    }

    static func decodeImage(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw FaceEncoderError.cannotCreateImageSource
        }
        return image
    }

    /// 编码 CGImage 中的人脸（供上层复用已解码像素）。
    /// embeddingDim 保留为调用方契约参数：Vision 维度由系统决定，实际维度以 embedding.count 为准
    /// （落库到 face_observations.embedding_dim，换模型/换 SDK 时可检测）。
    public static func encodeFaces(
        in image: CGImage,
        confidenceThreshold: Double = 0.5,
        maxDetections: Int = 100,
        embeddingDim: Int = 512,
        embedder: FaceEmbeddingProvider? = nil
    ) throws -> [FaceEncodeResult] {
        try encodeFacesDetailed(
            in: image, confidenceThreshold: confidenceThreshold, maxDetections: maxDetections,
            embeddingDim: embeddingDim, embedder: embedder
        ).faces
    }

    /// 编码 CGImage 中的人脸（带失败计数；实现体）。
    public static func encodeFacesDetailed(
        in image: CGImage,
        confidenceThreshold: Double = 0.5,
        maxDetections: Int = 100,
        embeddingDim: Int = 512,
        embedder: FaceEmbeddingProvider? = nil,
        nmsThreshold: Double = 0.4,
        systemFaces: [SystemFace] = []
    ) throws -> FaceEncodeBatch {
        try encodeFacesDetailed(
            in: image, confidenceThreshold: confidenceThreshold, maxDetections: maxDetections,
            embedder: embedder, nmsThreshold: nmsThreshold, systemFaces: systemFaces, buffers: nil)
    }

    static func encodeFacesDetailed(
        in image: CGImage,
        confidenceThreshold: Double,
        maxDetections: Int,
        embedder: FaceEmbeddingProvider?,
        nmsThreshold: Double,
        systemFaces: [SystemFace],
        buffers: FaceVisionBuffers?
    ) throws -> FaceEncodeBatch {
        guard maxDetections > 0 else { return FaceEncodeBatch(faces: [], encodeFailures: 0) }
        let visionBuffers = FaceVisionBuffers.accepts(image) ? buffers : nil
        func makeHandler(_ frame: CGImage) -> VNImageRequestHandler {
            visionBuffers?.handler(for: frame) ?? VNImageRequestHandler(cgImage: frame, options: [:])
        }
        // Use the same immutable source for full-image landmarks and quality.
        let handler = makeHandler(image)
        let detections = try VisionFaceDetector.detect(
            image: image, confidence: confidenceThreshold, nmsThreshold: nmsThreshold, limit: maxDetections,
            systemFaces: systemFaces, handler: handler, makeTileHandler: makeHandler)
        guard !detections.isEmpty else { return FaceEncodeBatch(faces: [], encodeFailures: 0) }
        let embedder = try embedder ?? FaceEmbeddingModelFactory.make(modelPath: "", modelVersion: "")
        let captureRequest = VNDetectFaceCaptureQualityRequest()
        captureRequest.inputFaceObservations = detections.map {
            VNFaceObservation(requestRevision: VNDetectFaceLandmarksRequest.currentRevision, boundingBox: $0.sourceBox)
        }
        let captureObservations = (try? handler.perform([captureRequest])) != nil
            ? captureRequest.results ?? [] : []

        var results: [FaceEncodeResult] = []
        var encodeFailures = 0
        for detection in detections {
            try Task.checkCancellation()
            let observation = detection.observation
            let detectionImage = detection.image
            let systemOnly = detection.source == .systemOnly
            // The system API publishes neither detection confidence nor a comparable score.
            let confidence = systemOnly ? 0 : Double(observation.confidence)

            let box = observation.boundingBox
            let width = CGFloat(detectionImage.width)
            let height = CGFloat(detectionImage.height)
            let pixelX = box.origin.x * width
            let pixelY = (1.0 - box.origin.y - box.size.height) * height
            let pixelW = box.size.width * width
            let pixelH = box.size.height * height
            let cropRect = CGRect(x: pixelX, y: pixelY, width: pixelW, height: pixelH)
                .intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard cropRect.width >= 1, cropRect.height >= 1, let alignment = FaceAligner.alignWithFallback(
                detectionImage,
                observation: observation,
                size: alignedFaceSize,
                fallback: { detectionImage.cropping(to: cropRect) }
            ) else {
                encodeFailures += 1
                continue
            }

            let faceSizePx = Double(min(cropRect.width, cropRect.height))
            let rollDegrees = alignment.rollDegrees
            let captureQuality = FaceQuality.captureQuality(
                for: detection.sourceBox,
                among: captureObservations
            )
            let baseQuality = FaceQuality.composite(
                confidence: confidence,
                faceSizePx: faceSizePx,
                rollDegrees: rollDegrees,
                captureQuality: captureQuality
            )
            let sizeReliability = min(1, faceSizePx / 64)
            let alignmentReliability = alignment.geometry.usedLandmarks ? 1.0 : 0.45
            let quality = baseQuality * sizeReliability * alignmentReliability
            // Seeded landmarks can describe a non-face when given a false box.
            // Keep a weak candidate visible; only a usable aligned crop gets a vector.
            let embedding: [Double]
            if systemOnly && (!alignment.geometry.usedLandmarks || faceSizePx < 24 || (captureQuality ?? 0) < 0.12) {
                embedding = []
            } else {
                do {
                    // The native input reduces residency on the pooled RAW
                    // path. Raster images keep the existing Vision request.
                    let native: [Double]?
                    #if canImport(CoreML)
                    if visionBuffers != nil, let coreML = embedder as? CoreMLFaceEmbedder {
                        native = try? coreML.embedUsingNativePixels(alignment.crop)
                    } else {
                        native = nil
                    }
                    #else
                    native = nil
                    #endif
                    embedding = try native ?? embedder.embed(alignedFace: alignment.crop)
                    guard embedding.count == embedder.spec.dimension,
                          embedding.allSatisfy(\.isFinite),
                          embedding.contains(where: { $0 != 0 }) else { throw FaceEncoderError.invalidEmbedding }
                } catch {
                    encodeFailures += 1
                    continue
                }
            }
            let sourceBox = detection.sourceBox

            results.append(FaceEncodeResult(
                bbox: [Double(sourceBox.minX), Double(1.0 - sourceBox.maxY),
                       Double(sourceBox.width), Double(sourceBox.height)],
                confidence: confidence,
                embedding: embedding,
                quality: systemOnly ? min(0.34, quality) : quality,
                faceSizePx: faceSizePx,
                rollDegrees: rollDegrees,
                captureQuality: captureQuality,
                aligned: alignment.geometry.usedLandmarks,
                modelId: embedder.spec.modelId,
                modelVersion: embedder.spec.modelVersion,
                detectionSource: detection.source
            ))
        }
        return FaceEncodeBatch(faces: results, encodeFailures: encodeFailures)
    }

    // 特征提取已移入 EmbeddingModel.swift 的 VisionFeaturePrintEmbedder（默认实现）与
    // CoreMLFaceEmbedder（专用模型）：编码器只负责"检测 + 5 点对齐 + 调用注入的 embedder"，
    // 这样换模型不需要改编码器（ADR-029 决策 1）。

    /// L2 归一化 embedding（幂等；TS encodeFace 末尾的归一化语义）。
    /// 提取为 internal 以便单元测试直接验证维度与归一化契约。
    static func normalizeEmbedding(_ values: [Float]) throws -> [Double] {
        var sum = 0.0
        for value in values { sum += Double(value) * Double(value) }
        let norm = sum.squareRoot()
        guard norm.isFinite, norm > .ulpOfOne else {
            throw FaceEncoderError.invalidEmbedding
        }
        return values.map { Double($0) / norm }
    }
}
#endif
