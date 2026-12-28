import Foundation
import os
/// 偽の時計（IkesuLinkTests の全部の試験が使う。**中身は、このまま使う**。変えたい時は、止めて親に報告する）。**advance(by:) を呼んだ分だけ進む**（呼ばなければ sleep は返らない。本当には待たない）。
/// **試験の書き方（順は、いつも同じ）**: (1) `try await clock.untilWaiting(n)` = 待っている sleep が n 個になるまで待つ → (2) `clock.advance(by:)` → (3) 見える結果（状態・送られた通）を待つ。
/// (1) を飛ばして進めない: 待ちの Task が走り出す前に進めると、期限が「進めた後の時刻 + 待つ長さ」になり、正しい実装が落ちる。
/// 「古い待ちが取り消されている」は、取り消す操作の後で `try await clock.untilWaiting(0)`（取り消されていなければ、上限で失敗する）。
/// くり返す待ち（45秒ごと、など）は、1回ぶんずつ: untilWaiting(1) → 45秒進める → untilWaiting(1) → 45秒進める（1回で90秒進めても、鳴るのは1回だけ）。
/// **「待ちが始まらない」を見る時だけ**（起きない事は、数が変わるのを待てない）: 操作の前に `let n = clock.started` → 操作 → 見える結果を待つ → `await clock.settle()` → `clock.started == n`。
final class FakeClock: Clock {
    typealias Duration = Swift.Duration
    struct Instant: InstantProtocol {
        var offset: Swift.Duration
        func advanced(by d: Swift.Duration) -> Instant { Instant(offset: offset + d) }
        func duration(to other: Instant) -> Swift.Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }
    struct WaitTimeout: Error { let wanted: Int; let waiting: Int }
    private struct State: Sendable {
        var now: Swift.Duration = .zero
        var nextID = 0
        var started = 0
        var sleepers: [Int: (deadline: Swift.Duration, wake: CheckedContinuation<Void, any Error>)] = [:]
        var cancelled: Set<Int> = []
        var watchers: [Int: (wanted: Int, done: CheckedContinuation<Bool, Never>)] = [:]
        /// 待ちの数が変わった後に呼ぶ。数が合った見張りを外して返す（ロックの外で起こす）
        mutating func matched() -> [CheckedContinuation<Bool, Never>] {
            let hit = watchers.filter { $0.value.wanted == sleepers.count }
            for k in hit.keys { watchers[k] = nil }
            return hit.values.map { $0.done }
        }
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var now: Instant { Instant(offset: state.withLock { $0.now }) }
    var minimumResolution: Swift.Duration { .zero }
    /// 今、待っている sleep の数（期限が来て起こされた物・取り消された物は、入らない）
    var waiting: Int { state.withLock { $0.sleepers.count } }
    /// 今までに始まった sleep の総数（起こされた物・取り消された物も入る。減らない）
    var started: Int { state.withLock { $0.started } }
    /// ほかの Task に、順を 1000 回譲る。**起きない事を見る時だけ使う**（始まる事を待つ時は untilWaiting。こちらは、混んだ時に必ず間に合う保証が無い）。**間違った作りを見つけるための物で、「始まらない」ことの保証ではない**
    func settle() async { for _ in 0..<1000 { await Task.yield() } }
    func sleep(until deadline: Instant, tolerance: Swift.Duration?) async throws {
        let id = state.withLock { s in s.nextID += 1; s.started += 1; return s.nextID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                let (act, seen): (Int, [CheckedContinuation<Bool, Never>]) = state.withLock { s in
                    if s.cancelled.remove(id) != nil { return (2, []) }
                    if s.now >= deadline.offset { return (1, []) }
                    s.sleepers[id] = (deadline.offset, c); return (0, s.matched())
                }
                if act == 1 { c.resume() } else if act == 2 { c.resume(throwing: CancellationError()) }
                seen.forEach { $0.resume(returning: true) }
            }
        } onCancel: {
            let (c, seen): (CheckedContinuation<Void, any Error>?, [CheckedContinuation<Bool, Never>]) = state.withLock { s in
                guard let w = s.sleepers.removeValue(forKey: id) else { s.cancelled.insert(id); return (nil, []) }
                return (w.wake, s.matched())
            }
            c?.resume(throwing: CancellationError())
            seen.forEach { $0.resume(returning: true) }
        }
    }
    /// 時刻だけを進める。待っている sleep は起こさない（期限の判定が、結果の側だけで決まる事を見る）。起こすのは advance(by:)
    func moveTimeOnly(by d: Swift.Duration) { state.withLock { $0.now += d } }
    /// 時刻を進め、期限の来た sleep を、期限の早い順に起こす。**起こした先が次の sleep を始めるのは、この後**（待たない。次の待ちは untilWaiting で待つ）
    func advance(by d: Swift.Duration) {
        let (due, seen): ([CheckedContinuation<Void, any Error>], [CheckedContinuation<Bool, Never>]) = state.withLock { s in
            s.now += d
            let hit = s.sleepers.filter { $0.value.deadline <= s.now }.sorted { ($0.value.deadline, $0.key) < ($1.value.deadline, $1.key) }
            for (k, _) in hit { s.sleepers[k] = nil }
            return (hit.map { $0.value.wake }, s.matched())
        }
        due.forEach { $0.resume() }
        seen.forEach { $0.resume(returning: true) }
    }
    /// 待っている sleep が、ちょうど n 個になるまで待つ。**順を譲って回すのではなく、数が変わった時に起こされる**。上限（本当の時間）までに n にならなければ、失敗として投げる
    func untilWaiting(_ n: Int, timeout: Swift.Duration = .seconds(2)) async throws {
        let id = state.withLock { s in s.nextID += 1; return s.nextID }
        let limit = Task { [state] in
            try await Task.sleep(for: timeout)
            let c = state.withLock { s in s.watchers.removeValue(forKey: id)?.done }
            c?.resume(returning: false)
        }
        let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let now = state.withLock { s -> Bool in
                if s.sleepers.count == n { return true }
                s.watchers[id] = (n, c); return false
            }
            if now { c.resume(returning: true) }
        }
        limit.cancel()
        if !ok { throw WaitTimeout(wanted: n, waiting: waiting) }
    }
}
