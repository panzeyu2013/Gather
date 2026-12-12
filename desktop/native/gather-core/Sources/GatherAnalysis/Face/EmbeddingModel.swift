// desktop/native/gather-core/Sources/GatherAnalysis/Face/EmbeddingModel.swift
// 人脸嵌入模型接缝（ADR-029 决策 1 的**模型层**：把"通用图像特征"换成可选的专业人脸模型）。
//
// 三个实现/入口：
//   · VisionFeaturePrintEmbedder —— 仅供旧方案对照评测：VNGenerateImageFeaturePrintRequest
//     revision 2，768 维，作用于 112×112 对齐图；
//   · CoreMLFaceEmbedder         —— 专用人脸模型（ArcFace/SFace 等 .mlmodel/.mlmodelc，
//     112×112 图像输入、输出 N 维向量），推理后 L2 归一化；
//   · FaceEmbeddingModelFactory  —— 由设置 face_embedding_model_path/…_version 解析。
//
// 设计约束（改动前请先读）：
//   ① **两套向量空间不得混用**：配置了模型却加载失败时必须抛错，禁止静默回退到 Vision
//      —— 静默回退会把两种分布的 embedding 写进同一列，此后所有阈值（eps/阈值/margin）
//      都失去意义，且错误不报、只表现为"聚类变差"；
//   ② 规格指纹 FaceEmbeddingSpec.signature 参与 analysis_signature：换模型、换权重、
//      换维度后旧观测自动判过期并重算（对照 PhotoPrism 的 faces migrate 命令）；
//   ③ 模型按"路径 + 版本 + 文件指纹"缓存：模型可达数百 MB，禁止逐图重复加载；
//   ④ 输入固定为对齐模板 112×112（FaceAlignmentTemplate.size）：模型若要求其它边长
//      需先扩模板与设置，不允许各自为政地缩放（会让几何与训练分布不一致）。

#if canImport(Vision)
import Foundation
import CoreGraphics
import CryptoKit
import Vision
#if canImport(CoreML)
import CoreML
import CoreVideo
#endif

/// 嵌入模型规格（写入 face_observations.model_id/model_version 并参与分析签名）。
public struct FaceEmbeddingSpec: Equatable, Sendable {
    public let modelId: String
    public let modelVersion: String
    /// 输出维度（实际 embedding 长度；用于换模型检测与维度守卫）。
    public let dimension: Int
    /// analysis_signature 用的规格指纹：必须随模型/权重/对齐方式任何变化而变。
    public let signature: String
    /// 权重指纹（SHA-256 前 8 字节十六进制）；旧 Vision 对照模型为 nil。
    public let weightHash: String?

    public init(
        modelId: String,
        modelVersion: String,
        dimension: Int,
        signature: String,
        weightHash: String? = nil
    ) {
        self.modelId = modelId
        self.modelVersion = modelVersion
        self.dimension = dimension
        self.signature = signature
        self.weightHash = weightHash
    }

    /// CoreML 模型规格：签名含权重指纹，保证"同名同版本但换了权重"也会触发全量重算。
    public static func coreML(
        modelId: String,
        modelVersion: String,
        dimension: Int,
        weightHash: String
    ) -> FaceEmbeddingSpec {
        FaceEmbeddingSpec(
            modelId: "coreml-\(modelId)",
            modelVersion: modelVersion,
            dimension: dimension,
            signature: "coreml-\(modelId)@\(modelVersion):d\(dimension):h\(weightHash):srgb-align112-v1",
            weightHash: weightHash
        )
    }
}

public enum FaceEmbeddingError: Error, Equatable, CustomStringConvertible {
    /// 设置了模型路径但文件不存在。
    case modelNotFound(String)
    /// 扩展名既不是 .mlmodel 也不是 .mlmodelc。
    case unsupportedModelFormat(String)
    /// 模型加载/编译失败（CoreML 的报错原文）。
    case modelLoadFailed(String)
    /// 输入类型不是图像（multiarray 输入的人脸模型需要转换时指定 image 输入）。
    case unsupportedInput(String)
    /// 输出张量形状不是"每张脸一个 N 维向量"。
    case invalidOutputShape([Int])
    /// 多个输出都能折叠成合法维度，无法判断哪个是人脸向量（拒绝猜测——猜错会静默入库错向量）。
    case ambiguousOutput([String])
    /// 推理输出长度与模型声明的维度不一致（用错输出或模型被替换）。
    case outputDimensionMismatch(expected: Int, actual: Int)
    case visionRequestFailed(String)
    case emptyOutput

