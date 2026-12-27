import SwiftUI
import IkesuCore
import IkesuFeatures
/// 追加のキーの出し入れする3段と、取っ手（ExtraKeys.rows）。取っ手は、閉じている間は待っている修飾キーの文字を出す（KeyPanel.handleLabel）。
/// 識別子: screen.keys.handle・screen.key.<label>（下の1行は InputLineView が、ESC と ⏎ に screen.key.ESC・screen.enter を付ける）
struct ExtraKeysView: View {
    let keys: ExtraKeysModel
    var body: some View {
        VStack(spacing: 6) {
            Button {
                keys.open.toggle()
            } label: {
                Text(keys.handleLabel.isEmpty ? "キー" : keys.handleLabel)
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .accessibilityLabel(keys.open ? "キーを閉じる" : "キーを開く")
            .accessibilityIdentifier("screen.keys.handle")
            if keys.open {
                ForEach(Array(ExtraKeys.rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 4) {
                        ForEach(row, id: \.label) { key in
                            ExtraKeyButton(key: key, keys: keys, identifier: "screen.key.\(key.label)")
                        }
                    }
                }
            }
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
    @State private var press: HeldKey
    @GestureState private var touching = false

    init(key: ExtraKey, keys: ExtraKeysModel, identifier: String?, press: HeldKey = HeldKey()) {
        self.key = key
        self.keys = keys
        self.identifier = identifier
        _press = State(initialValue: press)
    }

    var body: some View {
        let pending = isPendingModifier
        Text(key.label)
            .font(.callout)
            .lineLimit(1)
            .minimumScaleFactor(0.7)   // 狭い列の CTRL・BKSP を2行にしない
            .frame(maxWidth: .infinity, minHeight: 40)
            .foregroundStyle(pending ? Color.black : Color.primary)
            .background(RoundedRectangle(cornerRadius: 6).fill(pending ? Color.accentColor : Color.secondary.opacity(0.2)))
            .contentShape(Rectangle())
            .overlay(alignment: .top) {
                if let bubble = keys.bubble, bubble.key == key, let popup = bubble.key.popupLabel {
                    Text(popup)
                        .font(.caption.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(bubble.up ? Color.accentColor : Color.secondary.opacity(0.3)))
                        .offset(y: -42)
                }
            }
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
            .accessibilityLabel(key.label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(pending ? .isSelected : [])
            .accessibilityAction {
                let number = keys.touchDown(key, y: 0)
                keys.touchUp(press: number)
            }
            .modifier(OptionalIdentifier(identifier: identifier))
    }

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
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}
