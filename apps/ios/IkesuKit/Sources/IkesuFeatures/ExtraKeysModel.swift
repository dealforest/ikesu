import Foundation
import Observation
import IkesuCore
import IkesuLink
/// **追加のキーの送り先の決まり（正は、ここ。ほかは、ここを参照する）**。押した時（touchDown）に、送り先（ScreenSession.currentTarget()。無ければ nil）を覚える。打つ時 = くり返しの1回ごと・離した時・上へはじいた時（touchMoved で打つ時も）。
/// (1) **打つキーは、main か popup かが決まった後の ScreenKey で見る**（CTRL の短押しは手元、上へはじいた ^C は PC へ送る）。
/// (2) **手元のキー（修飾キー・🎤・📎）は、送り先を見ずに、いつもどおり**。
/// (3) （待っている修飾キーの使い方は、これとは別の決まり = takeMods の上の表）**PC へ送るキー（貼付・⏎ も）は、「押した時と打つ時で、送り先が同じか」だけを見る**。同じ = 押した時も打つ時も nil、または、押した時の送り先が ScreenSession.isCurrent で true。**同じなら、今押したのと同じ普通の処理**（screen.input の戻り値に従う。知らせと認証は、設計 6.7 の「送れなかった時の知らせと認証」の表。**くり返しの、時計が起こした打鍵だけは別** = touchDown のコメント）。**違えば、何もしない**（後から開いた画面・開き直した別の画面へは送らない）。**fixedRow の ⏎（.action(.submit)）は、送り先の確認だけを、ここで行う**: .submit に渡した後は、InputLineModel.submit の決まり（設計 6.7 の「送れなかった時の知らせと認証」の表の、入力欄の行）。
/// (3') **文字のキー（ScreenKey.text = `/`・`|` など と「/clear」）は、端末の入力欄を編集している間は、PC へ送らず、欄のカーソルの所へ入れる**（続きを欄で打てるように。Android と違う = 設計 3.3 の C26）。PC の送り先は見ない（つながっていなくても、欄には打てるのと同じ）。
///      例外: 修飾キーが待っている時の1文字は、欄に打った1文字と同じで、付けてすぐ送る（takeMods の上の表）。**「欄か PC か」も送り先の1つ**: 押した時と打つ時で違えば、何もしない（押している間にキーボードが閉じても、PC へは送らない。修飾キーを付けて PC へ送った押しのくり返しは、欄へも入れない）。
/// (4) 貼付の普通の処理（K と同じ順）: 先にクリップボードを読み、空なら toast「クリップボードが空です」だけ（input を呼ばない）。空でなければ input。
@MainActor @Observable public final class ExtraKeysModel: LockSweeping, SelectionObserving {
    public struct Bubble: Equatable, Sendable { public let key: ExtraKey; public let up: Bool }   // 押して 350ms で出る吹き出し（popupLabel があるキーだけ）。up = 指がしきい値より上
    /// 押し続けの種類（時計は1つ。種類ごとに、次の打ち方が違う）
    private enum Hold: Equatable {
        case none
        case repeatKey(ExtraKey)                 // 追加のキーの押し続け（くり返すキー）
        case hardware(usage: Int, bytes: Data)   // 外付けキーの押し続け（repeats が true の物だけ）
    }
    @ObservationIgnored private weak var app: AppModel?
    private var pressed: ExtraKey?          // いま押している追加のキー（離す・上へはじく・取り消すまで）。見た目（押している色）も、これを見る
    @ObservationIgnored private var pressTarget: SendTarget?    // 押した時に覚えた送り先
    @ObservationIgnored private var pressedInField = false      // 押した時に、文字の行き先が入力欄だったか（決まりの (3')）
    /// 文字を入れる入力欄（InputLineModel が、作られた時に自分を入れる）
    @ObservationIgnored weak var inputLine: InputLineModel?
    @ObservationIgnored private var pressNumber = 0             // 押しの番号（押すたびに進む）
    @ObservationIgnored private var swipe: KeySwipe?
    @ObservationIgnored private var hold: Hold = .none
    @ObservationIgnored private var clock: Task<Void, Never>?   // 時計は1つ（押し続け・吹き出し・くり返しの待ちは、これだけ）
    private static let bubbleDelay = Duration.milliseconds(350)
    /// 上へはじいた時の高さ（K/ScreenActivity.kt:707 の 24 dp と同じ数を、点で）
    private static let swipeThreshold = 24.0
    @ObservationIgnored public var onAction: ((ExtraKeyAction) -> Void)?   // .pickFile・.voice・.submit を画面の側へ渡す。.paste はこのモデルが自分で行う（空なら toast「クリップボードが空です」）