    public var description: String {
        switch self {
        case let .modelNotFound(path):
            return "人脸嵌入模型不存在：\(path)（支持 .mlmodel、.mlpackage 或 .mlmodelc；留空使用内置 SFace 身份模型）"
        case let .unsupportedModelFormat(ext):
            return "不支持的人脸嵌入模型扩展名：.\(ext)（只接受 .mlmodel / .mlpackage / .mlmodelc）"
        case let .modelLoadFailed(reason):
            return "人脸嵌入模型加载失败：\(reason)"
        case let .unsupportedInput(kind):
            return "人脸嵌入模型输入类型不受支持：\(kind)（需要 112×112 图像输入；multiarray 输入请用 coremltools 以 imageType 重新转换）"
        case let .invalidOutputShape(shape):
            return "人脸嵌入模型输出形状不受支持：\(shape)（需要 [1, N] 或 [N]，N 在 64…8192 之间）"
        case let .ambiguousOutput(names):
            return "人脸嵌入模型有多个可疑输出：\(names.joined(separator: "、"))。无法判断哪个是人脸向量（猜错会静默写入错误的向量）：请导出只输出人脸向量的模型，或把向量输出的名字改得可辨识（例如含 embed/feature）"
        case let .outputDimensionMismatch(expected, actual):
            return "人脸嵌入模型输出维度与声明不符：期望 \(expected)，实际 \(actual)（模型文件可能已被替换）"
        case let .visionRequestFailed(reason):
            return "人脸嵌入推理失败：\(reason)"
        case .emptyOutput:
            return "人脸嵌入推理没有返回结果"
        }
    }
}

/// 对齐后人脸的嵌入提供者。
/// 契约：输入必须是 112×112 对齐人脸（`FaceAlignmentTemplate.size`），输出**已 L2 归一化**。
public protocol FaceEmbeddingProvider: Sendable {
    var spec: FaceEmbeddingSpec { get }
    func embed(alignedFace: CGImage) throws -> [Double]
}

/// 默认实现：Vision 通用图像特征（rev2，768 维）。
/// 优点：无需外部模型、无下载、随系统更新；缺点：通用特征对人脸不是最优（见 ADR-029 已知限制）。
public struct VisionFeaturePrintEmbedder: FaceEmbeddingProvider {
    /// FeaturePrint rev2 实测维度（elementCount = 768）。spec.dimension 以此为声明值；
    /// 实际维度仍以 embedding.count 落库（换 SDK 后可检测）。
    public static let dimension = 768

    public init() {}

    public var spec: FaceEmbeddingSpec {
        FaceEmbeddingSpec(
            modelId: FaceEncoder.modelId,
            modelVersion: FaceEncoder.modelVersion,
            dimension: Self.dimension,
            signature: FaceEncoder.embeddingSpec
        )
    }

    public func embed(alignedFace: CGImage) throws -> [Double] {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        let handler = VNImageRequestHandler(cgImage: alignedFace, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw FaceEmbeddingError.visionRequestFailed(error.localizedDescription)
        }
        guard let observation = request.results?.first else {
            throw FaceEmbeddingError.emptyOutput
        }
        let data = observation.data
        let count = data.count / MemoryLayout<Float>.size
        guard count > 0 else { throw FaceEmbeddingError.emptyOutput }
        let floats = data.withUnsafeBytes { bytes -> [Float] in
            Array(bytes.bindMemory(to: Float.self).prefix(count))
        }
        do {
            return try FaceEncoder.normalizeEmbedding(floats)
        } catch {
            throw FaceEmbeddingError.emptyOutput
        }
    }
}

// MARK: - 模型形态校验（可脱离 CoreML 单测）

/// 从模型描述提炼的输入/输出形态（CoreML 相关的类型不进入本结构，便于纯逻辑单测）。
public struct FaceEmbeddingModelShape: Equatable, Sendable {
    public enum Input: Equatable, Sendable {
        case image
        case multiArray
        case unsupported(String)

        public var description: String {
            switch self {
            case .image: return "image"
            case .multiArray: return "multiArray"
            case let .unsupported(kind): return kind
            }
        }
    }

    /// 一个输出张量（名字用于确定性选择与报错，形状可能含 batch 维与尾部 1）。
    public struct Output: Equatable, Sendable {
        public let name: String
        public let shape: [Int]

        public init(name: String, shape: [Int]) {
            self.name = name
            self.shape = shape
        }
    }

    public let input: Input
    /// 全部 multiarray 输出，**按名字排序**——MLModelDescription 的字典遍历顺序不稳定，
    /// 不排序会让"选哪个输出"跨运行漂移（进而导致 spec 指纹抖动、缓存反复失效）。
    public let outputs: [Output]

    public init(input: Input, outputs: [Output]) {
        self.input = input
        self.outputs = outputs.sorted { $0.name < $1.name }
    }

    /// 单输出便捷构造（测试与常见模型）。
    public init(input: Input, outputShape: [Int]) {
        self.init(input: input, outputs: [Output(name: "output", shape: outputShape)])
    }

    /// 主输出形状（确定性：名字最小的那个；无输出为 []）。
    public var primaryOutputShape: [Int] { outputs.first?.shape ?? [] }

