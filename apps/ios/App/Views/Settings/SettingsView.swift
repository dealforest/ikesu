import SwiftUI
import UIKit
import IkesuCore
import IkesuFeatures

/// 設定の画面。PC の一覧・この端末の鍵・PC の追加（貼り付け・QR）。値を出して、操作をモデルへ渡すだけ。
/// 登録の段階は、モデルの状態から計算した1つの値（Stage）で決まり、根の中身を入れ替える（alert・シートは使わない）
struct SettingsView: View {
    let settings: SettingsModel
    let pairing: PairingModel
    let qrPreview: (any QRPreviewProviding)?   // カメラの画面を持つ読み取り（本物だけ。差し込み口・「使えない」実装のときは nil）
    let clock: any Clock<Duration>             // 照合の肯定を押せるようになるまでの時間を測る時計
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @FocusState private var linkFocused: Bool   // 接続情報の欄
    @AccessibilityFocusState private var reasonFocused: Bool   // 失敗して一覧へ戻った時の理由（読み上げの焦点）
    /// 最後に理由へ送った理由の番号。同じ番号は、一覧の出し直し（表から戻る・貼り付けから戻る）では送らない
    @State private var revealedNumber: Int?
    /// 一覧が描かれているか。描かれる前に来た理由は、描かれてから送る（描かれる前の送りは、一覧の行がまだ無く効かない）
    @State private var formShown = false
    @State private var revealDeferred = false
    /// 次の段（キーの使い方）を出しているか。登録が始まると閉じる（根の登録の画面を隠さないため）
    @State private var keyGuideShown = false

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
            // 次の段（キーの使い方）は、根の中身（段階で替わる）の外に付ける。登録が始まって根が替わっても、次の段の印は残り、登録が始まると閉じる
            Group {
                switch stage {
                case .form:
                    formContent
                case .scanning:
                    QRScannerSheet(controller: qrPreview?.previewController)
                        .navigationTitle("QR を読み取る")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { cancelItem("やめる", id: "pairing.cancel") { pairing.cancel() } }
                case .confirmQR(let name, let fingerprint):
                    PairingCheck(title: "この PC を登録しますか？", name: name, fingerprint: fingerprint,
                                 note: "PC の端末に出ている名前と指紋が同じか確かめてください。",
                                 confirmTitle: "登録する", confirmID: "pairing.confirm", onConfirm: { pairing.confirmPC() },
                                 clock: clock)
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
                                 confirmTitle: "追加する", confirmID: "pairing.confirm", onConfirm: { settings.confirmPasted() },
                                 clock: clock)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { cancelItem("いいえ", id: "pairing.pasteCancel") { settings.cancelPasted() } }
                }
            }
            .navigationDestination(isPresented: .presented({ keyGuideShown }, closed: { keyGuideShown = false })) {
                KeyGuideView()
            }
        }
        .onChange(of: pairing.inProgress) { _, on in if on { keyGuideShown = false } }   // 登録が始まったら、次の段は閉じる（根の登録の画面を隠さない）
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
        return ScrollViewReader { proxy in
        Form {
            if let error = settings.error {
                Section { Text(error).foregroundStyle(Color.danger) }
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
                    .id("pairing.status")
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
            Section("操作") {   // 端末の文字の大きさ → キーの使い方（次の段）。大きさは設定の中で変え、端末へは閉じた時に当てる
                Text("端末の文字の大きさ")
                HStack {
                    Button { settings.stepFont(by: -1) } label: { Text("−").borderedTouchLabel() }
                        .buttonStyle(.bordered)
                        .disabled(settings.terminalFontSize <= TerminalGeometry.minFont)   // 7 のときは押せない（読み上げでも無効と分かる）
                        .accessibilityLabel("文字を小さく")
                        .accessibilityIdentifier("settings.fontSmaller")
                    Text(String(format: "%g pt", settings.terminalFontSize))
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(String(format: "%gポイント", settings.terminalFontSize))
                        .background(TestMark(id: "mark.settings.fontValue", text: String(format: "%g pt", settings.terminalFontSize)))
                    Button { settings.stepFont(by: 1) } label: { Text("＋").borderedTouchLabel() }
                        .buttonStyle(.bordered)
                        .disabled(settings.terminalFontSize >= TerminalGeometry.maxFont)   // 28 のときは押せない
                        .accessibilityLabel("文字を大きく")
                        .accessibilityIdentifier("settings.fontLarger")
                }
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }   // 区切り線の頭を、行の左にそろえる
                Button { settings.resetFont() } label: { Text("標準に戻す").borderedTouchLabel() }
                    .buttonStyle(.bordered)
                    .disabled(settings.terminalFontSize == 13)   // 既定のときは、押しても変わらない
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                    .accessibilityIdentifier("settings.fontReset")
                Text("$ ls -la  見本")
                    .accessibilityHidden(true)
                    .font(.system(size: settings.terminalFontSize, design: .monospaced))
                    .background(TestMark(id: "mark.settings.fontSample", text: String(format: "%g", settings.terminalFontSize)))
                // 次の段は、状態で出し入れする（段階が替わる時に閉じるため）。行の形は NavigationLink と同じ（次の段へ進む印）
                Button { keyGuideShown = true } label: {
                    HStack {
                        Text("キーの使い方")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .background(TestMark(id: "mark.settings.keyGuideLink"))
                }
                .foregroundStyle(.primary)
                .disabled(pairing.inProgress)   // 登録の準備中は開かない（準備が終わった時に閉じる通知が出ないため）
                .accessibilityHint("キーの操作一覧を開きます")
                .accessibilityIdentifier("settings.keyGuideLink")
            }
            Section {
                Toggle("確かめてから送る", isOn: Binding(
                    get: { settings.voiceConfirmFirst },
                    set: { settings.setVoiceConfirmFirst($0) }))
                    .accessibilityIdentifier("settings.voiceConfirm")
                    .background(TestMark(id: "mark.settings.voiceConfirm"))
            } header: {
                Text("声の入力")
            } footer: {
                Text("入にすると、話した文字を入力欄の末尾に足します。確かめてから「送信」で送ります。")
            }
            Section("鍵の管理") {
                Button("鍵を作り直す", role: .destructive) { settings.askRegenerate() }
                    .disabled(pairing.inProgress)   // 登録の確認やカメラの画面と、重ねて出さない
                    .accessibilityIdentifier("settings.regenerateKey")
            }
        }
        .scrollDismissesKeyboard(.interactively)
        // 理由が出た回（番号が変わった時）だけ、理由まで送る。一覧で失敗した時も、戻って失敗した時も同じ。表から戻った時や貼り付けから戻った時は、番号が同じなので送らない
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

    /// 帯の左の取り消し（1つだけ）
    private func cancelItem(_ title: String, id: String, action: @escaping () -> Void) -> some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(title, role: .cancel, action: action)
                .frame(minHeight: 44)   // 取り消しの当たりを 44 以上にする（測ると、標準の帯の部品は高さ 36）
                .contentShape(.rect)
                .accessibilityIdentifier(id)
                .background(TestMark(id: "mark." + id))
        }
    }

    // MARK: 登録の途中の表示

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

    private var isConfirmingPaste: Bool {
        if case .confirm = settings.paste { return true }
        return false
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
                .foregroundStyle(Color.danger)
                .accessibilityIdentifier("settings.keyError")
            Button("もう一度") { settings.retryKey() }
        }
    }
}
