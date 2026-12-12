// desktop/native/gather-core/Tests/GatherCoreTests/Face/FaceAnalyzeDecodeTests.swift
// P1（rev-swift 并发复审）：analyze 的照片级落库粒度、失败降级与解码并发 seam。
//
// 覆盖：
// 1. 批事务次数 = ceil(照片数 / batchWindow)——用**真正开事务**并计数的
//    TransactionRunner 替身，在 "face.detect" 起点与 "face.cluster" 相位各取一次计数；
// 2. 批内一张写失败时其余照片仍落库、detectionFailures 只计那一张（降级逐张重试），
//    且不再把整轮污染成 allDetectionsFailed；
// 3. 并发解码 seam（analyze 实际调用的 `decodeConcurrently`，注入计数解码器）：在飞
//    解码数 ≤ concurrency、结果按原索引归位、abort 后不再发起解码；
// 4. 解码并发度纯函数（resolveDecodeConcurrency）：自动值保底、显式更大才覆盖、
//    上限 16、0/负数 = 自动。
//
// 边界：内存 SchemaCurrent + 临时真实文件；解码/推理以闭包替身注入。注入的
// DecodeProvider 不是 @Sendable，analyze 只能走串行分支，所以第 3 项测的是同一个
// 函数的 seam，不是端到端 analyze；端到端并发仍由 -c / -emit-sil 编译探针 + 真机
// 耗时验收覆盖。
import Foundation
import Synchronization
import Testing
import GatherTestSupport
@testable import GatherApplication
@testable import GatherProtocol
@testable import GatherPersistence

/// 计数 + 真实事务的 TransactionRunner 替身。
///
/// 为什么不直接用 PortFakeTransactionRunner：它只数数、不真正开事务，批写入失败时
/// 已经写下的照片不会被回滚——那样「一批一事务」与「批失败降级」两件事都测不出来。
/// 这里把闭包转发给 DBConnection：嵌套仍退化为 SAVEPOINT，语义与生产完全一致。
final class CountingDBTransactionRunner: TransactionRunner {
    private let base: DBConnection
    private let started = Mutex(0)

    init(base: DBConnection) {
        self.base = base
    }

    var transactionCount: Int { started.withLock { $0 } }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        started.withLock { $0 += 1 }
        return try base.transaction(body)
    }
}

/// 进度回调里取样事务计数（闭包捕获可变 var 在 Swift 6 下是硬错误，用类承载）。
final class FaceAnalyzeProgressProbe {
    private let transactions: CountingDBTransactionRunner
    /// "face.detect" 起点（current == 0）时的事务数：此刻只有照片/index_seq 快照读。
    private(set) var countAtDetectStart: Int?
    /// "face.cluster" 相位开始时的事务数：批事务已全部结束、C 阶段尚未开始。
    private(set) var countAtClusterPhase: Int?

    init(transactions: CountingDBTransactionRunner) {
        self.transactions = transactions
    }

    func record(current: Int, total: Int, phase: String) {
        if phase == "face.detect", current == 0, countAtDetectStart == nil {
            countAtDetectStart = transactions.transactionCount
        }
        if phase == "face.cluster" && countAtClusterPhase == nil {
            countAtClusterPhase = transactions.transactionCount
        }
    }
}

/// 并发解码探针：actor 串行化计数（@Sendable 解码闭包只捕获 actor，本身即 Sendable）。
private actor FaceDecodeProbe {
    private var inFlight = 0
    private(set) var maxInFlight = 0
    private(set) var calls = 0

    func enter() {
        inFlight += 1
        calls += 1
        maxInFlight = max(maxInFlight, inFlight)
    }

    func leave() { inFlight -= 1 }

    func snapshot() -> (calls: Int, maxInFlight: Int) { (calls, maxInFlight) }
}

/// 注入解码：把文件路径写进 buffer。推理替身只有 [Data]，用路径才能区分「哪一张照片」。
private func faceDecodeProvider() -> FaceKwService.DecodeProvider {
    { path, _ in Data(path.utf8) }
}

