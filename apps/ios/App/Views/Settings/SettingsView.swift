import SwiftUI
import UIKit
import IkesuFeatures

/// 設定の画面。PC の一覧・この端末の鍵・PC の追加（貼り付け・QR）。値を出して、操作をモデルへ渡すだけ
struct SettingsView: View {
    let settings: SettingsModel
    let pairing: PairingModel
    let qrPreview: (any QRPreviewProviding)?   // カメラの画面を持つ読み取り（本物だけ。差し込み口・「使えない」実装のときは nil）
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @FocusState private var linkFocused: Bool   // 接続情報の欄

    var body: some View {
        // 前面へ戻ると描き直し、鍵の1行を読み直す（設定アプリで Face ID を登録して戻った時のため）
        let _ = scenePhase
        let key = settings.deviceKey
        NavigationStack {
            Form {
                if let error = settings.error {
                    Section { Text(error).foregroundStyle(.red) }
                }
                Section("PC") {
                    MachineListView(settings: settings)
                }
                Section("PC を追加") {
                    Text("中継の設定が済んだ PC のターミナルで次を実行し、出た QR を読んでください。")
                        .font(.footnote)
                    Text("ikesu bridge android pair --name 自宅Mac")
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .background(TestMark(id: "mark.settings.pairCommand", text: "ikesu bridge android pair --name 自宅Mac"))
                    Text("「自宅Mac」の所は、この PC に付けたい名前にします。QR の期限は5分です。読んだ後、PC の名前と鍵の指紋を確かめてから、この端末に出る6桁を PC に打ちます。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("QR で PC を追加") {
                        linkFocused = false   // キーボードを閉じる。残すと、下に出る断った理由が、その裏に隠れる
                        pairing.begin()
                    }
                        .disabled(!pairing.canBegin)
                        .accessibilityIdentifier("settings.scanQR")
                    pairingStatus
                }
                Section {
                    Text("外出中など QR を読めないときは、下の「この端末の鍵」の1行を PC の持ち主へ送り、返ってきた接続情報を貼ってください。秘密鍵はこの端末から出ません。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    DeviceKeyView(settings: settings, key: key)
                    ManualLinkView(settings: settings, focus: $linkFocused)
                } header: {
                    Text("QR を読めない時")
                }
                Section("鍵の管理") {
                    Button("鍵を作り直す", role: .destructive) { settings.askRegenerate() }
                        .disabled(pairing.inProgress)   // 登録の確認やカメラの画面と、重ねて出さない
                        .accessibilityIdentifier("settings.regenerateKey")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }   // システムの × の印。読み上げの名前は日本語に
                        .disabled(pairing.inProgress)   // 登録の途中は閉じない（下へ払うのも同じ）
                        .accessibilityLabel("閉じる")
                        .accessibilityIdentifier("settings.close")
                }
            }
        }
        .interactiveDismissDisabled(pairing.inProgress)
        .onDisappear { settings.cancelRegenerate() }   // 閉じた後に、確認の印を残さない（次に開いた時に出てしまう）
        .alert(settings.removal?.title ?? "", isPresented: .presented({ settings.removal != nil }, closed: { settings.cancelRemove() })) {
            Button("外す", role: .destructive) { settings.confirmRemove() }
            Button("やめる", role: .cancel) { settings.cancelRemove() }
        } message: {
            Text(settings.removal?.message ?? "")
        }
        .alert("この端末の鍵を作り直しますか？", isPresented: .presented({ settings.confirmsRegenerate }, closed: { settings.cancelRegenerate() })) {
            Button("作り直す", role: .destructive) { settings.confirmRegenerate() }
            Button("やめる", role: .cancel) { settings.cancelRegenerate() }
        } message: {
            Text("すべての PC で登録し直すまで、この端末から操作できなくなります。書きかけの回答も消えます。元には戻せません。")
        }
        .alert(pasteTitle, isPresented: .presented({ isConfirmingPaste }, closed: { settings.cancelPasted() })) {
            Button("追加する") { settings.confirmPasted() }
                .accessibilityIdentifier("pairing.confirm")
            Button("いいえ", role: .cancel) { settings.cancelPasted() }
        } message: {
            Text(pasteMessage)
        }
        .alert(pairingTitle, isPresented: .presented({ isConfirmingPC }, closed: { pairing.cancel() })) {
            Button("登録する") { pairing.confirmPC() }
                .accessibilityIdentifier("pairing.confirm")
            Button("やめる", role: .cancel) { pairing.cancel() }
        } message: {
            Text(pairingMessage)
        }
        .sheet(isPresented: .presented({ isScanning }, closed: { pairing.cancel() })) {
            VStack(spacing: 16) {
                QRScannerSheet(controller: qrPreview?.previewController)
                Button("やめる") { pairing.cancel() }
                    .padding(.bottom)
            }
            .interactiveDismissDisabled(true)
        }
        .sheet(isPresented: .presented({ isInProgressSheet }, closed: { pairing.cancel() })) {
            PairingView(pairing: pairing)
                .interactiveDismissDisabled(true)
        }
    }

    // MARK: 登録の途中の表示

    /// 読めなかった・断られた理由（QR の側）と、カメラが許可されていないときの案内
    @ViewBuilder private var pairingStatus: some View {
        switch pairing.step {
        case .failed(let text), .unavailable(let text):
            Text(text).foregroundStyle(.red).accessibilityIdentifier("pairing.error")
        case .cameraDenied:
            Text("カメラが許可されていません。設定アプリで、ikesu のカメラを許可してください。")
                .foregroundStyle(.red)
            Button("設定アプリを開く") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
        default:
            EmptyView()
        }
    }

    // MARK: alert・sheet の出し入れ（閉じた知らせは、モデルの片付けの入口へ渡す）

    private var isConfirmingPaste: Bool {
        if case .confirm = settings.paste { return true }
        return false
    }

    private var pasteTitle: String {
        if case .confirm(let machine, _) = settings.paste { return "\(machine.name) を追加しますか？" }
        return ""
    }

    private var pasteMessage: String {
        if case .confirm(_, let fingerprint) = settings.paste {
            return "PC の鍵の指紋: \(fingerprint)\nPC 側に出た指紋と同じか確かめてください。"
        }
        return ""
    }

    private var isConfirmingPC: Bool {
        if case .confirmPC = pairing.step { return true }
        return false
    }

    private var pairingTitle: String { "この PC を登録しますか？" }

    private var pairingMessage: String {
        if case .confirmPC(let name, let fingerprint) = pairing.step {
            return "PC の名前: \(name)\n鍵の指紋: \(fingerprint)\n\nPC の端末に出ている名前と指紋が同じか確かめてください。"
        }
        return ""
    }

    private var isScanning: Bool {
        if case .scanning = pairing.step { return true }
        return false
    }

    private var isInProgressSheet: Bool {
        switch pairing.step {
        case .connecting, .confirmSAS: return true
        default: return false
        }
    }

}

/// この端末の鍵の1行（コピー・共有）と指紋、失敗のときは文と「もう一度」。作り直すボタンは、コピーと押し間違えないように、別の節に置く（SettingsView）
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
                .foregroundStyle(.red)
                .accessibilityIdentifier("settings.keyError")
            Button("もう一度") { settings.retryKey() }
        }
    }
}
