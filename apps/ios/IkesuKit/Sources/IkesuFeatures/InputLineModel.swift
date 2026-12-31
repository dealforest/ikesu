import Foundation
import Observation
import IkesuCore
import IkesuLink
/// 画面に出ている入力欄の部品（App の側が、編集の始まりで InputLineModel に渡す）
@MainActor public protocol InputField: AnyObject {
    /// 今、この欄を編集しているか（カーソルが入っているか）
    var editing: Bool { get }
    /// カーソルの所に入れる（選んでいる文字があれば、置き換える。変換の途中なら、変換を確定してから入れる）
    func insertAtCursor(_ s: String)
    /// 欄の文字を、モデルの文字にその場でそろえる（同じなら、カーソルにも触らない）。末尾に足しただけで、カーソルが途中にあれば、カーソルは動かさない
    func show(_ text: String)
}
@MainActor @Observable public final class InputLineModel: SelectionObserving {   // 片付け（sweep）で消す物を持たないので、LockSweeping ではない
    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private let keys: ExtraKeysModel
    /// 前に見た文字（changed が、挿入された1文字を見つける物差し）。text を変えた時は、同じ値にする
    @ObservationIgnored private var previous = ""
    public init(app: AppModel, keys: ExtraKeysModel) {
        self.app = app
        self.keys = keys
        app.register(selection: self)
        keys.inputLine = self
    }
    /// 端末の入力欄の部品。欄が編集を始めた時に、InputLineView が入れる（終わりは editing で見るので、外す知らせは要らない）
    @ObservationIgnored public var field: (any InputField)?
    /// 端末の入力欄を編集しているか。上に物が出ている間は、使っていないものとする
    var fieldInUse: Bool { !stopped && field?.editing == true }
    /// 追加のキーの文字を、欄のカーソルの所へ入れる（送らない）。true = 入れた。**入れた文字は、利用者が打った1文字として扱わない**（前に見た文字を、入れた後の text にそろえる = すぐ後に CTRL を押しても、Ctrl+/ を送らない）
    func insertAtCursor(_ s: String) -> Bool {
        guard fieldInUse, let field else { return false }
        if text != previous { changed(text) }   // 欄に打った文字の知らせ（onChange）がまだ: 先に済ませる（待っている CTRL を、その文字に付ける。次の文字へ残さない）
        let spoken = held   // 変換がここで決まると、待っていた声の文字が末尾に足される。欄がその後に書き直して消さないよう、入れ終えてから足す
        held = nil
        field.insertAtCursor(s)
        previous = text   // 欄が書いた text を、そのまま受ける（ここでは写さない）
        lastSpoken = nil
        if let spoken {
            if composing { held = spoken + (held ?? "") } else { addSpoken(spoken) }
        }
        return true
    }
    /// 上に物が出ている間（InputLineView が stopped の値を合わせる）。3つの道（Return・Ctrl+Tab・1字）は、すべてここを読む（SwiftUI の onSubmit の中の値は古いことがある）
    public var stopped = false
    public var text: String = ""   // **打ちかけの文字は、片付け ①②③ のどれでも残す**（利用者自身が打った文字。K/ScreenActivity.kt:1138-1157）。捨てるのは、今見ている PC が替わった・消えたとき（selectedMachineChanged）
    /// 修飾キーが待っていれば、次の1文字をすぐ送る。**画面は、TextField を text に直接つなぎ、.onChange(of: input.text) から呼ぶ**（TextField は、1文字ごとに同じ値を2回書く。Binding の set から呼ぶと、CTRL の後の1文字が欄に残る。測って確かめた）。
    /// **「前に見た文字」を1つ持つ。送るのは、newText が「前に見た文字に、1文字だけ挿入した物」の時だけ**（**「1文字」は、ExtraKeysModel.takeMods の上の決まり。差は unicodeScalars で見る**: 1つの挿入だけ。ほかは、送らずに残す。先頭・途中・末尾のどこでも。置き換え・2文字以上・削除は送らない。**文字列の差だけで決める**: 「c を選んで cd を貼る」は「c の後に d を打つ」と同じ扱いで、d を送る。操作を区別する情報は受け取らない）。**送るのは、挿入された文字**（末尾の文字ではない）。送れたら、text を、挿入の前の文字に戻す。**終わりに、前に見た文字を、欄に実際に残した text にする**（送って取り除いた時は、取り除いた後。newText ではない）。**restore と selectedMachineChanged は、text を変えたら、前に見た文字も同じ値にする**
    /// （自分で入れた文字を、利用者の打った文字として扱わない = 声から戻した c と、待っている CTRL で、Ctrl+C を送らない。入力欄が画面に無い間に戻した時も、同じ。両方の形を測った）
    /// stopped（上に物が出ている）の間は送らず、文字と修飾キーを残す（前に見た文字は newText にそろえる）
    public func changed(_ newText: String) {
        if newText != previous { lastSpoken = nil }   // 利用者（や欄）が文字を変えた: 声で足した文字の全文は、もう今の欄の続きではない
        guard let app else { text = newText; previous = newText; return }
        guard !stopped, let inserted = Self.singleInsertion(of: previous, in: newText), inserted.value >= 0x20,
              !keys.pendingMods.isEmpty else {
            text = newText
            previous = newText
            return
        }
        let mods = keys.pendingMods
        let typed = String(Character(inserted))
        // 送れた時だけ、欄から取り除く（挿入の前の文字に戻す）。送れなかった時は、文字も修飾キーも残す
        var sent = false
        switch app.screen.input(KeyBytes.text(typed, mods: mods)) {
        case .sent:
            _ = keys.takeMods()
            write(previous)
            sent = true
        case .held, .failed:
            text = newText
            previous = newText
        }
        if sent { compositionChanged(false) }   // 欄の変換は、モデルが text を戻した時に消えた。待っていた話した文字を、戻した欄の末尾へ入れる
    }

