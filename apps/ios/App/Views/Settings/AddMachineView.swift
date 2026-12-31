import SwiftUI
import UIKit
import IkesuCore
import IkesuFeatures

/// 「PC を追加」のページ（PC の一覧のシートの、次の段）。QR での登録と、QR を読めない時の入口（ManualAddView）。値を出して、操作をモデルへ渡すだけ。
/// 登録の段階は、モデルの状態から計算した1つの値（Stage）で決まり、このページの中身を入れ替える（alert・シートは使わない）。登録の途中は、前の段へ戻れない（取り消しは「やめる」だけ）
struct AddMachineView: View {
    let settings: SettingsModel
    let pairing: PairingModel
    let qrPreview: (any QRPreviewProviding)?   // カメラの画面を持つ読み取り（本物だけ。差し込み口・「使えない」実装のときは nil）
    let clock: any Clock<Duration>             // 照合の肯定を押せるようになるまでの時間を測る時計
    let onManual: () -> Void                   // 「接続情報を貼って追加」を押した時（次の段を出すのは MachineSheetPages）
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @AccessibilityFocusState private var reasonFocused: Bool   // 失敗して戻った時の理由（読み上げの焦点）
    /// 最後に理由へ送った理由の番号。同じ番号は、ページの出し直し（次の段から戻る）では送らない
    @State private var revealedNumber: Int?
    /// 中身が描かれているか。描かれる前に来た理由は、描かれてから送る（描かれる前の送りは、行がまだ無く効かない）
    @State private var formShown = false
    @State private var revealDeferred = false

    /// 登録の段階（計画 2.6）。PC の追加（QR）が優先し、貼り付けの照合は、その次
    enum Stage: Equatable {
        case form
        case scanning
        case confirmQR(name: String, fingerprint: String)
        case progress
        case confirmPaste(name: String, fingerprint: String)   // 出すのは ManualAddView
    }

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
        // 前面へ戻ると描き直し、鍵を読み直す（設定アプリで Face ID を登録して戻った時のため）
        let _ = scenePhase
        Group {
            switch Self.stage(step: pairing.step, paste: settings.paste) {
            case .form, .confirmPaste:
                formContent
            case .scanning:
                QRScannerSheet(controller: qrPreview?.previewController)
                    .navigationTitle("QR を読み取る")
                    .toolbar { CancelItem(title: "やめる", id: "pairing.cancel") { pairing.cancel() } }
            case .confirmQR(let name, let fingerprint):
                PairingCheck(title: "この PC を登録しますか？", name: name, fingerprint: fingerprint,
                             note: "PC の端末に出ている名前と指紋が同じか確かめてください。",
                             confirmTitle: "登録する", confirmID: "pairing.confirm", onConfirm: { pairing.confirmPC() },
                             clock: clock)
                    .navigationTitle("")
                    .toolbar { CancelItem(title: "やめる", id: "pairing.cancel") { pairing.cancel() } }
            case .progress:
                PairingView(pairing: pairing)
                    .navigationTitle("PC と登録")
                    .toolbar { CancelItem(title: "やめる", id: "pairing.cancel") { pairing.cancel() } }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(pairing.inProgress)   // 登録の途中は、一覧へ戻らない（端からの払いも効かない）
    }

    private var formContent: some View {
        ScrollViewReader { proxy in
            Form {
                // 鍵を作れない間は、QR も貼り付けも始められない。理由と「もう一度」を一番上に出す
                if case .failed = settings.deviceKey {
                    Section { DeviceKeyView(settings: settings, key: settings.deviceKey) }
                }
                Section {
                    step(1, "中継の設定が済んだ PC のターミナルで、次を実行します。")
                    Text(PairingCopy.command)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .background(TestMark(id: "mark.settings.pairCommand", text: PairingCopy.command))
                    step(2, "出た QR を、この端末で読みます。")
                    Button {
                        pairing.begin()
                    } label: {
                        Label("QR で PC を追加", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(Color.onAccent)
                    .disabled(!pairing.canBegin)
                    .accessibilityIdentifier("settings.scanQR")
                    .background(TestMark(id: "mark.settings.scanQR"))
                    pairingStatus
                        .id("pairing.status")
                    step(3, "PC の名前と鍵の指紋を確かめてから、この端末に出る6桁を PC に打ちます。")
                } footer: {
                    Text("QR の期限は5分です。「自宅Mac」の所は、この PC に付けたい名前にします。")
                }
                .listRowSeparator(.hidden)
                Section("QR を読めない時") {
                    NextPageRow(title: "接続情報を貼って追加", action: onManual)
                        .disabled(pairing.inProgress)   // 読み取りの準備中は開かない（準備が済むと、登録の画面に替わるため）
                        .accessibilityIdentifier("settings.manualLink")
                        .background(TestMark(id: "mark.settings.manualLink"))
                }
            }
            // 理由が出た回（番号が変わった時）だけ、理由まで送る。次の段から戻った時は、番号が同じなので送らない
            .onChange(of: pairing.reasonNumber, initial: true) { _, number in
                guard revealedNumber != number else { return }
                revealedNumber = number
                if formShown { revealReason(proxy) } else { revealDeferred = true }
            }
            .onAppear {
                formShown = true
                guard revealDeferred else { return }
                revealDeferred = false
                revealReason(proxy)
            }
            .onDisappear { formShown = false }
        }
        .navigationTitle("PC を追加")
        .background(TestMark(id: "mark.settings.addMachine"))
    }

    /// 番号つきの手順の1行。番号と文は、1つの読み上げにまとめる
    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number).").monospacedDigit().foregroundStyle(.secondary)
            Text(text)
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    /// 理由（失敗・許可の案内）が出ている時は、その行の真ん中まで送り、読み上げの焦点も移す。出ていなければ何もしない
    private func revealReason(_ proxy: ScrollViewProxy) {
        switch pairing.step {
        case .failed, .unavailable, .cameraDenied:
            Task { @MainActor in
                proxy.scrollTo("pairing.status", anchor: .center)
                reasonFocused = true
            }
        default:
            break
        }
    }

    /// 読めなかった・断られた理由（QR の側）と、カメラが許可されていないときの案内
    @ViewBuilder private var pairingStatus: some View {
        switch pairing.step {
        case .failed(let text), .unavailable(let text):
            Text(text).foregroundStyle(Color.danger).accessibilityIdentifier("pairing.error")
                .background(TestMark(id: "mark.pairing.error", text: text))
                .accessibilityFocused($reasonFocused)
        case .cameraDenied:
            Text("カメラが許可されていません。設定アプリで、ikesu のカメラを許可してください。")
                .foregroundStyle(Color.danger)
                .background(TestMark(id: "mark.pairing.error", text: "カメラが許可されていません。設定アプリで、ikesu のカメラを許可してください。"))
                .accessibilityFocused($reasonFocused)
            Button("設定アプリを開く") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
        default:
            EmptyView()
        }
    }
}

/// 帯の左の取り消し（1つだけ）
struct CancelItem: ToolbarContent {
    let title: String
    let id: String
    let action: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(title, role: .cancel, action: action)
                .frame(minHeight: 44)   // 取り消しの当たりを 44 以上にする（測ると、標準の帯の部品は高さ 36）
                .contentShape(.rect)
                .accessibilityIdentifier(id)
                .background(TestMark(id: "mark." + id))
        }
    }
}
