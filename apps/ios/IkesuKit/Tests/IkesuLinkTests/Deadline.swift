import Foundation
import os
@testable import IkesuLink

/// 上限までに戻らなかった（壊れた作りで、待ちが永久に返らないのを防ぐ。待つためではない）
struct WaitTimeout: Error, CustomStringConvertible {
    let seconds: Double
    var description: String { "\(seconds)秒の上限までに戻らなかった" }
}

/// 本体の結果を、上限つきで待つ。上限を過ぎたら WaitTimeout を投げる（本体の Task は残るが、試験は進む）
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

/// 流れ（events）の受け箱。読み手（試験）が求めた時だけ、転送の Task が流れから1件引いて渡す。
/// 求めていない間は流れを読まないので、流れの buffer（bufferingOldest）の溢れを試験が見られる。
/// 反復子を試験の Task の間で渡さないため、箱はアクターにする
actor EventMailbox {
    private var pendingTake: CheckedContinuation<LinkEvent?, Never>?
    private var demandWaiter: CheckedContinuation<Void, Never>?
    private var finished = false

    /// 転送の Task が、次の要求を待つ
    func awaitDemand() async {
        if pendingTake != nil || finished { return }
        await withCheckedContinuation { demandWaiter = $0 }
    }

    /// 転送の Task が、流れから引いた1件（nil なら流れの終わり）を渡す
    func deliver(_ event: LinkEvent?) {
        if event == nil { finished = true }
        if let c = pendingTake { pendingTake = nil; c.resume(returning: event) }
    }

    /// 読み手が1件を求める（流れの終わりなら nil）
    func take() async -> LinkEvent? {
        if finished { return nil }
        return await withCheckedContinuation { c in
            pendingTake = c
            demandWaiter?.resume()
            demandWaiter = nil
        }
    }
}

/// リンクの流れを、上限つきで1件ずつ読む（リンクごとに1つ作る）
struct EventReader: Sendable {
    private let box = EventMailbox()

    init(_ link: RelayLink) {
        let box = self.box
        let stream = link.events
        Task {
            var iterator = stream.makeAsyncIterator()
            while true {
                await box.awaitDemand()
                let event = await iterator.next()
                await box.deliver(event)
                if event == nil { break }
            }
        }
    }

    func next() async throws -> LinkEvent? {
        let box = self.box
        return try await withDeadline { await box.take() }
    }
}
