import Foundation
import os
import IkesuProtocol

/// 受信待ちの列（RelayLink.events の中身）。件数と量を自分で数えるので、上限を決められる。
/// 積む側（受信の Task）は待たない（ロックの中だけで積んで戻る）。取り出す側（events の流れ）は、1件ずつ待って取る。
/// 上限: 件数は `maxCount`（既定 256）まで、量は `maxBytes`（既定 160,000,000）まで。**待ちが空の時は、1件は量に関係なく積む**（件数の上限は 1 以上なので、空の時は必ず入る）。
/// どちらかを超えたら `.overflow` を返す（呼ぶ側が、今までどおり overflow で閉じる）。
final class EventQueue: Sendable {
    enum PushResult: Equatable, Sendable { case enqueued, overflow, closed }

    static let defaultMaxCount = 256
    static let defaultMaxBytes = 160_000_000

    private struct Entry {
        let event: LinkEvent
        let weight: Int
    }

    private struct State {
        var entries: [Entry] = []
        var bytes = 0
        var finished = false       // 積む側の終わり（積んだ物は、残らず取り出せる）
        var refused = 0            // 上限で断った数（試験が見る）
        var cancelled = false      // 取り出す側が取り消した（以後は積まない・残りは捨てる）
        var waiter: CheckedContinuation<LinkEvent?, Never>?
    }

    private let maxCount: Int
    private let maxBytes: Int
    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(maxCount: Int = EventQueue.defaultMaxCount, maxBytes: Int = EventQueue.defaultMaxBytes) {
        self.maxCount = maxCount
        self.maxBytes = maxBytes
    }

    /// 1件積む。weight は、その物の大きさ（バイト）。待っている取り出しがあれば、直接渡す
    func push(_ event: LinkEvent, weight: Int) -> PushResult {
        enum Action { case handOff(CheckedContinuation<LinkEvent?, Never>), stored, overflow, closed }
        let action: Action = lock.withLock { s in
            if s.cancelled || s.finished { return .closed }
            if let w = s.waiter {
                s.waiter = nil
                return .handOff(w)
            }
            let fitsCount = s.entries.count < maxCount
            let fitsBytes = s.entries.isEmpty || weight <= maxBytes - s.bytes
            guard fitsCount, fitsBytes else { s.refused += 1; return .overflow }
            s.entries.append(Entry(event: event, weight: weight))
            s.bytes += weight
            return .stored
        }
        switch action {
        case .handOff(let w):
            w.resume(returning: event)
            return .enqueued
        case .stored: return .enqueued
        case .overflow: return .overflow
        case .closed: return .closed
        }
    }

    /// 次の1件を取り出す。無ければ待つ。積む側が終わり、残りが無ければ nil。待っている Task が取り消されたら nil（永久に待たない）
    func next() async -> LinkEvent? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<LinkEvent?, Never>) in
                enum Step { case value(LinkEvent?), stored(CheckedContinuation<LinkEvent?, Never>?) }
                let step: Step = lock.withLock { s in
                    if !s.entries.isEmpty {
                        let e = s.entries.removeFirst()
                        s.bytes -= e.weight
                        return .value(e.event)
                    }
                    if s.finished || s.cancelled { return .value(nil) }
                    let old = s.waiter   // 2つの Task が同時に待つことは無いが、起きても落ちないよう、前の待ちは nil で返す
                    s.waiter = c
                    return .stored(old)
                }
                switch step {
                case .value(let e): c.resume(returning: e)
                case .stored(let old): old?.resume(returning: nil)
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    /// 積む側の終わり。積んだ物は取り出せる。待っている取り出しが空なら、nil で終わる
    func finish() {
        let w: CheckedContinuation<LinkEvent?, Never>? = lock.withLock { s in
            s.finished = true
            guard s.entries.isEmpty else { return nil }
            let w = s.waiter
            s.waiter = nil
            return w
        }
        w?.resume(returning: nil)
    }

    /// 取り出す側が取り消した。残りは捨て、待っている取り出しは nil で終わる（以後の積みは closed）
    func cancel() {
        let w: CheckedContinuation<LinkEvent?, Never>? = lock.withLock { s in
            s.cancelled = true
            s.entries.removeAll()
            s.bytes = 0
            let w = s.waiter
            s.waiter = nil
            return w
        }
        w?.resume(returning: nil)
    }

    /// 試験用（internal）: 今積んである件数と量
    var refusedForTest: Int { lock.withLock { $0.refused } }
    var snapshotForTest: (count: Int, bytes: Int) {
        lock.withLock { ($0.entries.count, $0.bytes) }
    }
}
