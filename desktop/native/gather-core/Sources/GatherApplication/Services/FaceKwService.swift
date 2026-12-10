// Coordinates face analysis, review and metadata delivery. Each run chooses one
// engine. The system engine returns entity assignments; Vision + Core ML returns
// identity vectors. Both publish through the same observation and cluster stores.
import Foundation
import GatherAnalysis
import GatherPersistence
import GatherDelivery
import GatherProtocol


/// TS: FaceKwService（desktop/src/main/services/face-kw/face-kw.service.ts）。
public final class FaceKwService {
    /// TS: onProgress({ current, total, phase })。
    public typealias ProgressHandler = (Int, Int, String) -> Void
    /// TS: imageService.getPreview(filepath, maxDimension, 0, false) → buffer；
    /// 解码失败返回 nil（对应 getPreview reject）。
    public typealias DecodeProvider = (String, Int) async -> Data?
    /// TS: FaceInferenceWorker.analyzeBatch(images, config, signal) →
    /// 逐图 FaceInferenceBatchItem（与输入序对齐；单图失败不拖垮整批）。
    public typealias FaceInferenceProvider = ([Data], FaceInferenceConfig, JobAbortSignal?) async throws -> [FaceInferenceItem]
    public typealias SystemAnalysisProvider = (
        [SystemFaceAsset], URL, Int, SystemFaceAnalysisMode, Set<String>?,
        @escaping @Sendable () -> Bool, ((Int, Int) -> Void)?, (() -> Void)?
    ) async throws -> [String: [SystemFace]]
    /// Computes Vision + Core ML groups from normalized identity vectors.
    public typealias FaceClusterProvider = ([EmbeddingEntry], Double, Int, FaceClusterOptions, ((Int, Int) -> Void)?, (() throws -> Void)?) throws -> FaceClusterResult

    /// Quality and ambiguity controls for grouping.
    public struct FaceClusterOptions: Sendable {
        /// 只有 quality ≥ 此值的点能成为核心点或扩展簇（0 = 不设门槛）。
        /// 低质量点仍可被吸收为边界点——不会从结果里消失，只是不能"带簇"。
        public var coreQualityFloor: Double
        /// Legacy DBSCAN option for injected clustering providers.
        public var retryMinSamples: Int?
        public var ambiguityMargin: Double
        public var separations: [FaceIdentitySeparation] = []

        public static let disabled = FaceClusterOptions(coreQualityFloor: 0, retryMinSamples: nil)

        public init(coreQualityFloor: Double = 0, retryMinSamples: Int? = nil, ambiguityMargin: Double = 0.01) {
            self.coreQualityFloor = coreQualityFloor
            self.retryMinSamples = retryMinSamples
            self.ambiguityMargin = ambiguityMargin
        }
    }

    /// TS: MAX_PREVIEW_MEMBERS（getClusters 的成员截断窗口）。
    /// 簇卡片携带的成员上限。仓库层已把成员全量取出（ClusterMember 不含缩略图，
    /// 单条约 250 B），12 ≈ 3 KB/簇，远小于一张预览图；上限只影响**载荷裁剪**，
    /// 不影响聚类/合并/绑定语义（按成员计数的地方都在仓库层）。
    static let maxPreviewMembers = 12

    /// Older settings sliders could save 1, below the service's two-photo minimum.
    public static func configuredMinimumSamples(from settings: any SettingsReading) -> Double {
        let value = settings.double(.defaultMinSamples)
        return value == 1 ? 2 : value
    }

    /// P1-1：仓储依赖一律走 Persistence 端口（any XxxRepository），具体 SQLite
    /// Repo 只在组合根构造；测试可用 fake 替换。
    let photoRepo: any PhotoRepository
    let sessionRepo: any SessionRepository
    let faceRepo: any FaceRepository
    let personRepo: any PersonRepository
    /// WP3b-2：身份反馈、簇成员写、analysis_runs、交付项读取全部下沉到 Persistence；
    /// 事务经 TransactionRunner（嵌套退化为 SAVEPOINT）。
    let feedback: any FaceFeedbackRepository
    let analysisRuns: any AnalysisRunRepository
    /// R2：写回镜像只读交付项 + 基线，构造点收窄到 2 方法窄端口（不再持整个交付仓储）。
    let deliveryItems: any DeliveryItemBaselineReading
    let transactions: any TransactionRunner
    /// 设置读取端口（#9）：数值与字符串设置统一走端口（原本是两个闭包）。
    let settings: any SettingsReading
    /// TS: imageService 注入。
    let decodeProvider: DecodeProvider?
    /// TS: FaceInferenceWorker 注入（默认走 FaceInferenceEngine）。
    let inferenceProvider: FaceInferenceProvider?
    let systemFaceDirectory: URL?
    let systemAnalyzer: SystemAnalysisProvider

    public var selectedAnalysisBackend: FaceAnalysisBackend {
        FaceAnalysisBackend(rawValue: settings.string(.faceAnalysisBackend)) ?? .defaultBackend
    }

    public var activeAnalysisBackend: FaceAnalysisBackend {
        resolveAnalysisBackend(selectedAnalysisBackend)
    }

    func resolveAnalysisBackend(_ preference: FaceAnalysisBackend) -> FaceAnalysisBackend {
        guard preference == .automatic else { return preference }
        return systemFaceDirectory == nil ? .visionCoreML : .fused
    }

