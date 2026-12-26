import SwiftUI
import IkesuCore
import IkesuFeatures
/// 下の1行（ESC・入力欄・🎤・⏎）。⏎ は1つだけで、押すと ExtraKeysModel の onAction(.submit) へ行く（ここから input.submit() を呼ばない。ScreenModels がつなぐ）。
/// 入力欄の Return（onSubmit）だけが、input.submit() のあとにフォーカスを入れ直す。⏎ のキーは、フォーカスに触らない。
/// TextField は input.text に直接つなぎ、.onChange(of: input.text) から input.changed(_:) を呼ぶ。フォーカスは ScreenView が持つ（focus で受ける）。
/// 識別子: screen.key.ESC（ESC）・screen.input（欄）・screen.enter（⏎）。🎤 の識別子と中身は、voice を渡す側が付ける（VoiceButton）。
/// enabled が false の間は、入力欄と ⏎ を出したまま無効にする（ScreenView が screen.inputFieldEnabled を渡す）。
struct InputLineView<Voice: View>: View {
    @Bindable var input: InputLineModel
    let keys: ExtraKeysModel
    let placeholder: String
    let enabled: Bool
    var focus: FocusState<Bool>.Binding
    @ViewBuilder let voice: () -> Voice

    var body: some View {
        HStack(spacing: 4) {
            ExtraKeyButton(key: Self.key(labeled: "ESC"), keys: keys, identifier: "screen.key.ESC")
                .frame(width: 52)
            TextField(placeholder, text: $input.text)
                .textFieldStyle(.roundedBorder)
                .focused(focus)
                .onChange(of: input.text) { _, newText in
                    input.changed(newText)
                }
                .onSubmit {
                    input.submit()
                    focus.wrappedValue = true
                }
                .onKeyPress(.tab, phases: .down) { press in
                    guard ForwardedTab.accepts(press.modifiers) else { return .ignored }
                    input.hardwareKeyOnce(usage: 43, characters: "\t", charactersIgnoringModifiers: "\t", mods: .ctrl)
                    return .handled
                }
                .accessibilityIdentifier("screen.input")
                .disabled(!enabled)
                .frame(maxWidth: .infinity)
            voice()
            ExtraKeyButton(key: Self.submitKey, keys: keys, identifier: "screen.enter")
                .frame(width: 52)
                .disabled(!enabled)
        }
    }

    /// 固定の段のキーを、ラベルで探す（ESC）
    private static func key(labeled label: String) -> ExtraKey {
        ExtraKeys.fixedRow.first { $0.label == label } ?? ExtraKey(label: label, main: .code(.escape, mods: []))
    }

    /// 固定の段の ⏎（送信のキー）
    private static var submitKey: ExtraKey {
        ExtraKeys.fixedRow.first { if case .action(.submit) = $0.main { return true } else { return false } }
            ?? ExtraKey(label: "⏎", main: .action(.submit))
    }
}

/// 入力欄から PC へ送るのは、Ctrl だけを付けた Tab（Shift・Option・⌘ が付いた物は送らない。Caps Lock は見ない）
enum ForwardedTab {
    static func accepts(_ modifiers: EventModifiers) -> Bool {
        modifiers.intersection([.control, .shift, .option, .command]) == .control
    }
}