    public init(app: AppModel) {
        self.app = app
        app.register(self)
        app.register(selection: self)
    }
    public var open: Bool = false
    public private(set) var pendingMods: KeyMods = []   // **修飾キーは、もう一度押すと外れる。重ねられる**（K/ScreenActivity.kt:813）。片付け ②（今見ている PC）・③ では外す。**① では残す**
    public private(set) var bubble: Bubble?
    /// 取っ手の文字。visible = 今出している組にある修飾キー（組を分けた並びで、別の組にある修飾キーが待っている時も、見えるようにする）
    public func handleLabel(visible: KeyMods) -> String { KeyPanel.handleLabel(open: open, mods: pendingMods, visible: visible) }

    /// 返すのは、この1回の押しの番号。動いた・離した・中断した、は、その番号を付けて知らせる（指が2本重なった時に、前の指の知らせで、後のキーを動かさない）。
    /// **前のキーを離す前に次のキーを押したら、前のキーを、離した時と同じに終わらせてから始める**（速く打った時に、前のキーが消えない）。
    /// **例外は、離した時だけ打つキー（ESC の exit）を上げている間**: まだ指を離していないので、打たずに取り消す
    @discardableResult public func touchDown(_ key: ExtraKey, y: Double) -> Int {
        if let before = pressed {
            if before.popupOnRelease, swipe?.up == true { cancelHold() } else { touchUp() }
        }
        cancelHold()
        pressNumber += 1
        let number = pressNumber
        pressed = key
        pressTarget = app?.screen.currentTarget()
        pressedInField = fieldInUse
        swipe = KeySwipe(hasAlternative: key.popup != nil, threshold: Self.swipeThreshold, waitsForRelease: key.popupOnRelease)
        swipe?.down(y: y)
        if KeyRepeat.repeats(key) {
            // くり返すキーは、押した時に1打。最初の1打が .sent の時（文字を入力欄へ入れた時も）だけ、くり返しの時計を始める
            guard fire(key.main, press: pressTarget, silent: false) else { return number }
            hold = .repeatKey(key)
            arm(.seconds(KeyRepeat.delay)) { [weak self] in self?.repeatTick() }
        } else if key.popup != nil {
            arm(Self.bubbleDelay) { [weak self] in self?.showBubble() }
        }
        return number
    }

    /// くり返しの1回。送り先が替わった・送れなかったら、くり返しを止める（知らせと認証は出さない）
    private func repeatTick() {
        guard case .repeatKey(let key) = hold else { return }
        if fire(key.main, press: pressTarget, silent: true) {
            arm(.seconds(KeyRepeat.interval)) { [weak self] in self?.repeatTick() }
        } else {
            cancelHold()
        }
    }

    /// 350ms 押し続けた: 吹き出しを出す（押している指の動きの今の値で）
    private func showBubble() {
        guard let key = pressed, key.popup != nil else { return }
        bubble = Bubble(key: key, up: swipe?.up ?? false)
    }

    public func touchMoved(y: Double, press number: Int? = nil) {
        guard isLatest(number), let key = pressed, let swipe else { return }
        let (changed, press) = swipe.move(y: y, bubbleShown: bubble != nil)
        if changed {
            // 離した時だけ打つキー（ESC の exit）は、上がったら、350ms を待たずに吹き出しを出す（離すと何が打たれるかを先に見せる。下へ戻して離せば、何も打たない）
            if bubble == nil, key.popupOnRelease, swipe.up { stopClock() }
            if bubble != nil || (key.popupOnRelease && swipe.up) { bubble = Bubble(key: key, up: swipe.up) }
        }
        // 吹き出しを待たずに素早く上へはじいた: 代わりのキーを、その場で1回だけ打つ
        if press == .alternative, let alt = key.popup {
            clock?.cancel()
            clock = nil
            hold = .none
            bubble = nil
            _ = fire(alt, press: pressTarget, silent: false)
        }
    }

