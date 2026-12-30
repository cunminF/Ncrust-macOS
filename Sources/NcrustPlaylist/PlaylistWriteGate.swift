import Foundation

/// 全局写闸门：严格串行执行 + 相邻两次写入结束到下次开始的最小间隔（默认 2s）。
/// 用 Task 链串接而非在 actor 内直接 await 持锁块，避免 actor 重入导致并发穿闸。
public actor PlaylistWriteGate {
    public static let shared = PlaylistWriteGate()

    private nonisolated let minIntervalMs: Int64
    private nonisolated let nowMs: @Sendable () -> Int64
    private nonisolated let sleepMs: @Sendable (Int64) async throws -> Void

    private var chain: Task<Void, Never>?
    private var lastFinishedAtMs: Int64?

    public init(
        minIntervalMs: Int64 = PlaylistProtocol.minWriteIntervalMs,
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        sleepMs: @escaping @Sendable (Int64) async throws -> Void = { ms in
            try await Task.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)
        }
    ) {
        self.minIntervalMs = minIntervalMs
        self.nowMs = nowMs
        self.sleepMs = sleepMs
    }

    private func lastFinished() -> Int64? { lastFinishedAtMs }
    private func markFinished(_ at: Int64) { lastFinishedAtMs = at }

    public func run<T: Sendable>(_ block: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = chain
        let task = Task { () throws -> T in
            if let previous { await previous.value }
            if let last = self.lastFinished() {
                let wait = self.minIntervalMs - (self.nowMs() - last)
                if wait > 0 { try await self.sleepMs(wait) }
            }
            do {
                let value = try await block()
                self.markFinished(self.nowMs())
                return value
            } catch {
                self.markFinished(self.nowMs())
                throw error
            }
        }
        chain = Task { _ = try? await task.value }
        return try await task.value
    }
}
