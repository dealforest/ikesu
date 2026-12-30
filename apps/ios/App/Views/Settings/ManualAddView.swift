import SwiftUI
import UIKit
import IkesuCore
import IkesuFeatures

/// 「接続情報を貼って追加」のページ（「PC を追加」の次の段。QR を読めない時）。この端末の鍵の1行を PC の持ち主へ送り、返ってきた接続情報を貼る。
/// 貼った後の照合は、このページの中身を入れ替えて出す。照合の間は、前の段へ戻れない（取り消しは「いいえ」だけ）
struct ManualAddView: View {
    let settings: SettingsModel
    let pairing: PairingModel
    let clock: any Clock<Duration>
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var linkFocused: Bool   // 接続情報の欄

    var body: some View {
        let _ = scenePhase   // 前面へ戻ると描き直し、鍵の1行を読み直す
        Group {
            if case .confirmPaste(let name, let fingerprint) = AddMachineView.stage(step: pairing.step, paste: settings.paste) {
                PairingCheck(title: "\(name) を追加しますか？", name: name, fingerprint: fingerprint,
                             note: "PC 側に出た指紋と同じか確かめてください。",
                             confirmTitle: "追加する", confirmID: "pairing.confirm", onConfirm: { settings.confirmPasted() },
                             clock: clock)
                    .navigationTitle("")
                    .navigationBarBackButtonHidden()
                    .toolbar { CancelItem(title: "いいえ", id: "pairing.pasteCancel") { settings.cancelPasted() } }
            } else {
                formContent
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private var formContent: some View {
        Form {
            if let error = settings.error {
                Section { Text(error).foregroundStyle(Color.danger).background(TestMark(id: "mark.settings.error", text: error)) }
            }
            Section("この端末の鍵") {
                Text("この1行を PC の持ち主へ送ります。秘密鍵はこの端末から出ません。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                DeviceKeyView(settings: settings, key: settings.deviceKey)
            }
            Section("返ってきた接続情報") {
                ManualLinkView(settings: settings, pairing: pairing, focus: $linkFocused)
            }
        }
        .dismissesKeyboardOnScroll()
        .navigationTitle("接続情報で追加")
    }
}

/// この端末の鍵の1行（コピー・共有）と指紋、失敗のときは文と「もう一度」
struct DeviceKeyView: View {
    let settings: SettingsModel
    let key: DeviceKey

    var body: some View {
        switch key {
        case .line(let line):
            Text(line)
                .font(.footnote.monospaced())
                .textSelection(.enabled)
                .accessibilityIdentifier("settings.deviceLine")
                .background(TestMark(id: "mark.settings.deviceLine"))
            Text(settings.deviceFingerprint() ?? "指紋を読めません")
                .font(.footnote.monospaced())
                .accessibilityIdentifier("settings.fingerprint")
            Text("PC は登録した鍵の指紋を出します。同じ指紋なら、途中で差し替えられていません。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ShareLink(item: line) { Text("共有") }
            Button("コピー") { UIPasteboard.general.string = line }
        case .failed(let text):
            Text(text)
                .foregroundStyle(Color.danger)
                .accessibilityIdentifier("settings.keyError")
                .background(TestMark(id: "mark.settings.keyError", text: text))
            Button("もう一度") { settings.retryKey() }
        }
    }
}
