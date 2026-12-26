import Foundation
import Observation
import IkesuCore
import IkesuLink
@MainActor @Observable public final class FileSendModel: LockSweeping {
    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private var savedSource: String?      // 保存の帯を出した時の PC（今見ている PC でなくてもよい）
    @ObservationIgnored private var savedTimer: Task<Void, Never>?
    /// 「「<PC の名前>」に保存しました」とパス（K/ScreenActivity.kt:838-845）。3秒で消す（次の保存が来たら数え直す。設計 7.6「番号と実体の表」 の「短い時計」）。**受けるのは、この init がつなぐ app.screen.onFileSaved**（つなぐのは、ここ1か所。閉包は、自分を弱く持つ）。受けた時の、今見ている PC を覚える。**片付けで時計を取り消す時は、同じ関数の中で savedBanner も nil にする**（②: **覚えた PC の時。今見ている PC でなくてもよい** = A で保存して B へ移った後の、A の鍵。③: いつも）。**① と、PC を替えただけでは、消さない**（時計が消す）
    public private(set) var savedBanner: String?
    public enum Progress: Equatable, Sendable { case loading(name: String), waitingOpen(name: String), sending(name: String) }
    /// 読み込みの1回ぶん（最後に始めた物だけが、表示のために残る）
    private struct Loading: Equatable { let seq: Int; let name: String; let target: SendTarget }
    private var loading: Loading?
    @ObservationIgnored private var seq = 0
    public init(app: AppModel) {
        self.app = app
        app.screen.onFileSaved = { [weak self] path in self?.saved(path: path) }
        app.register(self)
    }
    /// 送っている間の表示。loading（読み込んでいる。このモデルが持つ。**返すのは、最後に始めた読み込みが続いていて、その送り先が今も有効 = app.screen.isCurrent(target) の間だけ**: 片付け・PC の切り替え・E24 で送り先が無効になったら、読み込みが終わる前でも出さない。ほかの項目を片付けで消す処理は要らない）→ app.screen.fileProgress の .waitingOpen・.sending。文は「「<名>」を読み込んでいます…」「画面が開いたら「<名>」を送ります…」「「<名>」を送っています…」
    public var progress: Progress? {
        guard let app else { return nil }
        if let l = loading, app.screen.isCurrent(l.target) {
            return .loading(name: l.name)
        }
        switch app.screen.fileProgress {
        case .waitingOpen(let name)?: return .waitingOpen(name: name)
        case .sending(let name)?: return .sending(name: name)
        case nil: return nil
        }
    }
    /// 選び始める。**今の送り先を返すだけで、このモデルは「選んでいる最中」の状態を持たない**（返した送り先は、選ぶ画面を1回出すごとに作る物 = PhotoPickerSheet・DocumentPickerSheet の coordinator が持ち、結果と一緒に picked へ返す。遅れて届いた前の回の結果は、前の回の送り先を運ぶので、後の選択に混ざらない）。送れない状態なら nil（選ぶ画面は出さない。知らせは、設計 6.7 の「送れなかった時の知らせと認証」の表の、📎 の行。文は、ScreenRouting.sendBlock の理由の文）
    public func begin() -> SendTarget? {
        guard let app else { return nil }
        if let target = app.screen.currentTarget() { return target }
        app.showToast(app.screenSendBlock().failureText)
        return nil
    }
    /// 待たせていた依頼を選ぶ画面で出す前に、固定した送り先がまだ有効かを見る。無効なら begin() と同じ理由の文を出して false（選ぶ画面は出さない）
    public func confirm(_ target: SendTarget) -> Bool {
        guard let app else { return false }
        if app.screen.isCurrent(target) { return true }
        app.showToast(app.screenSendBlock().failureText)
        return false
    }
    /// name は元の名前（取れなければ nil → 「photo-<yyyyMMdd-HHmmss>.<fileExtension>」を作る。fileExtension は選んだものの種類から。無ければ "bin"）。大きすぎる（「20 MB までのファイルを選んでください」）は、理由の文を app.showToast。**読めなかった・sendFile が false は、app.showBanner(ScreenSendBlock.fileFailureText, source: nil, kind: .fileSend)**（設計 6.7 の「ファイル」の行）。**始めに（読み込む前に）app.clearBanner(source: nil, kind: .fileSend)** = 次のファイルを選んだ時に、前の帯を消す（設計 6.7 の「ファイル」の行。送れなければ、帯は出直す。消すのは、ここ1か所）
    /// target は、その選択を始めた時に begin() が返したもの（呼ぶ側が、選ぶ画面と一緒に持っていた値）。**送り先は、この引数だけを使う**（読み直さない。**選んでいる最中の送り先は、モデルに置かない**。読み込みを始めた後は、その読み込みの番号・名前・送り先を、上の progress のために持つ）。.loading を**消す**のは、最後に始めた読み込みが終わった時（読み込みごとに番号を振る。**古い読み込みの終わりは、新しい読み込みの表示を消さない**）。**出さない**のは、その送り先が無効の間（上の progress。消すのとは別）。選ばずに閉じたときは、何も呼ばない
    public func picked(target: SendTarget, name: String?, fileExtension: String, load: @escaping () async -> Data?) async {
        guard let app else { return }
        app.clearBanner(source: nil, kind: .fileSend)
        seq += 1
        let mine = seq
        let shownName = Self.displayName(name: name, fileExtension: fileExtension, now: app.deps.now())
        loading = Loading(seq: mine, name: shownName, target: target)
        let data = await load()
        if seq == mine { loading = nil }
        guard let data else {
            app.showBanner(ScreenSendBlock.fileFailureText, source: nil, kind: .fileSend)
            return
        }
        guard data.count <= Attachment.maxBytes else {
            app.showToast("20 MB までのファイルを選んでください")
            return
        }
        if !app.screen.sendFile(name: shownName, data: data, target: target) {
            app.showBanner(ScreenSendBlock.fileFailureText, source: nil, kind: .fileSend)
        }
    }
    public func sweep(_ scope: SweepScope) {   // 設計 7.6 の片付けの表の、「持っている所」がこのクラスの行（保存先の帯と、読み込んでいる途中の写真・ファイル）
        switch scope {
        case .machine(let src, _):
            if src == savedSource { clearSaved() }   // 覚えた PC の鍵（今見ている PC でなくてもよい）
        case .all:
            clearSaved()
        case .transportLost:
            break   // 帯は、時計が消す
        }
    }

    // MARK: 内部

    /// 画面の番号つきの保存の知らせ（今の画面だけが届く）。帯を出し、3秒の時計を張り直す
    private func saved(path: String) {
        guard let app else { return }
        let name = app.screen.source.flatMap { app.connections.sources[$0]?.machine.name } ?? "PC"
        savedSource = app.screen.source
        savedBanner = AppModel.clipped("\(name) に保存しました\n\(path)")
        savedTimer?.cancel()
        let wait = deadlineSleep(app.deps.clock, after: .seconds(3))
        savedTimer = Task { [weak self] in
            do { try await wait() } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.clearSaved()
        }
    }

    private func clearSaved() {
        savedTimer?.cancel()
        savedTimer = nil
        savedBanner = nil
        savedSource = nil
    }

    /// 名前が無い・空なら「photo-<yyyyMMdd-HHmmss>.<拡張子>」（拡張子が無ければ bin）
    static func displayName(name: String?, fileExtension: String, now: Date) -> String {
        if let name, !name.isEmpty { return name }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "photo-\(formatter.string(from: now)).\(fileExtension.isEmpty ? "bin" : fileExtension)"
    }
}
