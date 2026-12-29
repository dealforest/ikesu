import SwiftUI
import IkesuCore
import IkesuFeatures
/// 追加のキーの段と、取っ手。並べ方（3段・1段・大きな文字）は layout（KeyLayout）が決め、ここは KeyLayout.pages を描くだけ。取っ手は、閉じている間は待っている修飾キーの文字を出す（KeyPanel.handleLabel）。
/// 1段の時（横向きの iPhone）は、開いている間、取っ手・切り替え・「キーボードを閉じる」も、キーと同じ段に入れる（段を増やすと、キーボードの上に端末が残らない）。
/// 待っている修飾キーが、今の組に無い時は、開いている間も取っ手に出す（見えないまま、次の1打に付くのを防ぐ）。
/// 識別子: screen.keys.handle・screen.keys.page（組の切り替え）・screen.keyboard.hide・screen.key.<label>（下の1行は InputLineView が、ESC と ⏎ に screen.key.ESC・screen.enter を付ける）
struct ExtraKeysView: View {
    let keys: ExtraKeysModel
    var layout: KeyLayout = .rows
    /// キーボードを閉じる（入力欄にフォーカスがある間だけ渡す。nil ならボタンを出さない）
    var hideKeyboard: (() -> Void)?
    /// 縦が短い場所（キーの高さ 40）
    var low = false
    /// 出している組（KeyLayout.pages の番号）。最初に出す組は initialPage（試験で、どの組でも見るため。普段は 0）
    @State private var page: Int
    /// 取っ手の文字の左の端（この段の座標）。送り先の1行が、文字の手前で止まるために使う
    var onHandleLeft: ((CGFloat) -> Void)?
    @ScaledMetric(relativeTo: .caption) private var stripHandleWidth = 30.0

    init(keys: ExtraKeysModel, layout: KeyLayout = .rows, hideKeyboard: (() -> Void)? = nil, low: Bool = false, initialPage: Int = 0,
         onHandleLeft: ((CGFloat) -> Void)? = nil) {
        self.keys = keys
        self.layout = layout
        self.hideKeyboard = hideKeyboard
        self.low = low
        self.onHandleLeft = onHandleLeft
        _page = State(initialValue: initialPage)
    }

    private var pages: [KeyLayout.Page] { layout.pages }
    private var shown: Int { min(page, pages.count - 1) }
    private var rows: [[ExtraKey]] { pages[shown].rows }
    private var isStrip: Bool { layout == .strip || layout == .narrowStrip }

    var body: some View {
        if isStrip && keys.open {
            HStack(spacing: KeyLayout.spacing) {
                handle.frame(width: max(44, stripHandleWidth))
                keyButtons(rows.flatMap { $0 })
                pageButton.fixedSize()
                hideButton
            }
            .padding(.bottom, 4)   // 入力の段との間（帯は、今の高さのまま）
        } else {
            VStack(spacing: 0) {   // 段と段の間は 0（見た目の間は、キーの塗りの上下 2 ずつ。当たりは切れ目なく 44）
                HStack(alignment: .bottom, spacing: 6) {   // 取っ手と、「キーボードを閉じる」は、別の区画（当たりが重ならない）。下の端を揃える
                    handle.frame(maxWidth: .infinity)
                    hideButton
                }
                if keys.open {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        HStack(spacing: KeyLayout.spacing) {
                            keyButtons(row)
                            if pages.count > 1 && index == rows.count - 1 { pageButton }
                        }
                    }
                }
            }
            // 取っ手と次の段の間は、取っ手の下の余白に入れる（帯は、閉じている時も下に 4 要る）。キーの段の下は、入力の段との間 2（塗りが下に 2 空くので、見た目は 4）
            .padding(.bottom, isStrip ? 4 : (keys.open ? 2 : 0))
        }
    }

    private var handle: some View {
        Button {
            keys.open.toggle()
        } label: {
            let mods = keys.handleLabel(visible: pages[shown].modifiers)
            Text(mods.isEmpty ? "キー" : mods)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("extraKeys")).minX } action: { onHandleLeft?($0) }
                .background(TestMark(id: "mark.screen.keys.handleLabel"))
                .font(.caption.bold())
                .foregroundStyle(mods.isEmpty ? Color.primary : Color.accentColor)   // 緑は、待っている修飾キーの時だけ
                .lineLimit(isStrip && keys.open ? 2 : 1)
                .minimumScaleFactor(ExtraKeyButton.smallestScale)
                .padding(.top, 4)
                .padding(.bottom, isStrip ? 4 : 8)   // 下の 4 は、取っ手と次の段の間（段の表示）
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: isStrip && keys.open ? 40 : nil)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)   // 既定の強調色（緑）を付けない
        .accessibilityLabel(keys.open ? "キーを閉じる" : "キーを開く")
        .accessibilityValue(keys.handleLabel(visible: pages[shown].modifiers))   // 待っている修飾キー（文字で出しているのと同じ物）
        .accessibilityIdentifier("screen.keys.handle")
        .background(TestMark(id: "mark.screen.keys.handle"))
    }

    private func keyButtons(_ row: [ExtraKey]) -> some View {
        ForEach(row, id: \.label) { key in
            ExtraKeyButton(key: key, keys: keys, identifier: "screen.key.\(key.label)", spokenName: key.label == "⏎" ? "PC に Enter を送る" : nil, low: low, minScale: layout == .narrowStrip ? ExtraKeyButton.smallestNarrowScale : ExtraKeyButton.smallestScale, inset: low ? 0 : 2)
        }
    }

    /// 組の切り替え。文字は、押すと出る組
    private var pageButton: some View {
        let next = (shown + 1) % pages.count
        return Button {
            page = next
        } label: {
            Text(pages[next].name)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(ExtraKeyButton.smallestScale)
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: isStrip ? 40 : 44)   // 当たりは 44（段の表示）。帯の表示は今の 40 のまま
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...ExtraKeyButton.largestType)
        .accessibilityLabel("\(pages[next].spoken)のキーを出す")
        .accessibilityIdentifier("screen.keys.page")
    }

    /// キーボードを閉じる（取っ手の段の右端。段の高さは変わらない）
    @ViewBuilder private var hideButton: some View {
        if let hideKeyboard {
            Button(action: hideKeyboard) {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .frame(minWidth: 44, minHeight: 28)   // 当たりは幅 44・高さ 28（HIG の最小）。取っ手の段の高さを広げない
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .dynamicTypeSize(...ExtraKeyButton.largestType)   // キーと同じ上限（これより大きいと、印が下のキーにかかる）
            .accessibilityLabel("キーボードを閉じる")
            .accessibilityIdentifier("screen.keyboard.hide")
            .background(TestMark(id: "mark.screen.keyboard.hide"))   // 目印は、当たり（28）そのもの
            // 下の端でそろえているので、この値では位置は変わらない（段の高さを広げないため）。当たりの 28 のうち 1.7 は、盆の上の縁の方へ出す（段の高さは取っ手の段のまま）
            .padding(.top, -4)
        }
    }
}