    /// y = 離した所の高さ（渡せば、離した時だけ打つキー = ESC は、そこで上か下かを決め直す。動いた知らせが来ないまま、下へ戻して離すことがある。「離すと exit」の吹き出しを見せないまま上で離した時は、何も打たない）
    public func touchUp(press number: Int? = nil, y: Double? = nil) {
        guard isLatest(number) else { return }
        let announced = bubble?.up == true   // 「離すと exit」の色の吹き出しを、離す前に見せていたか
        if let y, pressed?.popupOnRelease == true { _ = swipe?.move(y: y, bubbleShown: bubble != nil) }
        let shown = bubble != nil
        let key = pressed
        let sw = swipe
        let target = pressTarget
        stopClock()
        pressed = nil
        swipe = nil
        pressTarget = nil
        guard let key, let sw else { return }
        // くり返すキーは、押した時に打ち終えている。離しても打たない
        if KeyRepeat.repeats(key) { return }
        // 離した時だけ打つキー（ESC の exit）は、離した所で初めて上がったと分かった時も、何も打たない（押し続けて出た、まだ選ばれていない色の吹き出しのまま、送らない）
        if key.popupOnRelease, sw.up, !announced { return }
        switch sw.release(bubbleShown: shown) {
        case .main?: _ = fire(key.main, press: target, silent: false)
        case .alternative?: if let alt = key.popup { _ = fire(alt, press: target, silent: false) }
        case nil: break
        }
    }

    /// 指の動きが、途中で終わった（シートが出た・キーの段が消えた、など）: 何も打たずに止める
    public func touchCancelled(press number: Int? = nil) {
        guard isLatest(number) else { return }
        cancelHold()
    }

    /// 今の押しの番号で、その押しがまだ続いているか（番号を付けない知らせは、いつも今の押しの物とみなす）。
    /// 指を離す前に外付けキーが押されると、指の押しは終わっている。遅れて届くその指の知らせで、外付けキーのくり返しを止めない
    private func isLatest(_ number: Int?) -> Bool { number == nil || (number == pressNumber && pressed != nil) }

    /// **外付けキーの押し続け**（設計 6.3。**時計は、追加のキーのくり返しと同じ1つ・同じ速さ** = KeyRepeat.delay の後、KeyRepeat.interval ごと。新しい時計を作らない）。
    /// **押された知らせが来たら: 前のくり返し（追加のキー・外付けキー）を止め、bytes を1回送り、**それが .sent で**、repeats なら、時計を初めから始め直す**（時計を始める条件は、touchDown のコメント）。**同じキーの知らせがもう一度来ても、同じ扱い**（無視しない）:
    /// iOS が自分でくり返すなら、そのたびに時計が始め直しになるので iOS の速さ、くり返さないなら自分の時計の速さになり、どちらも二重にならない。
    /// **覚えるのは「今くり返している usage」の1つだけ**（repeats が false なら、何も覚えない = ⌘K の後、離した知らせが来なくても、次の K は送る）。
    /// **固定するのは、bytes と送り先**（押している間の修飾キーは、キーの側にある。追加のキーは、キーと送り先だけ = touchDown のコメント）。送り先は、押した時に覚え、1回送るたびに isCurrent を見る（追加のキーと同じ）。**送れなかった時の知らせと認証は、設計 6.7 の「送れなかった時の知らせと認証」の表の、外付けキーの行**。**送れなかったら（screen.input が .sent でない。.held も入る）、くり返しを止める**（追加のキーも同じ）
    public func hardwareDown(usage: Int, bytes: Data, repeats: Bool) {
        cancelHold()
        guard let app else { return }
        let target = app.screen.currentTarget()
        // 外付けキーは、送れなくても知らせも認証も出さない（設計 6.7 の表の外付けキーの行）
        guard app.screen.input(bytes, target: target) == .sent, repeats else { return }
        pressTarget = target
        hold = .hardware(usage: usage, bytes: bytes)
        arm(.seconds(KeyRepeat.delay)) { [weak self] in self?.hardwareTick() }
    }

    public func hardwareUp(usage: Int) {   // 今くり返している usage と同じなら、時計を止める。違えば何もしない
        guard case .hardware(let held, _) = hold, held == usage else { return }
        cancelHold()
    }

    public func hardwareStopped() { cancelHold() }   // 外付けキーの時計を止める。**touchCancelled()・selectedMachineChanged・sweep も、これと同じ処理を通る**（片付けの表の、追加のキーと同じ行）

