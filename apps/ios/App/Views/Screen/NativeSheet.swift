import SwiftUI
import IkesuCore
import IkesuFeatures
/// **ikesu のメニューとダイアログの中身**（出すのは ScreenView の、ただ1つの短いシート）。native.menu があれば一覧（ScrollView と VStack。List は使わない。**絞り込みは、この部品の @State の文字で menu.filtered(_:) を呼ぶ**。モデルは文字を持たない）。
/// native.dialog があれば題・文・入力欄・ボタン（**文と入力欄は ScrollView に入れ、ボタンはその外に置く**: 長い文でも、送らずにボタンを押せる）。
/// **行とボタンは、描く時に native.shownID を読み、押された時にその値を choose・confirm・cancel の shown に渡す**（押された時に読み直さない）。入力欄・絞り込みの文字は、この部品の @State（ScreenView が .id(native.shownID) を付けるので、回が替わると作り直される）
struct NativeSheet: View {
    let native: NativeUiModel
    var body: some View {
        let shown = native.shownID
        VStack(alignment: .leading, spacing: 12) {
            if let menu = native.menu {
                NativeMenuBody(native: native, menu: menu, shown: shown)
            } else if let dialog = native.dialog {
                NativeDialogBody(native: native, dialog: dialog, shown: shown)
            }
        }
        .padding()
    }
}

/// 一覧（メニュー）の中身。絞り込みの文字は、ここの @State だけが持つ
private struct NativeMenuBody: View {
    let native: NativeUiModel
    let menu: NativeMenu
    let shown: Int?
    @State private var query = ""

    var body: some View {
        Text(menu.title)
            .font(.headline)
            .background { if let shown { TestMark(id: "mark.native.\(shown)") } }
            .background(TestMark(id: "mark.native.kind.menu"))
        Text(native.sourceLabel)
            .font(.caption)
            .foregroundStyle(.secondary)
        if menu.filterable {
            TextField("絞り込み", text: $query)
                .textFieldStyle(.roundedBorder)
        }
        let rows = menu.filterable ? menu.filtered(query) : menu.items
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows, id: \.index) { item in
                    row(item)
                }
            }
        }
        .dismissesKeyboardOnScroll()
        Button {
            if let shown { native.cancel(shown: shown) }
        } label: {
            Text("閉じる").frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("nativeMenu.close")
    }

    @ViewBuilder private func row(_ item: NativeMenuItem) -> some View {
        if item.separator {
            // 線だけだと高さが 1pt も無く、押した指が隣の項目に当たって選ばれる。線の上下も、押しても何も起きない場所にする
            Divider()
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .onTapGesture {}
                .accessibilityIdentifier("nativeMenu.item.\(item.index)")
        } else {
            Button {
                if let shown { native.choose(item, shown: shown) }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.label)
                    let second = [item.detail, item.status].filter { !$0.isEmpty }.joined(separator: "  ")
                    if !second.isEmpty {
                        Text(second)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
            }
            .disabled(item.disabled)
            .accessibilityIdentifier("nativeMenu.item.\(item.index)")
        }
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