/// 今押している1回の番号（nil = 押していない）を持ち、指の動きをモデルの番号つきの口へ渡す
@MainActor final class HeldKey {
    private var number: Int?

    func moved(_ key: ExtraKey, _ keys: ExtraKeysModel, startY: Double, y: Double) {
        if number == nil { number = keys.touchDown(key, y: startY) }
        keys.touchMoved(y: y, press: number)
    }

    func ended(_ keys: ExtraKeysModel, y: Double) {
        guard let current = number else { return }
        number = nil
        keys.touchUp(press: current, y: y)
    }

    /// 押している途中なら、止める（番号が残っている時だけ。ended が先に済ませていれば、何もしない）
    func cancelled(_ keys: ExtraKeysModel) {
        guard let current = number else { return }
        number = nil
        keys.touchCancelled(press: current)
    }
}

/// 1つのキー。指の動きを、モデルの番号つきの口へ渡すだけ。吹き出しは、モデルの bubble を読む。
/// 指の動きが途中で終わった時（シートが出た・段がしまわれた・画面から外れた）は、SwiftUI が onEnded を呼ばないので、
/// 「まだ押している番号が残っている」を見て、touchCancelled で止める（updating の状態が戻った時と、画面から外れた時）。
/// 待っている修飾キーは、キーの背景を強調色にし、読み上げの印（isSelected）を付ける。
struct ExtraKeyButton: View {
    let key: ExtraKey
    let keys: ExtraKeysModel
    let identifier: String?
    /// 表示の題（送る値は key のまま。「改行」「送信」など）。nil なら key.label
    var title: String?
    /// 読み上げの名前（nil なら key.label）
    var spokenName: String?
    /// 縦が短い場所（横向きの iPhone・低い iPad の窓）。高さ 40（ほかは 44）
    var low = false
    /// 名前を縮めてよい割合（既定 smallestScale。細い組だけ smallestNarrowScale）
    var minScale: CGFloat = ExtraKeyButton.smallestScale
    /// 地（塗り）を、当たりの上下から空ける量。当たりは 44 のまま、塗りだけ 40 にする（見た目の間）
    var inset: CGFloat = 0
    @State private var press: HeldKey
    @GestureState private var touching = false
    /// 押せない時（.disabled の外側に置かれた時）は、文字を薄くする。薄さは無効の🎤（VoiceButton）と同じ 0.35。塗りは変えない
    @Environment(\.isEnabled) private var isEnabled
    static let disabledTextOpacity = 0.35
    /// 名前を、キーの幅に入れるために縮めてよい割合（「CT…」のように欠けると、どのキーか分からない）
    static let smallestScale = 0.5
    /// 細い組（narrowStrip）だけ、もっと縮めてよい割合。この組は、低い・細い・文字が大きい・修飾の組が全部重なった時にだけ出る。
    /// 24pt の CTRL を入れると文字は約 10pt になり、ふつうの文字の大きさで見る物（16pt の 0.6 倍）と同じ。欠けるよりよく、組を増やすと押す回数が増える
    static let smallestNarrowScale = 0.35
    /// キーの文字の上限。これより大きいと、4列でも名前が入らず、段だけが高くなって端末が隠れる
    static let largestType = DynamicTypeSize.accessibility3

