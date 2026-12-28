import SwiftUI
import UIKit
import IkesuFeatures

/// 設定の画面。PC の一覧・この端末の鍵・PC の追加（貼り付け・QR）。値を出して、操作をモデルへ渡すだけ。
/// 登録の段階は、モデルの状態から計算した1つの値（Stage）で決まり、根の中身を入れ替える（alert・シートは使わない）
struct SettingsView: View {
    let settings: SettingsModel
    let pairing: PairingModel
    let qrPreview: (any QRPreviewProviding)?   // カメラの画面を持つ読み取り（本物だけ。差し込み口・「使えない」実装のときは nil）
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @FocusState private var linkFocused: Bool   // 接続情報の欄

    /// 登録の段階（計画 2.6）。PC の追加（QR）が優先し、貼り付けの照合は、その次
    enum Stage: Equatable {
        case form
        case scanning
        case confirmQR(name: String, fingerprint: String)
        case progress
        case confirmPaste(name: String, fingerprint: String)
    }

    var stage: Stage { Self.stage(step: pairing.step, paste: settings.paste) }

    /// 段階の計算（モデルの状態だけで決まる。試験は、表の行をそのまま渡して見る）
    static func stage(step: PairingModel.Step, paste: SettingsModel.PasteResult) -> Stage {
        switch step {
        case .scanning: return .scanning
        case .confirmPC(let name, let fingerprint): return .confirmQR(name: name, fingerprint: fingerprint)
        case .connecting, .confirmSAS: return .progress
        case .idle, .unavailable, .cameraDenied, .done, .failed:
            if case .confirm(let machine, let fingerprint) = paste {
                return .confirmPaste(name: machine.name, fingerprint: fingerprint)
            }
            return .form
        }
    }

    var body: some View {
        // 前面へ戻ると描き直し、鍵の1行を読み直す（設定アプリで Face ID を登録して戻った時のため）
        let _ = scenePhase
        NavigationStack {
            switch stage {
            case .form:
                formContent
            case .scanning:
                VStack(spacing: 0) { QRScannerSheet(controller: qrPreview?.previewController) }
                    .navigationTitle("QR を読み取る")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { cancelItem("やめる", id: "pairing.cancel") { pairing.cancel() } }
            case .confirmQR(let name, let fingerprint):
                PairingCheck(title: "この PC を登録しますか？", name: name, fingerprint: fingerprint,
                             note: "PC の端末に出ている名前と指紋が同じか確かめてください。",
                             confirmTitle: "登録する", confirmID: "pairing.confirm", onConfirm: { pairing.confirmPC() })
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { cancelItem("やめる", id: "pairing.cancel") { pairing.cancel() } }
            case .progress:
                PairingView(pairing: pairing)
                    .navigationTitle("PC と登録")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { cancelItem("やめる", id: "pairing.cancel") { pairing.cancel() } }
            case .confirmPaste(let name, let fingerprint):
                PairingCheck(title: "\(name) を追加しますか？", name: name, fingerprint: fingerprint,
                             note: "PC 側に出た指紋と同じか確かめてください。",
                             confirmTitle: "追加する", confirmID: "pairing.confirm", onConfirm: { settings.confirmPasted() })
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { cancelItem("いいえ", id: "pairing.pasteCancel") { settings.cancelPasted() } }
            }
        }
        // 登録の途中（PC の確認・6桁・貼り付けの照合）は、払っても閉じない
        .interactiveDismissDisabled(pairing.inProgress || isConfirmingPaste)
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
    }

    /// 設定の一覧（登録の段階が「form」の時）
    private var formContent: some View {
        let key = settings.deviceKey
        return Form {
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
                ManualLinkView(settings: settings, pairing: pairing, focus: $linkFocused)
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

    /// 帯の左の取り消し（1つだけ）
    private func cancelItem(_ title: String, id: String, action: @escaping () -> Void) -> some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(title, role: .cancel, action: action)
                .accessibilityIdentifier(id)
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

    private var isConfirmingPaste: Bool {
        if case .confirm = settings.paste { return true }
        return false
    }
}

/// 照合の面（QR と貼り付けで共通）。題・PC の名前・鍵の指紋（等幅・全文・選べる・.primary）・文・肯定の1つ。取り消しは、呼ぶ側が帯の左に置く
struct PairingCheck: View {
    let title: String
    let name: String
    let fingerprint: String
    let note: String
    let confirmTitle: String
    let confirmID: String
    let onConfirm: () -> Void
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                VStack(alignment: .leading, spacing: 4) {
                    Text("PC の名前").font(.footnote).foregroundStyle(.secondary)
                    Text(name).font(.body)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("鍵の指紋").font(.footnote).foregroundStyle(.secondary)
                    Text(fingerprint)
                        .font(.body.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(note).font(.footnote).foregroundStyle(.secondary)
                Button(action: onConfirm) {
                    Text(confirmTitle)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(Color.onAccent)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier(confirmID)
                .background(TestMark(id: "mark.pairing.check.confirm"))
            }
            .padding()
        }
        .onAppear { titleFocused = true }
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