    /// 只保留有效维度：去掉前导 batch=1 与尾部 1。
    public var effectiveDimensions: [Int] {
        var dims = primaryOutputShape
        if dims.first == 1 { dims.removeFirst() }
        while dims.last == 1 { dims.removeLast() }
        return dims
    }
}

public enum FaceEmbeddingShapeValidator {
    /// 允许的嵌入维度范围（过小不是人脸特征，过大基本是误配的检测/分割模型）。
    public static let dimensionRange = 64...8192

    /// 校验模型形态并选出人脸向量输出（纯函数，单测覆盖）。
    /// 多个输出里**恰好一个**能折叠成合法维度才接受：人脸模型常同时输出 embedding 与
    /// logits/特征图，猜错会静默用错向量（且指纹看起来仍然"合理"）。
    public static func output(for shape: FaceEmbeddingModelShape) throws
        -> FaceEmbeddingModelShape.Output {
        guard case .image = shape.input else {
            throw FaceEmbeddingError.unsupportedInput(shape.input.description)
        }
        let valid = shape.outputs.filter { singleDimension(of: $0.shape) != nil }
        guard !valid.isEmpty else {
            throw FaceEmbeddingError.invalidOutputShape(shape.primaryOutputShape)
        }
        if valid.count == 1 { return valid[0] }
        // 多个输出都能当向量：真实 ArcFace 导出常同时带分类头（logits/softmax）。
        // 只做**保守**排除——名字一看就是分类头的去掉，若剩下恰好一个就接受；
        // 否则仍报歧义（宁可报错也不猜，猜错会静默入库错向量、且指纹看起来正常）。
        let headLike = ["logits", "logit", "softmax", "prob", "classifier", "class_", "fc", "head"]
        let embeddings = valid.filter { output in
            let name = output.name.lowercased()
            return !headLike.contains { name.contains($0) }
        }
        guard embeddings.count == 1 else {
            throw FaceEmbeddingError.ambiguousOutput(valid.map(\.name).sorted())
        }
        return embeddings[0]
    }

    /// 校验模型形态并推导嵌入维度。
    public static func dimension(for shape: FaceEmbeddingModelShape) throws -> Int {
        guard let dimension = singleDimension(of: try output(for: shape).shape) else {
            // output(for:) 只返回通过 singleDimension 的输出，这里不可达；保留分支是为了
            // 不返回一个"看起来正常"的 0 维（那会让下游拿 0 维向量建库）。
            throw FaceEmbeddingError.invalidOutputShape(shape.primaryOutputShape)
        }
        return dimension
    }

    /// 形状 → 单维嵌入长度；不是"每张脸一个向量"时返回 nil。
    static func singleDimension(of outputShape: [Int]) -> Int? {
        var dims = outputShape
        if dims.first == 1 { dims.removeFirst() }
        while dims.last == 1 { dims.removeLast() }
        guard dims.count == 1, dimensionRange.contains(dims[0]) else { return nil }
        return dims[0]
    }
}

// MARK: - 模型文件指纹（不依赖 CoreML，可独立单测）

