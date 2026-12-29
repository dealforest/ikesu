import os

/// 試験の順を決める門。開けるまで、通る人は止まる。一度開けば以後は素通り。
/// Task の取り消しでは戻らない（取り消しに応じて戻すのは、試験の側で open() を呼ぶ）
final class TestGate: Sendable {
    private struct State: Sendable {
        var open = false
        var arrived = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// 門に来た人の数（開いていても数える）
    var arrivals: Int { state.withLock { $0.arrived } }
    /// 門が開いているか（試験が、開けた合図を状態で待つため）
    var isOpen: Bool { state.withLock { $0.open } }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let pass = state.withLock { s -> Bool in
                s.arrived += 1
                if s.open { return true }
                s.waiters.append(c)
                return false
            }
            if pass { c.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.open = true
            let w = s.waiters
            s.waiters = []
            return w
        }
        for c in waiting { c.resume() }
    }
}

/// ほかの Task に、順を 1000 回譲る。**起きない事を見る時だけ使う**（起きる事を待つ時は settle を使う）。
/// 間違った作りを見つけるための物で、「起きない」ことの保証ではない
func letOthersRun() async {
    for _ in 0..<1000 { await Task.yield() }
}