    /// Enter と ⏎。**screen.input の戻り値だけを見る**: .sent → 入力欄を空にする。.held・.failed → 文字を残す（**progressing・menu・dialog を、ここで見ない**）。**知らせ（ScreenRouting.sendBlock の結果の failureText を app.showToast。.none の文 = 列に積めなかった）と、認証（app.unlockTapped()。認証の後に自動では送らない。K/ScreenActivity.kt:1229-1232）を出すかは、設計 6.7 の「送れなかった時の知らせと認証」の表の、入力欄の行**。
    /// 欄が空なら Enter。**待っている修飾キーの扱い（欄が空・ちょうど1文字・2文字以上）は、ExtraKeysModel.takeMods の上の表**（⇧ → ⏎ は ⇧⏎。K/ScreenActivity.kt:763-772）
    public func submit() {
        guard let app else { return }
        if app.screen.spacesOpen, app.screen.currentTarget() != nil {   // PC は、スペースの一覧の間の文字と Enter を受け取らずに捨てる（声の入力の間は、一覧が開いていても、この欄が出ている）。送ると、下書きだけが消える
            app.showToast("スペースの一覧を閉じてから送ってください")
            return
        }
        let line = text
        let mods = keys.pendingMods
        let cursorApp = app.terminal?.cursorKeysApplicationMode ?? false
        let data: Data
        let usesMods: Bool
        if line.isEmpty {
            // 欄が空: Enter に、待っている修飾キーを付ける（⇧⏎ など）
            guard let enter = KeyBytes.code(.enter, mods: mods, cursorApp: cursorApp) else { return }
            data = enter
            usesMods = true
        } else if let only = Self.singleCharacter(line), only.value >= 0x20 {
            // ちょうど1文字: その文字に、待っている修飾キーを付ける（c → CTRL → ⏎ は 0x03）
            data = KeyBytes.text(line, mods: mods)
            usesMods = true
        } else {
            // 2文字以上・0x20 より小さい1つ: 付けずに送り、修飾キーは残す
            data = Data(line.utf8)
            usesMods = false
        }
        switch app.screen.input(data) {
        case .sent:
            write("")
            lastSpoken = nil   // 送った: 欄は空になった
            compositionChanged(false)   // 送った後は、変換の文字も空の欄へ消えている。待っていた話した文字を、空の欄へ入れる
            if usesMods { _ = keys.takeMods() }
        case .held:
            break
        case .failed:
            app.sendFailed()   // 文字は残す（認証の後に、自動では送らない）
        }
    }

    /// 声から戻した文字を、今の文字の末尾に足す（送らない）。前に見た文字も、足した後の text にする
    public func restore(_ spoken: String) {
        keys.cancelPendingSubmit()   // ⏎ を押している間に結果が入っても、離した時に確かめていない文字を送らない
        if composing {   // 変換の途中（未確定の文字がある）: 確定させない。確定した後に、1回だけ足す
            held = (held ?? "") + spoken
            return
        }
        addSpoken(spoken)
    }

    /// 声で足した文字の全文（欄に入り切らない時に、見せる物）。足した時に入れて、2回続けて足したらつなげる。文字を変えた・送った・PC を替えた時に消える
    public private(set) var lastSpoken: String?

    /// 欄で変換中か（未確定の文字がある）。替える口は、compositionChanged の1つだけ
    public private(set) var composing = false
    /// 変換の途中に届いた声の結果（変換が終わったら、末尾に1回だけ足す）
    private var held: String?

    /// 欄の変換の始まり・終わり（欄の側が知らせる、ただ1つの口）。終わったら、待っていた声の結果を末尾に1回だけ足す
    public func compositionChanged(_ now: Bool) {
        guard now != composing else { return }
        composing = now
        guard !now, let spoken = held else { return }
        held = nil
        addSpoken(spoken)
    }

    /// 声の文字を欄の末尾に足す（欄の文字と、前に見た文字と、声で足した全文をそろえる）
    private func addSpoken(_ spoken: String) {
        keys.cancelPendingSubmit()   // ⏎ を押している最中に、変換が決まって文が足されても、離した時に確かめていない文字を送らない
        if text != previous { lastSpoken = nil }   // 欄が直接書き換えられていた（changed が来る前）: 前の声の全文は、もう欄の続きではない
        write(text + spoken)
        lastSpoken = (lastSpoken ?? "") + spoken
    }