/// 注入推理：每张图 1 张脸；路径后缀命中 `poisonSuffix` 的那张写 quality = 2.0，
/// 故意违反 face_observations.quality 的 CHECK(quality BETWEEN 0 AND 1)，制造
/// 「这一张真的写不进去」的写失败（不是伪造仓储错误）。
private func faceInferenceProvider(poisonSuffix: String?) -> FaceKwService.FaceInferenceProvider {
    { images, _, _ in
        images.map { image in
            let path = String(decoding: image, as: UTF8.self)
            let quality = isPoisoned(path: path, suffix: poisonSuffix) ? 2.0 : 1.0
            return FaceInferenceItem(observations: [
                FaceInferenceObservation(
                    bbox: [0.1, 0.1, 0.2, 0.2],
                    confidence: 0.9,
                    embedding: [1, 0],
                    quality: quality)
            ])
        }
    }
}

private func isPoisoned(path: String, suffix: String?) -> Bool {
    guard let suffix else { return false }
    return path.hasSuffix(suffix)
}

/// 只覆盖本用例关心的两个键：批窗口与推理 worker 数（其余走 SettingsKey 默认值）。
private func faceSettings(batchWindow: String, inferenceWorkers: String) -> any SettingsReading {
    ClosureSettingsReader { key in
        switch key {
        case .faceDecodeConcurrency: return batchWindow
        case .faceInferenceParallelWorkers: return inferenceWorkers
        default: return nil
        }
    }
}

/// 生产 init 装配：真实 Repo + 计数事务端口 + 注入解码/推理；交付端口用测试替身
/// （analyze 不碰交付层，走到会立刻抛 unimplemented）。
private func makeFaceService(
    db: DBConnection,
    transactions: CountingDBTransactionRunner,
    settings: any SettingsReading,
    inference: @escaping FaceKwService.FaceInferenceProvider
) -> FaceKwService {
    FaceKwService(
        photoRepo: PhotoRepo(connection: db),
        sessionRepo: SessionRepo(connection: db),
        faceRepo: FaceRepo(connection: db),
        personRepo: PersonRepo(connection: db),
        feedback: FaceFeedbackRepo(connection: db),
        analysisRuns: AnalysisRunRepo(connection: db),
        deliveryItems: DeliveryRepo(connection: db),
        transactions: transactions,
        settings: settings,
        decodeProvider: faceDecodeProvider(),
        inferenceProvider: inference,
        delivery: PortFakeDeliveryAdapter(module: .faceKeyword)
    )
}

