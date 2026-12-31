import SwiftUI
import IkesuCore
import IkesuFeatures
/// **ikesu のメニューとダイアログの中身**（出すのは ScreenView の、ただ1つの短いシート）。native.menu があれば一覧（List。区切りの行で組に分ける。**絞り込みは、この部品の @State の文字で menu.filtered(_:) を呼ぶ**。モデルは文字を持たない）。
/// native.dialog があれば題・文・入力欄・ボタン（**文と入力欄は ScrollView に入れ、ボタンはその外に置く**: 長い文でも、送らずにボタンを押せる）。
/// **行とボタンは、描く時に native.shownID を読み、押された時にその値を choose・confirm・cancel の shown に渡す**（押された時に読み直さない）。入力欄・絞り込みの文字は、この部品の @State（ScreenView が .id(native.shownID) を付けるので、回が替わると作り直される）
struct NativeSheet: View {
    let native: NativeUiModel
    var body: some View {
        let shown = native.shownID
        if let menu = native.menu {
            NativeMenuBody(native: native, menu: menu, shown: shown)
        } else if let dialog = native.dialog {
            VStack(alignment: .leading, spacing: 12) {
                NativeDialogBody(native: native, dialog: dialog, shown: shown)
            }
            .padding()
        }
    }
}

/// メニューの中身（PC の一覧と同じ形: 題は帯の中央・閉じるは左上・中は区切りごとの表）。絞り込みの文字は、ここの @State だけが持つ
private struct NativeMenuBody: View {
    let native: NativeUiModel
    let menu: NativeMenu
    let shown: Int?
    @State private var query = ""

    var body: some View {
        let groups = Self.groups(menu.filterable ? menu.filtered(query) : menu.items)
        NavigationStack {
            List {
                if menu.filterable {
                    Section {
                        TextField("絞り込み", text: $query)
                    } header: {
                        source
                    }
                }
                ForEach(Array(groups.enumerated()), id: \.element.first?.index) { order, group in
                    Section {
                        ForEach(group, id: \.index) { row($0) }
                    } header: {
                        if order == 0 && !menu.filterable { source }
                    }
                }
            }
            .listSectionSpacing(.compact)
            .contentMargins(.top, 8, for: .scrollContent)
            .dismissesKeyboardOnScroll()
            .navigationTitle(menu.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { if let shown { native.cancel(shown: shown) } }
                        .accessibilityLabel("閉じる")
                        .accessibilityIdentifier("nativeMenu.close")
                }
            }
        }
        .background { if let shown { TestMark(id: "mark.native.\(shown)", text: menu.title) } }
        .background(TestMark(id: "mark.native.kind.menu"))
    }

    /// どの PC のメニューか
    private var source: some View {
        Text(native.sourceLabel).textCase(nil).background(TestMark(id: "mark.native.source", text: native.sourceLabel))
    }

    /// 区切りの行で、行を組に分ける（区切りだけの組は作らない）。行の番号（index）は、PC から届いた一覧のまま
    static func groups(_ items: [NativeMenuItem]) -> [[NativeMenuItem]] {
        items.split(whereSeparator: \.separator).map(Array.init)
    }

    private func row(_ item: NativeMenuItem) -> some View {
        Button {
            if let shown { native.choose(item, shown: shown) }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.label)
                    .foregroundStyle(item.disabled ? Color.secondary : Color.primary)
                let second = [item.detail, item.status].filter { !$0.isEmpty }.joined(separator: "  ")
                if !second.isEmpty {
                    Text(second)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .disabled(item.disabled)
        .accessibilityIdentifier("nativeMenu.item.\(item.index)")
        .background(TestMark(id: "mark.native.item.\(item.index)", text: item.label))
    }
}

/// ダイアログの中身。入力欄の文字は、ここの @State だけが持つ（初めの値は dialog.input）
private struct NativeDialogBody: View {
    let native: NativeUiModel
    let dialog: NativeDialog
    let shown: Int?
    @State private var text: String

    init(native: NativeUiModel, dialog: NativeDialog, shown: Int?) {
        self.native = native
        self.dialog = dialog
        self.shown = shown
        _text = State(initialValue: dialog.input ?? "")
    }

    var body: some View {
        Text(dialog.title)
            .font(.headline)
            .background { if let shown { TestMark(id: "mark.native.\(shown)") } }
            .background(TestMark(id: "mark.native.kind.dialog"))
        Text(native.sourceLabel)
            .font(.caption)
            .foregroundStyle(.secondary)
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if !dialog.message.isEmpty {
                    Text(dialog.message)
                }
                if dialog.input != nil {
                    TextField("", text: $text)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("nativeDialog.input")
                }
            }
        }
        .dismissesKeyboardOnScroll()
        if !dialog.noButtons {
            HStack {
                if !dialog.continueOnly {
                    Button {
                        if let shown { native.cancel(shown: shown) }
                    } label: {
                        Text(dialog.cancelLabel).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("nativeDialog.cancel")
                }
                if let label = dialog.confirmLabel {
                    Button {
                        if let shown { native.confirm(text: dialog.input == nil ? nil : text, shown: shown) }
                    } label: {
                        Text(label).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("nativeDialog.ok")
                }
            }
        }
    }
}