    public var systemAnalyzerAvailable: Bool { systemFaceDirectory != nil }
    /// TS: clusterFacesInWorker 注入。
    let clusterProvider: FaceClusterProvider
    /// TS: writebackService 注入（3.4 Wave 实现）。
    let writebackProvider: FaceWritebackProvider?
    /// 交付适配器（WP2c：module 固定 .faceKeyword）：writeback 镜像 + confirm/cleanup。
    let delivery: any DeliveryModuleAdapter

    /// TS: controllers（Map<sessionId, AbortController>）。
    var controllers: [String: JobAbortSignal] = [:]
    private var pendingSystemCacheRemoval = Set<String>()
    let controllersLock = NSLock()

    /// F0 复核缓存：key 含 session/cluster/includeResolved/thresholds；value 带
    /// 廉价 DB revision，写入路径变化后 key 版本不匹配即自动 miss。
    struct ReviewCacheEntry {
        let revision: String
        let summaries: [FaceReviewClusterSummary]
        let sortedItems: [FaceReviewItem]
        /// memberId → 在 sortedItems 中的位置：翻页时 O(1) 定位，不再每页 O(n) 扫。
        let indexByMemberId: [Int: Int]
        let suspectTotal: Int
    }
    var reviewCache: [String: ReviewCacheEntry] = [:]
    let reviewCacheLock = NSLock()

    /// 同步锁临界区辅助（Swift 6 并发检查：async 上下文不可直接拿 NSLock）。
    func controller(for sessionId: String) -> JobAbortSignal? {
        controllersLock.lock()
        defer { controllersLock.unlock() }
        return controllers[sessionId]
    }

    func claimController(_ signal: JobAbortSignal, for sessionId: String) throws {
        controllersLock.lock()
        defer { controllersLock.unlock() }
        guard controllers[sessionId] == nil else { throw FaceKwServiceError.analysisRunning }
        controllers[sessionId] = signal
    }

    func removeControllerIfCurrent(_ signal: JobAbortSignal, for sessionId: String) {
        controllersLock.lock()
        var removeCache = false
        if controllers[sessionId] === signal {
            controllers.removeValue(forKey: sessionId)
            removeCache = pendingSystemCacheRemoval.remove(sessionId) != nil
        }
        controllersLock.unlock()
        if removeCache { removeSystemCache(sessionId) }
    }

    /// After a workspace is deleted, cancel active analysis and wait for its owner to
    /// release the analyzer before removing that workspace's derived index.
    public func discardSystemFaceCache(sessionId: String) {
        guard systemFaceDirectory != nil else { return }
        controllersLock.lock()
        let signal = controllers[sessionId]
        if signal != nil { pendingSystemCacheRemoval.insert(sessionId) }
        controllersLock.unlock()
        if let signal { signal.abort() }
        else { removeSystemCache(sessionId) }
    }

    private func removeSystemCache(_ sessionId: String) {
        guard let root = systemFaceDirectory else { return }
        let url = SystemFaceAnalyzer.workingDirectory(for: sessionId, under: root)
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // A workspace that used the Vision track may have no index.
        } catch {
            GatherLogger.log("Could not remove the workspace's system face index: \(error)", level: .warn)
        }
    }

    public init(
        photoRepo: any PhotoRepository,
        sessionRepo: any SessionRepository,
        faceRepo: any FaceRepository,
        personRepo: any PersonRepository,
        feedback: any FaceFeedbackRepository,
        analysisRuns: any AnalysisRunRepository,
        deliveryItems: any DeliveryItemBaselineReading,
        transactions: any TransactionRunner,
        settings: any SettingsReading = ClosureSettingsReader { _ in nil },
        decodeProvider: DecodeProvider? = nil,
        inferenceProvider: FaceInferenceProvider? = nil,
        systemFaceDirectory: URL? = nil,
        systemAnalyzer: @escaping SystemAnalysisProvider = SystemFaceAnalyzer.analyze,
        clusterProvider: @escaping FaceClusterProvider = { entries, eps, minPts, options, onProgress, isCancelled in
            try FaceClusterer.groupIdentities(
                entries: entries,
                similarityThreshold: eps,
                minSamples: minPts,
                coreQualityFloor: options.coreQualityFloor,
                ambiguityMargin: options.ambiguityMargin, separations: options.separations,
                onProgress: onProgress,
                isCancelled: isCancelled)
        },
        writebackProvider: FaceWritebackProvider? = nil,
        delivery: any DeliveryModuleAdapter
    ) {
        self.photoRepo = photoRepo
        self.sessionRepo = sessionRepo
        self.faceRepo = faceRepo
        self.personRepo = personRepo
        self.feedback = feedback
        self.analysisRuns = analysisRuns
        self.deliveryItems = deliveryItems
        self.transactions = transactions
        self.settings = settings
        self.decodeProvider = decodeProvider
        self.inferenceProvider = inferenceProvider
        self.systemFaceDirectory = systemFaceDirectory
        self.systemAnalyzer = systemAnalyzer
        self.clusterProvider = clusterProvider
        self.writebackProvider = writebackProvider
        // WP3b-2：不再按 connection 自建 coordinator（Application 不持 DBConnection）。
        // 组合根注入交付适配器；测试经 ServiceConstructionTestSupport 的兼容 init 装配。
        self.delivery = delivery
    }
}