    /// 外付けキーを押した知らせ。HardwareKeyMap.bytes が nil なら、**keys.hardwareStopped() を呼んで**（修飾キーだけを押した時も、前のくり返しは止まる）false（部品は super へ渡す）。通になれば keys.hardwareDown(usage:bytes:) を呼んで true（repeats は HardwareKeyMap.repeats(usage:mods:) の値）。**追加のキーで待っている修飾キー（keys.pendingMods）は付けず、外さない**（ExtraKeysModel.takeMods の上の表）
    public func hardwareKey(usage: Int, characters: String, charactersIgnoringModifiers: String, mods: KeyMods) -> Bool {
        let cursorApp = app?.terminal?.cursorKeysApplicationMode ?? false
        guard let bytes = HardwareKeyMap.bytes(usage: usage, characters: characters, charactersIgnoringModifiers: charactersIgnoringModifiers,
                                               mods: mods, cursorApp: cursorApp) else {
            keys.hardwareStopped()
            return false
        }
        keys.hardwareDown(usage: usage, bytes: bytes, repeats: HardwareKeyMap.repeats(usage: usage, mods: mods))
        return true
    }
    public func hardwareKeyReleased(usage: Int) { keys.hardwareUp(usage: usage) }   // 離した・取り消された（pressesEnded・pressesCancelled）。keys.hardwareUp(usage:)
    /// **離した知らせが来ない道（入力欄の側の onKeyPress = Ctrl+Tab）は、これだけを呼ぶ**（hardwareKey・hardwareKeyReleased を、自分で呼ばない）。中身は、hardwareKey(…) のすぐ後に hardwareKeyReleased(usage:) = 1回の呼び出しで1打で、くり返しの時計を残さない。iOS が押し続けで何度も呼べば、その回数だけ送る
    public func hardwareKeyOnce(usage: Int, characters: String, charactersIgnoringModifiers: String, mods: KeyMods) {
        _ = hardwareKey(usage: usage, characters: characters, charactersIgnoringModifiers: charactersIgnoringModifiers, mods: mods)
        hardwareKeyReleased(usage: usage)
    }
    /// **「利用者が端末を選んでいる」**（設計 6.3。外付けキーを PC へ送る式の片方。初めは true）。**ここに置くのは、場面（RootView・ScreenView・HardwareKeyController）が作り直されても残すため**。
    /// 変えるのは下の2つだけ。**片付け（①②③）・PC を替えた・sweep では変えない**
    public private(set) var terminalChosen = true
    public func fieldEditingBegan() { terminalChosen = false }   // どの欄でも、編集が始まった（HardwareKeyController が、始まりの知らせで呼ぶ）。terminalChosen = false
    public func terminalChosenByUser() { terminalChosen = true }   // 端末を選ぶ操作（HardwareKeyController.takeKeys が呼ぶ）。terminalChosen = true
    public func hardwareKeysStopped() { keys.hardwareStopped() }   // 部品が「送らない」に変わった（何か出た・操作できない・欄に書き始めた）。keys.hardwareStopped()
    public func selectedMachineChanged(to source: String?) {   // text を空にし、前に見た文字も空にする。待っていた声の結果も捨てる（変換の途中の文字も消える）
        write("")
        held = nil
        lastSpoken = nil   // 前の PC で足した文字は、新しい PC の欄には続かない
        compositionChanged(false)   // 前の PC の文字は足さない（held を先に消してから）
    }

    // MARK: 内部

    /// **モデルの側から欄の文字を変える、ただ1つの口**（送って空にする・声の文字を足す・CTRL を付けて送った文字を取り除く・PC を替えた）。前に見た文字もそろえ、欄にもその場で写す。
    /// text を変えるだけだと、欄が書いた値を、画面が描き直される前に書き換えた時に、SwiftUI は欄へ写さない（測った）: 送った文字が欄に残って、もう一度送られる・足した声の文字が見えないまま送られる
    private func write(_ newText: String) {
        text = newText
        previous = newText
        field?.show(newText)
    }

    /// newText が previous に1つのスカラーを挿入した物なら、その挿入された文字（そうでなければ nil）
    static func singleInsertion(of previous: String, in newText: String) -> Unicode.Scalar? {
        let old = Array(previous.unicodeScalars)
        let new = Array(newText.unicodeScalars)
        guard new.count == old.count + 1 else { return nil }
        var i = 0
        while i < old.count, old[i] == new[i] { i += 1 }   // 最初に違う所
        // 残りは、new の1つ後ろからが old と同じ
        guard Array(new[(i + 1)...]) == Array(old[i...]) else { return nil }
        return new[i]
    }

    /// 欄がちょうど1つのスカラー（コードポイント）なら、それ
    static func singleCharacter(_ s: String) -> Unicode.Scalar? {
        let scalars = Array(s.unicodeScalars)
        return scalars.count == 1 ? scalars[0] : nil
    }
}