    init(key: ExtraKey, keys: ExtraKeysModel, identifier: String?, title: String? = nil, spokenName: String? = nil,
         low: Bool = false, minScale: CGFloat = ExtraKeyButton.smallestScale, inset: CGFloat = 0, press: HeldKey = HeldKey()) {
        self.key = key
        self.keys = keys
        self.identifier = identifier
        self.title = title
        self.spokenName = spokenName
        self.low = low
        self.minScale = minScale
        self.inset = inset
        _press = State(initialValue: press)
    }

    var body: some View {
        let pending = isPendingModifier
        Text(Self.displayTitle(key: key, title: title))
            .font(.callout)
            .lineLimit(1)
            .minimumScaleFactor(minScale)   // 狭い列の CTRL・BKSP を、2行にしない・途中で切らない
            .background(TestMark(id: "mark.keylabel.\(key.label)", text: "\(minScale)"))   // 文字の描いた幅（試験で、待っている時と同じ広さかを見る）と、縮める割合（試験で照合）
            .frame(maxWidth: .infinity, minHeight: (low ? 40 : 44) - 2 * inset)   // 塗りの高さ。当たりは下の padding で 44 になる
            .foregroundStyle(Self.textColor(pending: pending, enabled: isEnabled))
            .background(RoundedRectangle(cornerRadius: GlassShape.key).fill(fill(pending: pending, key: key)))
            .overlay(alignment: .bottom) {
                if pending {   // 待っている修飾キーの印（色だけに頼らない）。文字の下の短い線。文字の幅を取らない（iOS の Caps Lock と同じ考え）
                    Capsule().fill(Color.onAccent).frame(height: 3)
                        .background(TestMark(id: "mark.screen.key.pending.\(key.label)"))
                        .padding(.horizontal, 10).padding(.bottom, 2)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .top) {
                if let bubble = keys.bubble, bubble.key == key, let popup = bubble.key.popupLabel {
                    Text(bubble.up ? "↑ \(popup)" : popup)   // 上へ滑らせた（exit になる）印は、色だけに頼らず矢印も付ける
                        .font(.caption.bold())
                        .fixedSize()
                        .foregroundStyle(bubble.up ? Color.onAccent : Color.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(bubble.up ? Color.accentColor : Color.secondary.opacity(0.3)))
                        .background(TestMark(id: "mark.screen.bubble"))
                        .visualEffect { content, proxy in content.offset(y: -proxy.size.height - 8) }   // 文字の大きさによらず、キーのすぐ上に出す（キーに重ねると、指で隠れる）
                }
            }
            .padding(.vertical, inset)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .updating($touching) { _, state, _ in state = true }
                    .onChanged { value in
                        press.moved(key, keys, startY: value.startLocation.y, y: value.location.y)
                    }
                    .onEnded { value in press.ended(keys, y: value.location.y) }
            )
            .onChange(of: touching) { _, isTouching in
                if !isTouching { press.cancelled(keys) }
            }
            .onDisappear { press.cancelled(keys) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenName ?? key.label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(pending ? .isSelected : [])
            .accessibilityAction {
                let number = keys.touchDown(key, y: 0)
                keys.touchUp(press: number)
            }
            .modifier(OptionalIdentifier(identifier: identifier))
            .dynamicTypeSize(...Self.largestType)
    }

    /// 文字の色: 待っている修飾キーは onAccent、ほかは primary。押せない時は、どちらも同じ割合で薄くする（地は変えない）
    static func textColor(pending: Bool, enabled: Bool) -> Color {
        let base = pending ? Color.onAccent : Color.primary
        return enabled ? base : base.opacity(disabledTextOpacity)
    }

    /// キーの地の色: 待っている修飾キーは強調色、押している間は少し濃く、ほかは薄く
    private func fill(pending: Bool, key: ExtraKey) -> Color {
        if pending { return Color.accentColor }
        return touching && keys.isPressed(key) ? Color.secondary.opacity(0.45) : Color.secondary.opacity(0.2)   // 取り消した押しは、指が残っていても濃くしない（touching を先に見る）
    }

    /// 画面に描く文字（題があればそれ、なければキーの名前）。試験は、この関数の値の幅を測る（描く物と同じ）
    static func displayTitle(key: ExtraKey, title: String?) -> String { title ?? key.label }

    /// このキーが、待っている修飾キーか（キーの main が修飾キーで、その修飾が待っている）
    private var isPendingModifier: Bool {
        guard case .modifier(let mods) = key.main else { return false }
        return !keys.pendingMods.intersection(mods).isEmpty
    }
}

/// 識別子が nil の時は付けない（ViewModifier で条件を1か所に置く）
private struct OptionalIdentifier: ViewModifier {
    let identifier: String?
    func body(content: Content) -> some View {
        if let identifier {
            content
                .accessibilityIdentifier(identifier)
                .background(TestMark(id: "mark.\(identifier)"))   // 描いた幅（名前が欠けないか）を試験で見る
        } else {
            content
        }
    }
}