    private func hardwareTick() {
        guard case .hardware(_, let bytes) = hold, let app else { return }
        if app.screen.input(bytes, target: pressTarget) == .sent {
            arm(.seconds(KeyRepeat.interval)) { [weak self] in self?.hardwareTick() }
        } else {
            cancelHold()   // 送れなかった（.held も）: くり返しを止める。知らせと認証は出さない
        }
    }

    /// **待っている修飾キーの使い方（正は、この表。ほかは、ここを参照する。頭の「送り先の決まり」とは別の物）**。K/ScreenActivity.kt:763-771, 800, 811-817, 847-854, 983-989, 1066 と同じ（違いは2つ: 「.sent の時だけ外す」と、外付けキーに付けない = 設計 3.3 の C24）。
    /// **「1文字」は、1つのコードポイント（Unicode スカラー）で、0x20 以上**（K/ScreenActivity.kt:792-800, 847-853。Character では数えない: e の後に結合アクセントが付いた物・コードポイント2つ以上の絵文字は、1文字ではない）。下の表も、InputLineModel.changed の挿入の判定も、この意味。
    /// | PC へ送る操作 | 待っている修飾キー |
    /// |---|---|
    /// | 追加のキーの文字・コード（ScreenKey.text・.code。ExtraKeys.rows の ⏎ も、ここ） | 付けて送り、.sent なら外す（入力欄を編集している間も、1文字なら同じ） |
    /// | 追加のキーの「/clear」（1文字でない .text）を、編集している入力欄へ入れる時 | 付けない。残す |
    /// | 追加のキーの決まった列（^C など） | 付けずに送り、.sent なら外す |
    /// | 入力欄に打った1文字（InputLineModel.changed） | 付けて送り、.sent なら外す |
    /// | 入力欄の Return・fixedRow の ⏎ で、欄が空 | Enter に付けて送り、.sent なら外す |
    /// | 入力欄の Return・fixedRow の ⏎ で、欄がちょうど1文字 | その文字に付けて送り、.sent なら外す（c → CTRL → ⏎ は 0x03） |
    /// | 入力欄の Return・fixedRow の ⏎ で、欄がそれ以外（2文字以上・0x20 より小さい1つ） | 付けない。残す |
    /// | 貼付・声の文字・外付けキー | 付けない。残す |
    public func takeMods() -> KeyMods {   // 待っている修飾キーを外して返す。**外すのは、screen.input が .sent の時だけ**（送れなかった時は、待ったまま残る。先に pendingMods を読んで送り、.sent なら、これを呼ぶ）。**どの操作に付けるか・外すかは、上の表**。**送れなかった時の知らせと認証は、設計 6.7 の「送れなかった時の知らせと認証」の表**
        let mods = pendingMods
        pendingMods = []
        return mods
    }

    /// 今見ている PC が替わった: touchCancelled() と同じ処理（押し続け・くり返し・吹き出しの時計を止め、吹き出しを消す。何も打たない）。pendingMods は残す。init の中で app.register(selection:) する
    public func selectedMachineChanged(to source: String?) { cancelHold() }

    public func sweep(_ scope: SweepScope) {   // 設計 7.6 の片付けの表の、このクラスの行
        guard let app else { return }
        switch scope {
        case .transportLost(let src):
            if src == app.screen.source { cancelHold() }   // 押し続けと吹き出しを止める。修飾キーは残す
        case .machine(let src, _):
            if src == app.screen.source {
                cancelHold()
                pendingMods = []
            }
        case .all:
            cancelHold()
            pendingMods = []
        }
    }

    // MARK: 内部

