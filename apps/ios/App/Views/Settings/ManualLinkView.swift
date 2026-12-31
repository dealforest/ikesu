import SwiftUI
import IkesuFeatures

/// 接続情報を貼って PC を追加する欄。欄の文字は、モデル（linkText）が持つ。断られた理由は、ここに出す
struct ManualLinkView: View {
    let settings: SettingsModel
    let pairing: PairingModel
    var focus: FocusState<Bool>.Binding

    var body: some View {
        Text("接続情報").font(.footnote).foregroundStyle(.secondary)
        TextField("接続情報（{\"v\":1,\"kind\":\"ikesu-link\",…}）を貼る",
                  text: Bindable(settings).linkText, axis: .vertical)
            .lineLimit(1...4)
            .focused(focus)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityIdentifier("settings.linkInput")
        Button("接続情報で PC を追加") { settings.pasted(settings.linkText) }
            .disabled(pairing.inProgress)   // 準備を待っている間は、押せない
            .accessibilityIdentifier("settings.addLink")
        if case .invalid(let text) = settings.paste {
            Text(text)
                .foregroundStyle(Color.danger)
                .accessibilityIdentifier("settings.linkError")
        }
    }
}