/// 模型文件指纹工具。两个用途、两套代价：
///   · \`statFingerprint\`：递归"相对路径 + 大小 + mtime"，**廉价**，做进程内缓存键；
///   · \`contentFingerprint\`：递归"相对路径 + 全部内容"的分段链式哈希，做 spec.signature。
/// \`.mlmodelc\` 是**目录**：编译后的规格在 model.mlmodel，真正的权重在包内独立文件
/// （如 weights/weight.bin、model.espresso.weights）。原地替换包内文件**不会**改变
/// 目录自身的大小/mtime——只哈希 model.mlmodel 或只看目录 stat，都会让"换权重"逃过
/// 指纹，进而把两套向量空间写进同一列（对抗审查阻断项 1）。
public enum FaceEmbeddingFingerprint {
    /// 递归文件清单（排序后），.mlmodel 单文件也算一份。
    public static func files(of modelURL: URL) -> [URL] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: modelURL.path, isDirectory: &isDirectory) else {
            return []
        }
        guard isDirectory.boolValue else { return [modelURL] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(
            at: modelURL, includingPropertiesForKeys: keys) else { return [] }
        var files: [URL] = []
        var seen: Set<String> = []
        while let url = enumerator.nextObject() as? URL {
            // 跳过 Finder/系统噪声（.DS_Store、._AppleDouble 等）：它们与权重无关，
            // 却会改变内容指纹 ⇒ analysis_signature 变 ⇒ **整个库被重算**。模型包里的
            // 真权重不会是点开头的文件（对抗验证 V1 的误报项）。
            guard !url.lastPathComponent.hasPrefix(".") else { continue }
            let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
            guard isRegular == true else { continue }
            guard seen.insert(url.path).inserted else { continue }
            files.append(url)
        }
        return files.sorted { $0.path < $1.path }
    }

    /// 相对路径（用于指纹里区分文件；绝对路径会让同一模型换个目录就换指纹）。
    static func relativePath(of file: URL, in modelURL: URL) -> String {
        let base = modelURL.path.hasSuffix("/") ? modelURL.path : modelURL.path + "/"
        return file.path.hasPrefix(base) ? String(file.path.dropFirst(base.count)) : file.lastPathComponent
    }

    /// 分段链式哈希：h₀ = 空；hᵢ₊₁ = SHA256(hᵢ ‖ 第 i 段)。
    /// 不是标准 SHA-256(整文件) 的等价物，只作"内容是否变化"的指纹；任何一段变化都会
    /// 改变最终摘要。之所以不一次性读整文件：人脸模型可达数百 MB，会造成内存尖峰。
    public static func chainedDigest(of url: URL, chunkSize: Int = 4 * 1024 * 1024) -> [UInt8] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        var digest: [UInt8] = []
        while true {
            let chunk = (try? handle.read(upToCount: chunkSize)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            var payload = Data(digest)
            payload.append(chunk)
            digest = Array(CryptoKit.SHA256.hash(data: payload))
        }
        return digest
    }

    /// 递归 stat 指纹（缓存键）：廉价、不读内容；原地替换包内文件会改变其 mtime/size，
    /// 因此缓存失效并重新加载（加载后由 contentFingerprint 决定签名）。
    public static func statFingerprint(of modelURL: URL) -> String {
        var digest: [UInt8] = []
        func absorb(_ text: String) {
            var payload = Data(digest)
            payload.append(Data(text.utf8))
            digest = Array(CryptoKit.SHA256.hash(data: payload))
        }
        let files = files(of: modelURL)
        guard !files.isEmpty else { return "" }
        for file in files {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            absorb("\(relativePath(of: file, in: modelURL))|\(size)|\(Int(mtime * 1000))")
        }
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// 递归内容指纹（spec.signature）：相对路径 + 大小 + 逐文件分段链式内容哈希。
    public static func contentFingerprint(of modelURL: URL) -> String {
        var digest: [UInt8] = []
        func absorb(_ data: Data) {
            var payload = Data(digest)
            payload.append(data)
            digest = Array(CryptoKit.SHA256.hash(data: payload))
        }
        let files = files(of: modelURL)
        guard !files.isEmpty else { return "" }
        for file in files {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            absorb(Data("\(relativePath(of: file, in: modelURL))|\(size)|".utf8))
            absorb(Data(chainedDigest(of: file)))
        }
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

#if canImport(CoreML)
// MARK: - CoreML 专用人脸模型

/// 专用人脸嵌入模型（ArcFace/SFace/AdaFace 等转换出的 CoreML 模型）。
/// 支持 .mlmodel（运行时编译）与 .mlmodelc（已编译）；要求 112×112 **图像输入**、
/// 单张人脸向量输出。RAW 推理可将内置 SFace 的对齐像素直接送入 Core ML。
///
/// 加载策略（2026-10-30，目标是**不重复写盘**）：
///   · `.mlmodelc`：直接 `MLModel(contentsOf:)`，只读、零写入；
///   · `.mlmodel/.mlpackage`：先查**持久编译缓存**
///     `~/Library/Caches/Gather/FaceModels/<name>-<内容指纹>-<OS 主.次>-<arch>.mlmodelc`
///     （可用 `GATHER_MODEL_CACHE_DIR` 覆盖，测试/CI 指到可写目录）。命中则只读；
///     未命中才 `MLModel.compileModel` 一次并把产物搬进缓存。之后每次运行（app/测试/
///     benchmark）都只读，不再往 $DARWIN_USER_TEMP 复制 37MB；
///   · 缓存目录不可写时退回「编译到临时目录 + 模型建好立即删除」，不留残留。
///
/// 为什么不是「纯内存」：CoreML 没有同步的 in-memory 模型入口——`MLModelAsset`
/// （macOS 15+ 的 `specification:blobMapping:`）只有异步 `MLModel.load(asset:)`；在
/// Swift Testing 的并发池里用信号量桥接，实测 79 个用例启动后整批停摆（30s 级超时），
/// 不能作为默认路径。持久缓存把「每次加载都编译 37MB」变成「每个 model + OS + arch
/// 只编译一次、之后只读」；如果将来要求彻底零写盘，可在构建期预编译 `.mlmodelc`
/// 随包分发（代价是编译产物与 OS 版本耦合）。
/// 模型实例本身按文件指纹缓存，批内不会重复加载。若将来接入的模型要求非 112 边长输入，
/// 需同时扩模板与设置。
/// Each call prepares its own pixels and request. Copies share the prediction
/// lock because both the direct and Vision routes use the same Core ML model.
public struct CoreMLFaceEmbedder: FaceEmbeddingProvider, @unchecked Sendable {
    public let spec: FaceEmbeddingSpec
    private let model: MLModel
    private let visionModel: VNCoreMLModel
    private let predictionLock = NSLock()
    /// 被选中的输出名（VNCoreMLFeatureValueObservation.featureName 用它挑结果，
    /// 多输出模型下不能靠 results.first 的顺序）。
    private let outputName: String
    private let nativePixelInputName: String?

    public init(modelURL: URL, modelVersion: String, computeUnits: String = "auto") throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: modelURL.path) else {
            throw FaceEmbeddingError.modelNotFound(modelURL.path)
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits == "cpu" ? .cpuOnly : .all
        // 内容指纹覆盖包内**所有**文件（含 weights/weight.bin 等权重文件）——只哈希
        // model.mlmodel 会让"同架构换权重重导"逃过 analysis_signature（阻断项 1）。
        // 先算：它同时是编译缓存的键。
        let hash = FaceEmbeddingFingerprint.contentFingerprint(of: modelURL)
        guard !hash.isEmpty else {
            throw FaceEmbeddingError.modelLoadFailed("无法读取模型文件（指纹为空）：\(modelURL.path)")
        }
        // 若编译产物没能进持久缓存，它就是本次调用独有的临时拷贝：模型建好后（含后续
        // 校验抛错）即可删除，不留 37MB 目录。
        var compiledTemp: URL?
        defer {
            if let compiledTemp {
                do { try FileManager.default.removeItem(at: compiledTemp) } catch {}
            }
        }
        let model: MLModel
        switch modelURL.pathExtension {
        case "mlmodelc":
            do { model = try MLModel(contentsOf: modelURL, configuration: configuration) }
            catch { throw FaceEmbeddingError.modelLoadFailed("\(error)") }
        case "mlmodel", "mlpackage":
            model = try Self.loadCompiledModel(
                from: modelURL, fingerprint: hash, configuration: configuration,
                leftover: &compiledTemp)
        default:
            throw FaceEmbeddingError.unsupportedModelFormat(modelURL.pathExtension)
        }
        let inputs = model.modelDescription.inputDescriptionsByName
        guard inputs.count == 1, let (inputName, input) = inputs.first, input.type == .image,
              let constraint = input.imageConstraint,
              constraint.pixelsWide == 112, constraint.pixelsHigh == 112 else {
            throw FaceEmbeddingError.unsupportedInput("需要唯一的 112×112 图像输入")
        }
        let selected = try FaceEmbeddingShapeValidator.output(
            for: Self.shape(of: model.modelDescription))
        guard let dimension = FaceEmbeddingShapeValidator.singleDimension(of: selected.shape) else {
            throw FaceEmbeddingError.invalidOutputShape(selected.shape)
        }
        let name = modelURL.deletingPathExtension().lastPathComponent
        self.spec = .coreML(
            modelId: name,
            modelVersion: modelVersion.isEmpty ? "unversioned" : modelVersion,
            dimension: dimension,
            weightHash: hash
        )
        self.outputName = selected.name
        // The bundled model and default compute path have bitwise parity on
        // the prepared face format. Keep custom models on the Vision path.
        self.nativePixelInputName = computeUnits == "auto" && constraint.pixelFormatType == kCVPixelFormatType_32BGRA
            && modelURL.resolvingSymlinksInPath() == FaceEmbeddingModelFactory.bundledModelURL?.resolvingSymlinksInPath()
            ? inputName : nil
        self.model = model
        do { self.visionModel = try VNCoreMLModel(for: model) }
        catch { throw FaceEmbeddingError.modelLoadFailed("\(error)") }
    }

    /// 编译产物缓存路径：内容指纹 + OS 主/次版本，跨进程/跨测试运行复用。
    /// 默认 `~/Library/Caches/Gather/FaceModels`；`GATHER_MODEL_CACHE_DIR` 可覆盖
    /// （测试/CI 指到可写目录，避免 ~/Library 只读时退化）。
    private static func compiledModelCacheURL(for source: URL, fingerprint: String) -> URL? {
        let fileManager = FileManager.default
        let base: URL
        if let override = ProcessInfo.processInfo.environment["GATHER_MODEL_CACHE_DIR"],
           !override.isEmpty {
            base = URL(fileURLWithPath: (override as NSString).expandingTildeInPath,
                       isDirectory: true)
        } else if let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
            base = caches.appendingPathComponent("Gather/FaceModels", isDirectory: true)
        } else {
            return nil
        }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unknown"
        #endif
        let stem = source.deletingPathExtension().lastPathComponent
        let name = "\(stem)-\(fingerprint)-\(version.majorVersion).\(version.minorVersion)-\(architecture).mlmodelc"
        return base.appendingPathComponent(name, isDirectory: true)
    }

    /// 命中缓存则只读加载；否则编译一次、加载后把产物搬进缓存。
    /// 缓存目录不可写时把临时目录写进 `leftover`，由 init 的 defer 删除。
    private static func loadCompiledModel(
        from source: URL,
        fingerprint: String,
        configuration: MLModelConfiguration,
        leftover: inout URL?
    ) throws -> MLModel {
        let fileManager = FileManager.default
        if let cacheURL = compiledModelCacheURL(for: source, fingerprint: fingerprint),
           fileManager.fileExists(atPath: cacheURL.path) {
            do { return try MLModel(contentsOf: cacheURL, configuration: configuration) }
            catch {
                // 缓存损坏/与当前 OS 不兼容：删掉重编译（下面的 install 会覆盖）。
                do { try fileManager.removeItem(at: cacheURL) } catch {}
            }
        }
        let compiled: URL
        do { compiled = try MLModel.compileModel(at: source) }
        catch { throw FaceEmbeddingError.modelLoadFailed("\(error)") }
        let model: MLModel
        do { model = try MLModel(contentsOf: compiled, configuration: configuration) }
        catch { throw FaceEmbeddingError.modelLoadFailed("\(error)") }
        if let cacheURL = compiledModelCacheURL(for: source, fingerprint: fingerprint),
           installCompiledModel(compiled, at: cacheURL) {
            leftover = nil
        } else {
            leftover = compiled
        }
        return model
    }

    /// 把编译产物搬进缓存；失败返回 false（调用方保留临时目录并在 init 结束时删除）。
    private static func installCompiledModel(_ compiled: URL, at destination: URL) -> Bool {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destination.path) {
                do { try fileManager.removeItem(at: destination) } catch {}
            }
            try fileManager.moveItem(at: compiled, to: destination)
            return true
        } catch {
            return false
        }
    }

    public func embed(alignedFace: CGImage) throws -> [Double] {
        try predictionLock.withLock {
            let request = VNCoreMLRequest(model: visionModel)
            request.imageCropAndScaleOption = .scaleFill
            let handler = VNImageRequestHandler(cgImage: alignedFace, options: [:])
            do {
                try handler.perform([request])
            } catch {
                throw FaceEmbeddingError.visionRequestFailed(error.localizedDescription)
            }
            // Pick the named output independently of observation order.
            let observations = (request.results ?? []).compactMap { $0 as? VNCoreMLFeatureValueObservation }
            let observation = observations.first { $0.featureName == outputName }
            return try normalizedOutput(observation?.featureValue.multiArrayValue)
        }
    }

    func embedUsingNativePixels(_ image: CGImage) throws -> [Double]? {
        let side = FaceAlignmentTemplate.size
        guard let nativePixelInputName, image.width == side, image.height == side,
              image.bitsPerComponent == 8, image.bitsPerPixel == 32, image.alphaInfo == .premultipliedLast,
              let colorSpace = image.colorSpace, let name = colorSpace.name,
              CFEqual(name, CGColorSpace.sRGB) else { return nil }
        var pixelBuffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_32BGRA, attributes, &pixelBuffer)
              == kCVReturnSuccess, let pixelBuffer,
              FaceVisionBuffers.drawBGRA(image, into: pixelBuffer, colorSpace: colorSpace) else { return nil }
        let features = try MLDictionaryFeatureProvider(dictionary: [
            nativePixelInputName: MLFeatureValue(pixelBuffer: pixelBuffer),
        ])
        return try predictionLock.withLock {
            let output = try model.prediction(from: features)
            return try normalizedOutput(output.featureValue(for: outputName)?.multiArrayValue)
        }
    }

    private func normalizedOutput(_ output: MLMultiArray?) throws -> [Double] {
        guard let multiArray = output else { throw FaceEmbeddingError.emptyOutput }
        let floats = try Self.floats(from: multiArray)
        // 维度守卫：用错输出/模型被替换时宁可报错，也不把错长度的向量写进库。
        guard floats.count == spec.dimension else {
            throw FaceEmbeddingError.outputDimensionMismatch(
                expected: spec.dimension, actual: floats.count)
        }
        do {
            return try FaceEncoder.normalizeEmbedding(floats)
        } catch {
            throw FaceEmbeddingError.emptyOutput
        }
    }

    /// 从 CoreML 模型描述提炼输入/输出形态。
    /// **确定性**：MLModelDescription 的字典遍历顺序不稳定，这里按"图像输入优先 + 输出
    /// 全收集并按名字排序"，否则同一模型可能跨运行选出不同输出（指纹抖动、缓存反复失效）。
    static func shape(of description: MLModelDescription) -> FaceEmbeddingModelShape {
        let inputFeatures = description.inputDescriptionsByName
        let input: FaceEmbeddingModelShape.Input
        if inputFeatures.values.contains(where: { $0.type == .image }) {
            input = .image
        } else if inputFeatures.values.contains(where: { $0.type == .multiArray }) {
            input = .multiArray
        } else {
            // String(describing:) 给出可读的枚举名（MLFeatureType.rawValue 是 Int32）。
            let kinds = Set(inputFeatures.values.map { String(describing: $0.type) }).sorted()
            input = .unsupported(kinds.isEmpty ? "none" : kinds.joined(separator: "+"))
        }
        var outputs: [FaceEmbeddingModelShape.Output] = []
        for (name, feature) in description.outputDescriptionsByName {
            guard feature.type == .multiArray, let constraint = feature.multiArrayConstraint else { continue }
            outputs.append(.init(name: name, shape: constraint.shape.map { $0.intValue }))
        }
        return FaceEmbeddingModelShape(input: input, outputs: outputs)
    }

    /// MLMultiArray → [Float]（float32/double/float16）。
    /// **必须尊重 strides**：dataPointer 线性读只在连续内存上成立，非连续数组会静默错序
    /// （读出的向量看起来"合法"，但每个元素都错位）。判定非连续时走逐线性下标取值
    /// （MLMultiArray 的 subscript 遵守 strides；输出只有几百维，性能可忽略）。
    static func floats(from multiArray: MLMultiArray) throws -> [Float] {
        let count = multiArray.count
        guard count > 0 else { throw FaceEmbeddingError.emptyOutput }
        switch multiArray.dataType {
        case .float32, .double, .float16:
            break
        default:
            throw FaceEmbeddingError.invalidOutputShape(multiArray.shape.map { $0.intValue })
        }
        if isContiguous(multiArray) {
            switch multiArray.dataType {
            case .float32:
                let pointer = multiArray.dataPointer.bindMemory(to: Float.self, capacity: count)
                return Array(UnsafeBufferPointer(start: pointer, count: count))
            case .double:
                let pointer = multiArray.dataPointer.bindMemory(to: Double.self, capacity: count)
                return UnsafeBufferPointer(start: pointer, count: count).map { Float($0) }
            case .float16:
                #if arch(arm64)
                // arm64 的零拷贝快路径。
                let pointer = multiArray.dataPointer.bindMemory(to: Float16.self, capacity: count)
                return UnsafeBufferPointer(start: pointer, count: count).map { Float($0) }
                #else
                // x86_64 macOS 没有 Float16（_Float16 被标记为 @available(macOS, unavailable)），
                // 这里不取指针，落到下方的逐元素 Float(truncating:) 路径；读出的数值与
                // arm64 快路径一致，只是多一次装箱。
                break
                #endif
            default:
                break
            }
        }
        var values = [Float](repeating: 0, count: count)
        for index in 0..<count {
            values[index] = Float(truncating: multiArray[index])
        }
        return values
    }

    /// 行主序连续内存判定（最后维步长 1，依次乘以前一维大小）。
    static func isContiguous(_ multiArray: MLMultiArray) -> Bool {
        let shape = multiArray.shape.map { $0.intValue }
        let strides = multiArray.strides.map { $0.intValue }
        guard shape.count == strides.count else { return false }
        var expected = 1
        for index in stride(from: shape.count - 1, through: 0, by: -1) {
            if strides[index] != expected { return false }
            expected *= shape[index]
        }
        return true
    }

}
#endif

