import Foundation
import Observation
import IkesuCore
import IkesuLink
@MainActor @Observable public final class NativeUiModel {   // 片付け（sweep）で消す物を持たないので、LockSweeping ではない
    @ObservationIgnored private weak var app: AppModel?
    public init(app: AppModel) { self.app = app }
    public var menu: NativeMenu? {   // 題名が空なら「メニュー」。閉じるボタンは「閉じる」
        guard let m = app?.screen.menu else { return nil }
        return m.title.isEmpty ? NativeMenu(title: "メニュー", items: m.items, selected: m.selected, filterable: m.filterable) : m
    }
    public var dialog: NativeDialog? { app?.screen.dialog }
    /// screen.nativeShownID（メニューもダイアログも出ていなければ nil）。**画面の使い道は2つだけ**: (a) シートの中身に .id(shownID)（入力欄の文字・絞り込みの文字を、次の回へ持ち越さない）。(b) ボタン・行を描く時にこの値を読み、押された時に choose・confirm・cancel の shown に渡す
    public var shownID: Int? { app?.screen.nativeShownID }
    public var dismissDisabled: Bool {   // dialog が noButtons か continueOnly なら true（画面は .interactiveDismissDisabled に渡す = 払って閉じられない）。メニューとほかのダイアログは false
        guard let d = dialog else { return false }
        return d.noButtons || d.continueOnly
    }
    public var sourceLabel: String {   // 「<PC の名前> の ikesu からの表示」
        guard let app, let src = app.screen.source, let source = app.connections.sources[src] else { return "" }
        return "\(source.machine.name) の ikesu からの表示"
    }
    // **メニュー・ダイアログを終えても、外付けキーを端末へ戻さない**（知らせる閉包を持たない。戻すのは、端末を押す・「キーボードを閉じる」だけ = HardwareKeyController.takeKeys）
    /// **下の3つは、shown が今の shownID と違えば、何も送らず、何も変えない**（前の問いを見て押した答えを、新しい問いへ送らない。PC は、none を挟まずに問いを替えることがある）
    public func choose(_ item: NativeMenuItem, shown: Int) {
        guard shown == shownID else { return }
        app?.screen.chooseMenu(item: item)
    }
    public func confirm(text: String?, shown: Int) {
        guard shown == shownID else { return }
        app?.screen.confirmDialog(text: text)
    }
    public func cancel(shown: Int) {   // 「閉じる」「やめる」のボタン。メニューなら screen.dismissMenu()（Esc を1回）、ダイアログなら screen.cancelDialog()
        guard shown == shownID, let screen = app?.screen else { return }
        if screen.menu != nil {
            screen.dismissMenu()
        } else {
            screen.cancelDialog()
        }
    }
    /// **シートが閉じた知らせ（Binding.presented の closed）から呼ぶ、ただ1つの入口**。今の shownID があれば cancel(shown: その値)、無ければ何もしない。= 項目を選んで閉じた・決定や取り消しのボタンで閉じた・合図が消えた・片付けの後に届いた「閉じた」では、何も送らない（その時は shownID が nil）
    /// **表示できない大きさ（E24）の間に払われた時**: cancel は、送り先が無いので、何も送らず、何も変えない（shownID が残る）→ **約 0.5 秒で、同じシートが出直す**（出す印が残っているため。攻める役が見本アプリで測った）。払えなくする・ボタンを無効にする決まりは、足さない。**打ちかけの文字は、出直しても残る**（攻める役が見本アプリの入力欄で測った。絞り込みの欄と、本物の NativeSheet では未確認）
    public func sheetClosed() {
        if let id = shownID { cancel(shown: id) }
    }
}