    /// 1打を送る（普通の処理）。true = 送れた（くり返しを続けてよい）。silent は、くり返しの時計が起こした打鍵（知らせと認証を出さない）
    private func fire(_ key: ScreenKey, press: SendTarget?, silent: Bool) -> Bool {
        // 手元のキー（修飾キー・📎・🎤）は、送り先を見ない（決まりの (2)）。修飾キーは、離した時に付け外しする（送らない）
        if case .modifier(let m) = key {
            if pendingMods.contains(m) { pendingMods.subtract(m) } else { pendingMods.formUnion(m) }
            return false
        }
        if case .action(let action) = key, action == .pickFile || action == .voice {
            onAction?(action)
            return false
        }
        // 文字は、入力欄を編集している間は、欄へ入れる（決まりの (3')）
        if case .text(let s) = key {
            if pendingMods.isEmpty || s.unicodeScalars.count != 1 {
                guard pressedInField == fieldInUse else { return false }   // 行き先が、欄と PC の間で替わった
                if pressedInField { return inputLine?.insertAtCursor(s) ?? false }
            } else {
                pressedInField = false   // 修飾キーを付けて PC へ送る: この押しの行き先は PC（くり返しの2打目から、欄へ流さない）
            }
        }
        // 送り先が替わった: 何もしない（決まりの (3)。⏎ も、ここで止まる）
        guard sameTarget(press) else { return false }
        switch key {
        case .text(let s):
            return deliver(KeyBytes.text(s, mods: pendingMods), press: press, consumesMods: true, silent: silent)
        case .code(let k, let m):
            guard let data = KeyBytes.code(k, mods: m.union(pendingMods), cursorApp: cursorApplication) else { return false }
            return deliver(data, press: press, consumesMods: true, silent: silent)
        case .bytes(let d):
            return deliver(d, press: press, consumesMods: true, silent: silent)
        case .modifier:
            return false   // 上で扱い済み
        case .action(let action):
            switch action {
            case .paste:
                return paste(press: press, silent: silent)
            case .submit:
                onAction?(.submit)   // 送り先の確認は済み。以後は入力欄の決まり（InputLineModel.submit）
                return false
            case .pickFile, .voice:
                return false   // 上で扱い済み
            }
        }
    }

    /// 貼付: 先にクリップボードを読み、空なら知らせだけ（input を呼ばない）
    private func paste(press: SendTarget?, silent: Bool) -> Bool {
        guard let app else { return false }
        guard let text = app.deps.pasteboard.string, !text.isEmpty else {
            app.showToast("クリップボードが空です")
            return false
        }
        return deliver(KeyBytes.paste(text), press: press, consumesMods: false, silent: silent)
    }

    private func deliver(_ data: Data, press: SendTarget?, consumesMods: Bool, silent: Bool) -> Bool {
        guard let app else { return false }
        switch app.screen.input(data, target: press) {
        case .sent:
            if consumesMods { _ = takeMods() }
            return true
        case .held:
            return false
        case .failed:
            if !silent { app.sendFailed() }   // 知らせと認証（追加のキーの最初の1打）
            return false
        }
    }

    /// 押した時と打つ時で、送り先が同じか（押した時も今も nil、または、押した時の送り先が今も有効）
    private func sameTarget(_ press: SendTarget?) -> Bool {
        guard let app else { return false }
        if let press { return app.screen.isCurrent(press) }
        return app.screen.currentTarget() == nil
    }

    /// 端末の入力欄を編集しているか（文字のキーの行き先が、欄になる間）
    private var fieldInUse: Bool { inputLine?.fieldInUse ?? false }

    private var cursorApplication: Bool { app?.terminal?.cursorKeysApplicationMode ?? false }

    /// 時計を1つ張る（前の待ちは取り消す）。期限は、張る時に決める
    private func arm(_ after: Duration, _ next: @escaping @MainActor () -> Void) {
        clock?.cancel()
        clock = nil
        guard let app else { return }
        let wait = deadlineSleep(app.deps.clock, after: after)
        clock = Task { [weak self] in
            do { try await wait() } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.clock = nil
            next()
        }
    }

    private func stopClock() {
        clock?.cancel()
        clock = nil
        bubble = nil
        hold = .none
    }

    /// 押し続け・吹き出し・くり返しを、すべて止める（何も打たない）。押していた指の続きも、ここで終わる
    /// そのキーを、今押し続けているか（取り消された後は false。見た目を、指が画面にあるかではなく、押している最中かで決める）
    public func isPressed(_ key: ExtraKey) -> Bool { pressed == key }
    /// 送信（⏎）を押している間に、欄の文字が変わる時の片付け。押し続けを止め、指を離しても送らない（確かめていない文字を送らないため）
    public func cancelPendingSubmit() {
        if pressed?.main == .action(.submit) {
            cancelHold()
        }
    }

    private func cancelHold() {
        stopClock()
        pressed = nil
        pressTarget = nil
        swipe = nil
    }
}
