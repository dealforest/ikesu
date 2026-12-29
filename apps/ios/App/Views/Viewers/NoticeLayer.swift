import SwiftUI
import UIKit
import IkesuFeatures

/// 知らせの置き場所の形。端末の高さと、要る高さだけで決める（値だけの関数。試験は値の表で書ける）
/// 要る高さ: 取得中（縦）`card` = 24 + 題 + 4 + ボタン、取得中（1行）`line` = ボタン、知らせ（1行）`note` = 文字 + 16、隙間は 8。
/// `height` が 0 以下（まだ測っていない）の時は、普段の形（横に並べない・1行にしない）
struct NoticeForm: Equatable {
    /// 取得中と知らせを横に並べる
    var sideBySide: Bool
    /// 取得中の中身を1行にする
    var row: Bool
    /// 取得中の上下の余白を 0 にする（ボタンの 44 だけ）
    var flat: Bool
    /// 知らせを出す（取得中が出ていて高さが足りない時は、知らせを隠して取得中を優先する）
    var showsToast: Bool

    static func resolve(height: CGFloat, wide: Bool, lowArea: Bool, fetching: Bool, toast: Bool,
                        titleLine: CGFloat, noteLine: CGFloat, button: CGFloat) -> NoticeForm {
        guard height > 0 else { return NoticeForm(sideBySide: false, row: false, flat: false, showsToast: true) }
        let card = 24 + titleLine + 4 + button
        let line = button
        let note = noteLine + 16
        let sideBySide = wide && (lowArea || height < card + 8 + note)
        let row = sideBySide || height < (toast ? card + 8 + note : card)
        let flat = row && height < line + 12 + ((sideBySide || !toast) ? 0 : 8 + note)
        let showsToast = !fetching || sideBySide || height >= line + 8 + note
        return NoticeForm(sideBySide: sideBySide, row: row, flat: flat, showsToast: showsToast)
    }
}

/// 知らせの読み上げ。送る所は、ここ1つ。試験は差し替えて、何を何回読んだかを見る
@MainActor enum NoticeAnnounce {
    static var send: (String) -> Void = { text in AccessibilityNotification.Announcement(text).post() }
}

/// 取得中の表示と、一時の知らせを、置き場所（app.overlayHost == host）の時だけ出す。置き場所ごとに持ち主は1つ。
/// `.root` は端末の下の端（ScreenView+Status の重ね）に置き、`.panel`・`.settings` は OverlayPresenter が重ねる。
/// `.root` の知らせは端末の上に重なるので、下の部品へ触れを通さない（ToastView・MediaProgressView の注釈）
/// `lowArea`: 低い場所（横の iPhone など）。文字の上限を、下の段と同じ accessibility1 にする。`wide` は端末の幅が 600 以上
/// `height`: この置き場所に使える高さ（端末の高さから、上の帯を引いたもの）。0 は、まだ測っていない
struct NoticeLayer: View {
    let app: AppModel
    let host: OverlayHost
    var lowArea = false
    var wide = false
    var height: CGFloat = 0
    /// 押せる知らせ（開いている間に来た質問）の持ち主。端末の上（.root）だけ出す
    var panel: DecisionsPanelModel? = nil
    /// 覆い・選ぶ画面の間は、押せる知らせを描かない（今の値。描く時と押す時の両方で見る）
    var blocked = false
    var blockedNow: () -> Bool = { false }
    @Environment(\.dynamicTypeSize) private var environmentSize
    /// 読み上げ済みの押せる知らせの番号（同じ番号は、描き直しや覆いの後でも読み直さない）
    @State private var announcedSerial: Int?
    /// 今、描いている押せる知らせ（描く・読む・押すの全部がこの1つの値で決まる）。覆いの裏・ビューア・取得中・一時の知らせ・覆いの間は出さない
    private var visibleArrival: Arrival? {
        guard host == .root, !app.covered, app.ui.toast == nil, !blocked, panel != nil else { return nil }
        if case .fetching = app.media.state { return nil }
        return app.ui.arrival
    }
    /// 知らせの面が、下の部品へ触れを通すか。端末の上（.root）だけは通さない（触れを PC へ届けない）
    static func passesTouches(host: OverlayHost) -> Bool { host != .root }
    var body: some View {
        Group {
            if app.overlayHost == host {
                // 高さは、文字の上限を掛けた大きさで測る（描く大きさと同じ）。ボタンの文字の上限は accessibility1
                let size = min(environmentSize, lowArea ? .accessibility1 : .accessibility5)
                let buttonSize = min(environmentSize, .accessibility1)
                let fetching: Bool = { if case .fetching = app.media.state { return true } else { return false } }()
                let form = NoticeForm.resolve(
                    height: height, wide: wide, lowArea: lowArea, fetching: fetching, toast: app.ui.toast != nil,
                    titleLine: Self.line(.body, size), noteLine: Self.line(.footnote, size),
                    button: max(44, Self.line(.body, buttonSize) + 16))
                // 押せる知らせは、一時の知らせ・取得中と重ねない（どれも出ていない時だけ、1行で出す）
                if let arrival = visibleArrival, let panel {
                    ArrivalRow(app: app, arrival: arrival, panel: panel, blockedNow: blockedNow)
                        .dynamicTypeSize(lowArea ? ...DynamicTypeSize.accessibility1 : ...DynamicTypeSize.accessibility5)
                } else {
                    AnyLayout(form.sideBySide ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))) {
                        MediaProgressView(app: app, row: form.row, flat: form.flat)
                        if form.showsToast { ToastView(app: app, passesTouches: Self.passesTouches(host: host)) }
                    }
                    .dynamicTypeSize(lowArea ? ...DynamicTypeSize.accessibility1 : ...DynamicTypeSize.accessibility5)
                }
            }
        }
        // 知らせが出た時だけ読む。置き場所が替わっただけでは読まない（文が変わらないため）
        .onChange(of: app.ui.toast) { _, text in
            if app.overlayHost == host, let text { NoticeAnnounce.send(text) }
        }
        // 押せる知らせは、描かれた時に番号ごとに1回だけ読む。覆い・一時の知らせの間は読まず、出た時に読む
        .onChange(of: visibleArrival?.serial, initial: true) { _, serial in
            guard let arrival = visibleArrival, serial != announcedSerial else { return }
            announcedSerial = arrival.serial
            NoticeAnnounce.send(arrival.line(readable: app.connections.canReadBody(source: arrival.source)))
        }
    }

    /// 文字1行の高さ（その大きさで）
    static func line(_ style: UIFont.TextStyle, _ size: DynamicTypeSize) -> CGFloat {
        UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: size.uiCategory)).lineHeight
    }
}

extension DynamicTypeSize {
    /// SwiftUI の文字の大きさを、UIKit の区分で表す（高さを測る時に使う）
    var uiCategory: UIContentSizeCategory {
        switch self {
        case .xSmall: .extraSmall
        case .small: .small
        case .medium: .medium
        case .large: .large
        case .xLarge: .extraLarge
        case .xxLarge: .extraExtraLarge
        case .xxxLarge: .extraExtraExtraLarge
        case .accessibility1: .accessibilityMedium
        case .accessibility2: .accessibilityLarge
        case .accessibility3: .accessibilityExtraLarge
        case .accessibility4: .accessibilityExtraExtraLarge
        case .accessibility5: .accessibilityExtraExtraExtraLarge
        @unknown default: .large
        }
    }
}
