import IkesuLink
/// 自動の認証（設計 7.6 の「自動の認証」）。印（3つ）を立て、確かめて、認証を1回ずつ出す。作るのは AppModel だけ
@MainActor final class UnlockCoordinator {
    enum Trigger: Equatable { case userTapped, foreground, viewedMachineConnected }   // 設計 7.6「自動の認証」の (a)(b)(c)
    unowned let app: AppModel
    private var marks: Set<Trigger> = []
    private(set) var signing = false   // 認証を出している最中（判定は保留する）。試験は、取り消しの処理が終わったかを見る

    init(app: AppModel) { self.app = app }

    /// 印を立てて、確かめる（(b)(c)）
    func raise(_ trigger: Trigger) {
        marks.insert(trigger)
        check()
    }

    /// 「顔・指紋で開く」（(a)）。相手が無く、認証も出ていなければ、印を残さずに戻る。同期で、確かめるまでを終える
    func userTapped() {
        if !signing && !hasTargets(includeSuppressed: true) { return }
        marks.insert(.userTapped)
        check()
    }

    /// 印を全部下ろす（裏へ回る片付けの中で使う。認証を出している最中の扱いは変えない）
    func dropMarks() { marks = [] }

    /// 確かめる（設計 7.6「確かめる時」）。認証を出している最中は戻る。終わったら、どの結果でもここを通る
    func check() {
        guard !signing else { return }   // 1. 最中なら戻る
        guard !marks.isEmpty else { return }   // 2. 印が無ければ戻る
        guard app.deps.operateKey.exists else {   // 3. 鍵が無い
            marks = []
            return
        }
        let includeSuppressed = marks.contains(.userTapped)
        guard hasTargets(includeSuppressed: includeSuppressed) else {   // 4. 相手が無い: .foreground だけ残す
            marks = marks.intersection([.foreground])
            return
        }
        marks = []   // 5. 印を全部下ろし、最中にして、1回始める
        signing = true
        let signer = app.deps.operateKey.signer()
        let connections = app.connections
        Task { [weak self] in   // 認証の終わりを、弱く持つ（この Task が、場面の終わりの後まで持ち続けない）
            let result = await connections.unlock(signer: signer, includeSuppressed: includeSuppressed)
            self?.finish(result)
        }
    }

    /// 相手（握手が済んで鍵がかかった接続）が1つでもあるか。止めている PC は、.userTapped の印があるときだけ数える
    private func hasTargets(includeSuppressed: Bool) -> Bool {
        app.connections.sources.values.contains { $0.auth == .headingsOnly && (includeSuppressed || !$0.autoUnlockSuppressed) }
    }

    /// 認証の結果ごとの扱い（設計 7.6）。最後に、どの結果でも check を1回通る
    private func finish(_ result: UnlockResult) {
        switch result {
        case .sent, .nothingToUnlock, .invalidated:
            break
        case .cancelled:
            marks = []   // 待っている間に立った印も含めて、全部下ろす
        case .keyInvalidated:
            app.regenerateOperateKey()   // 印には触らない（E23）
        case .unavailable(let text):
            marks = []
            app.showBanner(text, source: nil, kind: .auth)
        }
        signing = false   // 結果ごとの処理の後に解く（鍵の作り直しの途中で、新しい認証が始まらない）
        check()
    }
}
