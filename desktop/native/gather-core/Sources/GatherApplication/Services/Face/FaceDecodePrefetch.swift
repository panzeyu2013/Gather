import Foundation

enum FacePlannedStep {
    case missing(Int)
    case unreadable(Int)
    case cached(Int)
    case analyze(Int)

    var decodeIndex: Int? {
        if case .analyze(let index) = self { return index }
        return nil
    }
}

extension FaceKwService {
    static func directPixelPrefetchCapacity(
        maxDimension: Int,
        decodeConcurrency: Int,
        frameLimit: Int,
        configuredBatchWindow: Int,
        configuredDecodeConcurrency: Int,
        physicalMemory: UInt64,
        pendingPaths: some Sequence<String>
    ) -> (decodeConcurrency: Int, frameLimit: Int) {
        // At the default NEF size, three decoders can keep Vision supplied
        // through cold reads. A fourth slot adds at most 32 MiB to the
        // source-frame estimate. Respect smaller user-selected batch windows.
        guard maxDimension == 2048, frameLimit == 3, configuredBatchWindow >= 4,
              configuredDecodeConcurrency >= 3,
              physicalMemory >= 16 * 1024 * 1024 * 1024,
              pendingPaths.allSatisfy({ ($0 as NSString).pathExtension.lowercased() == "nef" })
        else { return (decodeConcurrency, frameLimit) }
        return (3, 4)
    }

    /// Prepare photos ahead and consume results in plan order. In-flight
    /// work, ready results, and the current result share one frame limit.
    static func forEachPrefetchedFaceStep<Buffer: Sendable>(
        _ plan: [FacePlannedStep],
        decodeConcurrency: Int,
        frameLimit: Int,
        signal: JobAbortSignal,
        decode: @escaping @Sendable (Int) async throws -> Buffer?,
        consume: (FacePlannedStep, Buffer?) async throws -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: (Int, Buffer?).self) { group in
            defer { group.cancelAll() }
            var pending = plan.lazy.compactMap(\.decodeIndex).makeIterator()
            // A nil value is a completed decode failure. A missing key is still pending.
            var ready: [Int: Buffer?] = [:]
            var inFlight = 0

            func fill(reserving current: Int) {
                while inFlight < decodeConcurrency,
                      inFlight + ready.count + current < frameLimit,
                      !signal.aborted, !Task.isCancelled, let index = pending.next() {
                    group.addTask {
                        guard !signal.aborted, !Task.isCancelled else { throw JobCancelledError() }
                        return (index, try await decode(index))
                    }
                    inFlight += 1
                }
            }

            fill(reserving: 0)
            for step in plan {
                if signal.aborted || Task.isCancelled { throw JobCancelledError() }
                guard let index = step.decodeIndex else {
                    try await consume(step, nil)
                    continue
                }

                while ready[index] == nil {
                    if signal.aborted || Task.isCancelled { throw JobCancelledError() }
                    guard let (completed, image) = try await group.next() else {
                        throw FaceKwServiceError.workersInitFailed
                    }
                    inFlight -= 1
                    ready.updateValue(image, forKey: completed)
                    fill(reserving: 0)
                }

                do {
                    let image = ready.removeValue(forKey: index) ?? nil
                    fill(reserving: 1)
                    try await consume(step, image)
                }
                fill(reserving: 0)
            }
        }
    }
}