// MARK: - 工厂（设置 → 提供者）

public enum FaceEmbeddingModelFactory {
    public static let bundledModelVersion = "2021dec-coreml-v1"
    public static var bundledModelURL: URL? {
        Bundle.module.url(forResource: "SFace", withExtension: "mlpackage", subdirectory: "FaceModels")
    }
    /// TS/原生设置键：模型路径（空 = 随应用分发的 SFace）。
    public static let modelPathSetting = "face_embedding_model_path"
    /// 用户可读的模型版本标签（写进 model_version，便于事后追溯；不参与缓存键的语义判断）。
    public static let modelVersionSetting = "face_embedding_model_version"

    /// 由设置解析嵌入提供者。路径为空 → 内置 SFace；否则必须可加载（失败抛错，禁止静默回退）。
    ///
    /// 路径规范化（对抗审查实测问题）：`~` 必须展开（fileExists 不认 "~"，否则永远
    /// modelNotFound）、软链要解析到目标（否则 stat 的是链接本身，替换目标不会失效）、
    /// 相对路径按进程 CWD 解释——统一成绝对真实路径后再做缓存键与加载。
    public static func make(modelPath: String, modelVersion: String, computeUnits: String = "auto") throws -> FaceEmbeddingProvider {
        let trimmed = modelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard let url = bundledModelURL else {
                throw FaceEmbeddingError.modelNotFound("内置 SFace.mlpackage")
            }
            return try cache.provider(forPath: url.path, version: bundledModelVersion, computeUnits: computeUnits)
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
        return try cache.provider(forPath: url.path, version: modelVersion, computeUnits: computeUnits)
    }