@Suite("FaceKwService.analyze：批事务粒度与失败降级")
struct FaceAnalyzeDecodeTests {
    /// 每批一事务：9 张照片 / 批窗口 2 = 5 个批事务。
    /// worker 数固定 "1"，照片按连续下标攒批（否则批组成随轮询变化，ceil 不成立）。
    @Test func batchTransactionCountMatchesCeilOfPhotosPerWindow() async throws {
        let photoCount = 9
        let batchWindow = 2
        let db = try makeTestDB()
        defer { db.close() }
        let dir = try makeTempDir(prefix: "gather-face-batch")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let session = try SessionRepo(connection: db).create(name: "Batches", source: "folder")
        for index in 0..<photoCount {
            let path = try writeTempFile(in: dir, name: "p\(index).jpg")
            try insertPhoto(db, id: "p\(index)", sessionId: session.id, filepath: path)
        }
        let runner = CountingDBTransactionRunner(base: db)
        let probe = FaceAnalyzeProgressProbe(transactions: runner)
        let service = makeFaceService(
            db: db,
            transactions: runner,
            settings: faceSettings(batchWindow: "\(batchWindow)", inferenceWorkers: "1"),
            inference: faceInferenceProvider(poisonSuffix: nil)
        )

        let result = try await service.analyze(
            sessionId: session.id,
            detectorPath: "detector",
            encoderPath: "encoder",
            onProgress: { current, total, phase in
                probe.record(current: current, total: total, phase: phase)
            }
        )

        #expect(result.status == "done")
        #expect(result.detectionFailures == 0)
        let atDetectStart = try #require(probe.countAtDetectStart)
        #expect(atDetectStart == 1, "face.detect 之前只应有快照读事务")
        let atClusterPhase = try #require(probe.countAtClusterPhase)
        let expectedBatches = (photoCount + batchWindow - 1) / batchWindow
        #expect(expectedBatches == 5)
        #expect(atClusterPhase - atDetectStart == expectedBatches,
                "照片级写入必须每批一个事务：ceil(9 / 2) == 5")
        let states = try FaceRepo(connection: db).getAnalysisStates(session.id)
        #expect(states.count == photoCount)
    }

    /// 批内一张写失败：其余照片照常落库，detectionFailures 只计那一张。
    /// 5 张 / 批窗口 2 ⇒ 批 = [p0,p1] [p2,p3] [p4]；p3 落库时违反 CHECK 失败。
    @Test func singleWriteFailureKeepsTheRestOfTheBatch() async throws {
        let photoCount = 5
        let batchWindow = 2
        let poison = "p3.jpg"
        let db = try makeTestDB()
        defer { db.close() }
        let dir = try makeTempDir(prefix: "gather-face-batch-fail")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let session = try SessionRepo(connection: db).create(name: "BatchFailure", source: "folder")
        for index in 0..<photoCount {
            let path = try writeTempFile(in: dir, name: "p\(index).jpg")
            try insertPhoto(db, id: "p\(index)", sessionId: session.id, filepath: path)
        }
        let runner = CountingDBTransactionRunner(base: db)
        let probe = FaceAnalyzeProgressProbe(transactions: runner)
        let service = makeFaceService(
            db: db,
            transactions: runner,
            settings: faceSettings(batchWindow: "\(batchWindow)", inferenceWorkers: "1"),
            inference: faceInferenceProvider(poisonSuffix: poison)
        )

        let result = try await service.analyze(
            sessionId: session.id,
            detectorPath: "detector",
            encoderPath: "encoder",
            onProgress: { current, total, phase in
                probe.record(current: current, total: total, phase: phase)
            }
        )

        // 一张失败不再放大成「整轮全失败」：状态仍是 done，失败数只 1。
        #expect(result.status == "done")
        #expect(result.detectionFailures == 1)
        let faces = FaceRepo(connection: db)
        let states = try faces.getAnalysisStates(session.id)
        #expect(Set(states.keys) == Set(["p0", "p1", "p2", "p4"]),
                "批事务里失败的一张不应连坐同批的另一张（p2）与其它批")
        let observations = try faces.getObservations(session.id)
        #expect(Set(observations.map(\.photoId)) == Set(["p0", "p1", "p2", "p4"]))
        // 快照 1 + 批事务 3 + 降级重试 2（失败批的 p2、p3 各一次）= 6。
        let atClusterPhase = try #require(probe.countAtClusterPhase)
        #expect(atClusterPhase == 6, "批失败后应降级为逐张重试，而非整批放弃")
    }

    /// 字节路径的并发解码 seam。注入计数解码器后
    /// 可观测「在飞上限 / 索引归位 / abort 后不再解码」三件事。
    @Test func decodeSeamBoundsInFlightAndKeepsIndexPlacement() async throws {
        let probe = FaceDecodeProbe()
        let paths = (0..<16).map { "photo-\($0).raw" }
        // 乱序 + 跨多片：返回值必须按原索引归位，而不是按完成序。
        let indices = [15, 3, 7, 0, 11, 5, 9, 1, 13, 2, 6, 4]
        let decoded = await FaceKwService.decodeConcurrently(
            indices: indices,
            paths: paths,
            maxDimension: 512,
            concurrency: 3,
            signal: JobAbortSignal(),
            using: { path, _ in
                await probe.enter()
                // 主动让出执行权让解码重叠：无上限实现会把 12 张全部拉起。
                for _ in 0..<8 { await Task.yield() }
                await probe.leave()
                return Data(path.utf8)
            })
        let snapshot = await probe.snapshot()
        #expect(snapshot.maxInFlight <= 3, "在飞解码数不得超过 concurrency")
        #expect(snapshot.maxInFlight >= 2, "解码应当真的重叠，而不是被串行化")
        #expect(snapshot.calls == indices.count)
        #expect(decoded.count == indices.count)
        for index in indices {
            let buffer = try #require(decoded[index])
            #expect(buffer == Data(paths[index].utf8), "结果必须归位到原索引")
        }
    }

    /// abort 后不得再发起解码（默认 provider 在 abort 后先抛，解码本就不该发生）。
    @Test func decodeSeamDoesNotDecodeAfterAbort() async {
        let signal = JobAbortSignal()
        signal.abort()
        let probe = FaceDecodeProbe()
        let decoded = await FaceKwService.decodeConcurrently(
            indices: [0, 1, 2, 3, 4],
            paths: ["a", "b", "c", "d", "e"],
            maxDimension: 512,
            concurrency: 2,
            signal: signal,
            using: { path, _ in
                await probe.enter()
                await probe.leave()
                return Data(path.utf8)
            })
        #expect(decoded.isEmpty)
        let snapshot = await probe.snapshot()
        #expect(snapshot.calls == 0, "abort 后不得再发起解码")
    }

    /// 解码并发度：自动值保底，显式更大才覆盖（旧实现「设 2」反而把并发从 6 降到 2）。
    @Test func decodeConcurrencyKeepsAutoFloor() {
        #expect(FaceKwService.resolveDecodeConcurrency(parallelWorkers: 1, processorCount: 16) == 6)
        #expect(FaceKwService.resolveDecodeConcurrency(parallelWorkers: 1, processorCount: 4) == 2)
        #expect(FaceKwService.resolveDecodeConcurrency(parallelWorkers: 1, processorCount: 1) == 1)
        #expect(FaceKwService.resolveDecodeConcurrency(parallelWorkers: 2, processorCount: 16) == 6,
                "显式更小不得把自动值拉低")
        #expect(FaceKwService.resolveDecodeConcurrency(parallelWorkers: 8, processorCount: 16) == 8)
        #expect(FaceKwService.resolveDecodeConcurrency(parallelWorkers: 99, processorCount: 16) == 16)
        #expect(FaceKwService.resolveDecodeConcurrency(parallelWorkers: 0, processorCount: 16) == 6)
        #expect(FaceKwService.resolveDecodeConcurrency(parallelWorkers: -3, processorCount: 16) == 6)
    }

    @Test func sourcePixelWindowsBoundBufferedAndNewlyDecodedFramesTogether() {
        let normal = FaceKwService.directPixelWindows(maxDimension: 2048, batchWindow: 4, decodeConcurrency: 6)
        #expect(normal.batchWindow == 2)
        #expect(normal.decodeConcurrency == 2)
        let large = FaceKwService.directPixelWindows(maxDimension: 8192, batchWindow: 8, decodeConcurrency: 16)
        #expect(large.batchWindow == 1)
        #expect(large.decodeConcurrency == 1)
        let small = FaceKwService.directPixelWindows(maxDimension: 640, batchWindow: 4, decodeConcurrency: 6)
        #expect(small.batchWindow == 4)
        #expect(small.decodeConcurrency == 6)
    }

    @Test func largerNEFPrefetchKeepsTheDefaultBudgetForOtherWorkloads() {
        let gib: UInt64 = 1024 * 1024 * 1024
        func capacity(
            _ paths: [String], size: Int = 2048, memory: UInt64 = 16 * gib, batch: Int = 4, workers: Int = 6
        ) -> (Int, Int) {
            FaceKwService.directPixelPrefetchCapacity(
                maxDimension: size, decodeConcurrency: 2, frameLimit: 3, configuredBatchWindow: batch,
                configuredDecodeConcurrency: workers, physicalMemory: memory, pendingPaths: paths)
        }
        #expect(capacity(["a.NEF", "b.nef"]) == (3, 4))
        #expect(capacity(["a.NEF", "b.jpg"]) == (2, 3))
        #expect(capacity(["a.NEF"], size: 4096) == (2, 3))
        #expect(capacity(["a.NEF"], memory: 8 * gib) == (2, 3))
        #expect(capacity(["a.NEF"], batch: 2) == (2, 3))
        #expect(capacity(["a.NEF"], workers: 2) == (2, 3))
    }

    @Test(arguments: [2, 3])
    func prefetchedPixelStepsKeepOrderAndDecodeWhileConsuming(workers: Int) async throws {
        let nextDecode = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let timeout = Task {
            try? await Task.sleep(for: .seconds(3))
            nextDecode.continuation.finish()
        }
        defer { timeout.cancel() }
        let probe = FaceDecodeProbe()
        let plan: [FacePlannedStep] = [.cached(0), .analyze(1), .analyze(2), .missing(3), .analyze(4), .analyze(5)]
        var seen: [Int?] = []
        let frameLimit = workers + 1
        try await FaceKwService.forEachPrefetchedFaceStep(
            plan, decodeConcurrency: workers, frameLimit: frameLimit, signal: JobAbortSignal(),
            decode: { index -> Int? in
                await probe.enter()
                if index == workers + 2 { nextDecode.continuation.yield(()) }
                await Task.yield()
                await probe.leave()
                return index == 2 ? nil : index
            },
            consume: { step, image in
                if step.decodeIndex == 1 {
                    var started = nextDecode.stream.makeAsyncIterator()
                    #expect(await started.next() != nil, "第一张推理期间已启动下一轮解码")
                    let snapshot = await probe.snapshot()
                    #expect(snapshot.calls <= frameLimit, "正在消费的帧仍占用一个像素槽")
                }
                seen.append(image)
            })
        #expect(seen == [nil, 1, nil, nil, 4, 5])
        let result = await probe.snapshot()
        #expect(result.calls == 4)
        #expect(result.maxInFlight <= workers)
    }

    @Test func cancellingPixelConsumptionStopsTheOrderedSequence() async throws {
        let signal = JobAbortSignal()
        var consumed: [Int] = []
        await #expect(throws: JobCancelledError.self) {
            try await FaceKwService.forEachPrefetchedFaceStep(
                (0..<8).map(FacePlannedStep.analyze), decodeConcurrency: 2, frameLimit: 3,
                signal: signal, decode: { $0 },
                consume: { _, image in
                    consumed.append(try #require(image))
                    signal.abort()
                })
        }
        #expect(consumed == [0])
    }

    @Test func sixSlotPreparationKeepsAStalledFirstPhotoWithinBudget() async throws {
        let following = AsyncStream<Int>.makeStream()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(3))
            following.continuation.finish()
        }
        defer { timeout.cancel() }
        let probe = FaceDecodeProbe()
        var consumed: [Int?] = []
        try await FaceKwService.forEachPrefetchedFaceStep(
            (0..<18).map(FacePlannedStep.analyze), decodeConcurrency: 6, frameLimit: 6,
            signal: JobAbortSignal(),
            decode: { index -> Int? in
                await probe.enter()
                if index == 0 {
                    var completions = following.stream.makeAsyncIterator()
                    for _ in 1..<6 { #expect(await completions.next() != nil) }
                } else if index < 6 {
                    following.continuation.yield(index)
                }
                await probe.leave()
                return index == 2 ? nil : index
            },
            consume: { step, result in
                if step.decodeIndex == 0 { #expect(await probe.snapshot().calls == 6) }
                consumed.append(result)
            })
        #expect(consumed == (0..<18).map { $0 == 2 ? nil : $0 })
        #expect(await probe.snapshot().maxInFlight <= 6)
    }
}
