import Foundation
import os

/// 上限までに戻らなかった（壊れた作りで、待ちが永久に返らないのを防ぐ。待つためではない）
struct WaitTimeout: Error, CustomStringConvertible {
    let seconds: Double
    var description: String { "\(seconds)秒の上限までに戻らなかった" }
}

/// 本体の結果を、上限つきで待つ。上限を過ぎたら WaitTimeout を投げる（本体の Task は残るが、試験は進む）
/// （IkesuLinkTests/Deadline.swift と同じ中身。試験ターゲットが別なので、ここにも置く）
func withDeadline<T: Sendable>(_ seconds: Double = 5, _ body: @escaping @Sendable () async -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, any Error>) in
        let once = OSAllocatedUnfairLock(initialState: false)
        let finish: @Sendable (T?) -> Void = { value in
            let first = once.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            guard first else { return }
            if let value { c.resume(returning: value) } else { c.resume(throwing: WaitTimeout(seconds: seconds)) }
        }
        Task { finish(await body()) }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            finish(nil)
        }
    }
}

/// 状態が合うまで上限つきで待つ（待つ時間を決めない。条件を見て、合ったら戻る）。上限までに合わなければ WaitTimeout を投げる。
/// 条件は、見るだけの物にする（この中で、状態を変えない）
func until(_ seconds: Double = 5, _ condition: @escaping @Sendable () async -> Bool) async throws {
    _ = try await withDeadline(seconds) { () async -> Bool in
        while !(await condition()) { await Task.yield() }
        return true
    }
}
