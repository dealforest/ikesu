import SwiftUI
import UIKit
import IkesuCore
import IkesuFeatures
/// 下の1行（ESC・入力欄・🎤・⏎）。文字が大きい時（stacked）は、入力欄だけの段と、ESC・🎤・⏎ の段に分ける（1行のままだと、ESC が「E…」になり、入力欄がほとんど残らない）。
/// 入力欄は、どちらの形でも同じ場所（内側の HStack）に置く（作り直されると、打っている途中でキーボードが閉じる）。
/// ⏎ は1つだけで、押すと ExtraKeysModel の onAction(.submit) へ行く（ここから input.submit() を呼ばない。ScreenModels がつなぐ）。
/// 入力欄の Return（onSubmit）だけが、input.submit() のあとにフォーカスを入れ直す。⏎ のキーは、フォーカスに触らない。
/// TextField は input.text に直接つなぎ、.onChange(of: input.text) から input.changed(_:) を呼ぶ。フォーカスは ScreenView が持つ（focus で受ける）。
/// 識別子: screen.key.ESC（ESC）・screen.input（欄）・screen.enter（⏎）。🎤 の識別子と中身は、voice を渡す側が付ける（VoiceButton）。
/// enabled が false の間は、入力欄と ⏎ を出したまま無効にする（ScreenView が screen.inputFieldEnabled を渡す）。
struct InputLineView<Voice: View>: View {
    @Bindable var input: InputLineModel
    let keys: ExtraKeysModel
    let placeholder: String
    let enabled: Bool
    var stacked = false
    /// 縦が短い場所（キーの高さ 40）
    var low = false
    /// 上に物が出ている間（ScreenView の presenting）。Ctrl+Tab は、欄の onKeyPress の道でも送らない（欄にも入れない）
    var stopped = false
    var focus: FocusState<Bool>.Binding
    /// 欄の実際の幅（声で足した全文が入り切るかを、ScreenView が決めるため）
    var width: Binding<CGFloat>? = nil
    @ViewBuilder let voice: () -> Voice

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                if !stacked { SideKey { escape } }
                field
                if !stacked {
                    voice()
                    SideKey { submit }
                }
            }
            if stacked {
                HStack(spacing: 4) {
                    escape
                    voice()
                        .dynamicTypeSize(...ExtraKeyButton.largestType)   // 横のキーと同じ上限（これより大きいと、段からはみ出してキーボードに隠れる）
                        .frame(maxWidth: .infinity)
                    submit
                }
            }
        }
    }

    private var escape: some View {
        ExtraKeyButton(key: Self.key(labeled: "ESC"), keys: keys, identifier: "screen.key.ESC", low: low)
    }

    /// ⏎ の題。欄が空なら「改行」（Enter が1回）、文字があれば「送信」（文字だけ。改行は足さない）。送る値は変えない
    private var submit: some View {
        let title = Self.submitTitle(empty: input.text.isEmpty)
        return ExtraKeyButton(key: Self.submitKey, keys: keys, identifier: "screen.enter",
                              title: title, spokenName: title, low: low)
            .disabled(!enabled)
    }

    /// ⏎ の題（空の欄は「改行」、文字があれば「送信」）。送る値とは関係なく、見た目と読み上げの名前だけを決める
    static func submitTitle(empty: Bool) -> String { empty ? "改行" : "送信" }

    private var field: some View {
        TextField(placeholder, text: $input.text, prompt: Text(placeholder).foregroundStyle(Color(uiColor: .secondaryLabel)))
            .textFieldStyle(.roundedBorder)
            .focused(focus)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width?.wrappedValue = $0 }
            .onChange(of: input.text) { _, newText in
                input.changed(newText)
            }
            .onChange(of: stopped) { _, now in input.stopped = now }
            // この欄が編集を始めた: 追加のキーの文字（/ など）を、カーソルの所へ入れる口を渡す
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { note in
                guard let field = note.object as? UITextField, field.placeholder == placeholder else { return }
                input.field = TextFieldInput(field)
            }
            // 変換の始まり・終わり（この欄の UITextField から知る）。替えるのは compositionChanged だけ
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidChangeNotification)) { note in
                guard let field = note.object as? UITextField, field.placeholder == placeholder else { return }
                input.compositionChanged(field.markedTextRange != nil)
            }
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification)) { note in
                guard let field = note.object as? UITextField, field.placeholder == placeholder else { return }
                if field.markedTextRange != nil { field.unmarkText() }   // 未確定の印が残っていると、次に打つ文字が、見えている文字を置き換えて消す
                input.compositionChanged(false)   // フォーカスが外れた（キーボードを閉じた・別の画面へ出た）: 変換は確定される
            }
            .onDisappear { input.compositionChanged(false) }   // 画面から消えた
            .onChange(of: enabled) { _, on in if !on { input.compositionChanged(false) } }   // 押せなくなった（切れた）
            .onAppear { input.stopped = stopped }
            .onSubmit {
                if input.stopped { return }   // 上に物が出ている間は、送らず、フォーカスも入れ直さない
                input.submit()
                focus.wrappedValue = true
            }
            .onKeyPress(.tab, phases: .down) { press in
                guard ForwardedTab.accepts(press.modifiers) else { return .ignored }
                if input.stopped { return .handled }
                input.hardwareKeyOnce(usage: 43, characters: "\t", charactersIgnoringModifiers: "\t", mods: .ctrl)
                return .handled
            }
            .accessibilityIdentifier("screen.input")
            .disabled(!enabled)
            .frame(maxWidth: .infinity)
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

/// 入力欄の UITextField へ、追加のキーの文字を入れる口。iOS のキーボードで打った時と同じ道（insertText）を通すので、カーソル・選んだ範囲・取り消し（シェイク）は iOS が扱う
@MainActor final class TextFieldInput: InputField {
    private weak var field: UITextField?
    init(_ field: UITextField) { self.field = field }
    var editing: Bool { field?.isFirstResponder == true && field?.isEnabled == true }
    func insertAtCursor(_ s: String) {
        guard let field else { return }
        if field.markedTextRange != nil { field.unmarkText() }   // 変換の途中: 見えている文字で確定してから入れる（確定しないと、未確定の文字が置き換わって消える）
        field.insertText(s)
    }
    func show(_ text: String) {
        guard let field, field.text != text else { return }
        var keep: Int?   // 末尾に足しただけで、カーソルが途中にある時の、カーソルの位置（代入すると、末尾へ飛ぶ）
        if text.hasPrefix(field.text ?? ""), let cursor = field.selectedTextRange?.end, field.compare(cursor, to: field.endOfDocument) == .orderedAscending {
            keep = field.offset(from: field.beginningOfDocument, to: cursor)
        }
        field.text = text
        if let keep, let cursor = field.position(from: field.beginningOfDocument, offset: keep) {
            field.selectedTextRange = field.textRange(from: cursor, to: cursor)
        }
    }
}

/// 入力欄の横のキーの幅。文字の大きさに合わせて広げる（決まった幅のままだと、大きな文字で名前が欠ける）
private struct SideKey<Key: View>: View {
    @ScaledMetric(relativeTo: .callout) private var width = 52.0
    @ViewBuilder let key: () -> Key
    var body: some View { key().frame(width: width) }
}

/// 入力欄から PC へ送るのは、Ctrl だけを付けた Tab（Shift・Option・⌘ が付いた物は送らない。Caps Lock は見ない）
enum ForwardedTab {
    static func accepts(_ modifiers: EventModifiers) -> Bool {
        modifiers.intersection([.control, .shift, .option, .command]) == .control
    }
}
