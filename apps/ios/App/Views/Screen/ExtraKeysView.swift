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

/// 1つのキー。指の動きを、モデルの番号つきの口へ渡すだけ。吹き出しは、モデルの bubble を読む。
/// 指の動きが途中で終わった時（シートが出た・段がしまわれた・画面から外れた）は、SwiftUI が onEnded を呼ばないので、
/// 「まだ押している番号が残っている」を見て、touchCancelled で止める（updating の状態が戻った時と、画面から外れた時）。
/// 待っている修飾キーは、キーの背景を強調色にし、読み上げの印（isSelected）を付ける。
struct ExtraKeyButton: View {
    let key: ExtraKey
    let keys: ExtraKeysModel
    let identifier: String?
    /// 今押している1回の番号（nil = 押していない）
    @State private var press: Int?
    @GestureState private var touching = false

    var body: some View {
        let pending = isPendingModifier
        Text(key.label)
            .font(.callout)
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
                        if press == nil {
                            press = keys.touchDown(key, y: value.startLocation.y)
                        }
                        keys.touchMoved(y: value.location.y, press: press)
                    }
                    .onEnded { _ in
                        guard let number = press else { return }
                        press = nil
                        keys.touchUp(press: number)
                    }
            )
            .onChange(of: touching) { _, isTouching in
                if !isTouching { cancelPress() }
            }
            .onDisappear { cancelPress() }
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

    /// 押している途中なら、止める（番号が残っている時だけ。onEnded が先に済ませていれば、何もしない）
    private func cancelPress() {
        guard let number = press else { return }
        press = nil
        keys.touchCancelled(press: number)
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