    /// 只取规格（服务层建 analysis_signature 用）：与 `make` 共用缓存与错误语义，
    /// 保证"签名里的模型"与"实际推理用的模型"永远是同一个。
    public static func spec(modelPath: String, modelVersion: String) throws -> FaceEmbeddingSpec {
        try make(modelPath: modelPath, modelVersion: modelVersion).spec
    }

    /// 加载与缓存读写共用锁：同一规格只编译一次，运行时每次推理创建独立请求。
    static let cache = Cache()

    final class Cache: @unchecked Sendable {
        typealias Loader = @Sendable (URL, String) throws -> FaceEmbeddingProvider

        /// provider 缓存条目上限（round-4 性能）。
        ///
        /// 缓存键含「递归 stat 指纹 + computeUnits」：同一路径反复换模型权重/
        /// 计算单元会不断编译新的 CoreML provider（每个都是几十 MB 级模型实例），
        /// 旧实现因此让进程内存无界增长；热路径（一次运行一个模型）不受影响。
        /// 4 个上限覆盖「内置模型 + 用户模型 + 偶发切换」的常见组合，仍保留
        /// 单飞（单飞靠下面的锁：编译在锁内串行，不会重复编译同一份权重）。
        static let maxProviders = 4

        private let lock = NSLock()
        private var providers: [String: FaceEmbeddingProvider] = [:]
        /// 访问序（LRU 近似）：最近命中的 key 在尾部，驱逐时删头部。
        private var recency: [String] = []

