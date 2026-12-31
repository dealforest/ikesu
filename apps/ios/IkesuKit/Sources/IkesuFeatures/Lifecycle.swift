import IkesuProtocol
import IkesuLink
/// 場面の移り変わり（裏・前・覆い・収録）を、設計 7.6 ③ の順に行う。作るのは AppModel だけ
@MainActor final class Lifecycle {
    unowned let app: AppModel
    private var phase: ScenePhase3?
    private var capture: CaptureState = .unknown
    private var coverShownMessage: String??   // 最後に出した覆いの文（nil で、まだ出していない）

    init(app: AppModel) { self.app = app }

    /// 前面にいるか（外から開く要求の判定で使う）
    var isActive: Bool { phase == .active }

    /// 覆いを出すかの、ただ1つの判定: !(前面にいる && 収録の状態が .inactive)。.unknown と .active は覆う（初めは .unknown）
    var shouldCover: Bool { !(phase == .active && capture == .inactive) }

    /// 覆いの文: 前面にいる時だけ。収録中（.active）は「画面の収録中は表示しません」、.unknown は「画面の状態を確かめています」
    private var coverMessage: String? {
        guard phase == .active else { return nil }
        switch capture {
        case .active: return "画面の収録中は表示しません"
        case .unknown: return "画面の状態を確かめています"
        case .inactive: return nil
        }
    }

    /// 覆いを決め直す（show・hide は、変わった時だけ）
    private func applyCover() {
        if shouldCover {
            app.applyCovered(true)
            let message = coverMessage
            if !app.deps.cover.isShown || coverShownMessage != .some(message) {
                app.deps.cover.show(message: message)
                coverShownMessage = .some(message)
            }
        } else {
            let wasCovered = app.covered
            app.applyCovered(false)
            if app.deps.cover.isShown { app.deps.cover.hide() }
            coverShownMessage = nil
            if wasCovered { app.coordinator.announceDroppedDrafts() }   // 覆いが外れた: 裏で操作できていた PC の知らせは、ここで出す
        }
    }

    func sceneAttached(capture: CaptureState) {
        self.capture = capture
        applyCover()
    }

    func captureStateChanged(_ state: CaptureState) {
        capture = state
        applyCover()
        app.consumeOutsideRequest()   // 外から開く要求の判定（収録の状態が決まった時）
    }

    func phaseChanged(_ newPhase: ScenePhase3) async {
        switch newPhase {
        case .background:
            app.enterBackground()   // いちばん始めに「裏にいる」を立てる
            phase = .background
            applyCover()   // 1
            await shutdownForBackground()
        case .inactive:
            phase = .inactive
            applyCover()
        case .active:
            let wasBackground = app.inBackground
            phase = .active
            applyCover()
            // 裏から戻った時だけ（設計 7.6「前面へ戻った」）。コントロールセンターや認証の表示を閉じただけでは、何も始めない。起動の時の分は start() が行う
            if wasBackground {
                app.reloadMachinesIfUnread()   // 読めていない間は、前面へ戻るたびに読み直す
                app.connections.setForeground(true)   // 前面へ戻る（つなぐ）
                app.unlock.raise(.foreground)   // (b) 裏から戻った
                app.leaveBackground()   // 覚えた知らせを、ここで1つにまとめて出す
                app.pruneMedia()
            }
            app.consumeOutsideRequest()   // 外から開く要求の判定（前面へ戻った終わり）
        }
    }

    /// 裏へ回る片付け（設計 7.6 ③ の 2〜9）。覆いは applyCover で済んでいる
    private func shutdownForBackground() async {
        app.connections.setForeground(false)   // 2
        let closing = app.screen.closingMessage()   // 3: 終わりのメッセージは、閉じる前に取る
        app.unlock.dropMarks()   // 認証の印を全部下ろす（③ の 2 と同じ所）
        let targets = app.connections.beginShutdown()   // 3・4（待っている物を無効にし、門を閉じる）
        var finals: [String: [JSONValue]] = [:]
        for t in targets {
            var list: [JSONValue] = []
            if let c = closing, c.source == t.source { list.append(c.message) }   // screen_close
            if t.wasOperable { list.append(Outgoing.operateEnd()) }   // operate_end
            finals[t.source] = list
        }
        app.connections.lockAllStores()   // 5
        app.coordinator.sweep(.all)   // 6・7（ui.showMachines・ui.toast は Coordinator の中）
        let id = app.deps.background.begin("ikesu-shutdown") { [weak app] in app?.connections.expireShutdown() }   // 8
        await app.connections.finishShutdown(finals: finals, deadline: .seconds(2))   // 9
        app.deps.background.end(id)   // この回の id だけ
    }
}