        /// 键 = 路径 + 版本 + 递归 stat 指纹（包内每个文件的相对路径 + 大小 + mtime）。
        /// 为什么不是单看目录 stat：原地替换 `.mlmodelc` 包内的权重文件**不会**改变
        /// 目录自身的大小/mtime（对抗审查实测），只按目录 stat 缓存会继续用旧模型。
        ///
        /// **已知边界**：指纹是 stat 而不是内容——若有人把权重换成同尺寸文件并刻意把
        /// mtime 改回原值（`touch -r`），缓存不会失效（进程内继续用已加载的旧模型）。
        /// 内容指纹只在加载时计算，缓存查询只读取文件属性。内容指纹仍然决定 `spec.signature`（换权重 → 新签名 →
        /// 旧观测判过期重算），且一次运行只用**一个**嵌入实例（见 FaceInferenceEngine.init），
        /// 所以"签名与推理不同源"的混写窗口不存在。
        static func key(path: String, version: String, fingerprint: String) -> String {
            "\(path)|\(version)|\(fingerprint)"
        }

        func provider(
            forPath path: String,
            version: String,
            computeUnits: String = "auto",
            loader: Loader? = nil
        ) throws -> FaceEmbeddingProvider {
            let url = URL(fileURLWithPath: path)
            let fingerprint = FaceEmbeddingFingerprint.statFingerprint(of: url)
            guard !fingerprint.isEmpty else {
                throw FaceEmbeddingError.modelNotFound(path)
            }
            let cacheKey = Self.key(path: path, version: version, fingerprint: fingerprint) + "|" + computeUnits
            // Single-flight loading avoids compiling the same weights hundreds of times
            // when multiple sessions start concurrently.
            lock.lock()
            defer { lock.unlock() }
            if let cached = providers[cacheKey] {
                markUsedLocked(cacheKey)
                return cached
            }
            let provider: FaceEmbeddingProvider
            if let loader {
                provider = try loader(url, version)
            } else {
#if canImport(CoreML)
                provider = try CoreMLFaceEmbedder(modelURL: url, modelVersion: version, computeUnits: computeUnits)
#else
                throw FaceEmbeddingError.unsupportedInput("当前平台没有 CoreML，无法加载专用人脸模型")
#endif
            }
            installLocked(provider, for: cacheKey)
            return provider
        }

        /// 命中时把 key 挪到访问序尾部（调用方必须已持 lock）。
        private func markUsedLocked(_ key: String) {
            if let index = recency.firstIndex(of: key) {
                recency.remove(at: index)
            }
            recency.append(key)
        }

        /// 插入新 provider 并按 maxProviders 驱逐最久未使用项（调用方必须已持 lock）。
        ///
        /// 驱逐只丢缓存引用：正在推理的调用方持有 provider 强引用（FaceInferenceEngine
        /// init 时取一次），不会被回收；下次同键请求重新加载，语义与冷启动一致。
        private func installLocked(_ provider: FaceEmbeddingProvider, for key: String) {
            providers[key] = provider
            markUsedLocked(key)
            while recency.count > Self.maxProviders {
                let evicted = recency.removeFirst()
                providers.removeValue(forKey: evicted)
            }
        }

        /// 仅供测试：清空缓存。
        func removeAll() {
            lock.lock()
            defer { lock.unlock() }
            providers.removeAll()
            recency.removeAll()
        }
    }
}
#endif
