import SwiftUI
import IkesuCore
import IkesuFeatures

/// 設定の画面。端末の文字の大きさ・キーの使い方・声の入力・鍵の管理。値を出して、操作をモデルへ渡すだけ。
/// PC の切り替え・追加・外す・並べ替えは、PC の一覧（MachineListSheet）だけが持つ
struct SettingsView: View {
    let settings: SettingsModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    /// 次の段（1つだけ出る）
    @State private var page: Page?

    private enum Page { case keyGuide, fingerprints }

    var body: some View {
        NavigationStack {
            formContent
                .navigationDestination(isPresented: .presented({ page == .keyGuide }, closed: { page = nil })) { KeyGuideView() }
                .navigationDestination(isPresented: .presented({ page == .fingerprints }, closed: { page = nil })) {
                    MachineFingerprintsView(settings: settings)
                }
        }
        .onDisappear { settings.cancelRegenerate() }   // 閉じた後に、確認の印を残さない（次に開いた時に出てしまう）
        .alert("この端末の鍵を作り直しますか？", isPresented: .presented({ settings.confirmsRegenerate }, closed: { settings.cancelRegenerate() })) {
            Button("作り直す", role: .destructive) { settings.confirmRegenerate() }
            Button("やめる", role: .cancel) { settings.cancelRegenerate() }
        } message: {
            Text("すべての PC で登録し直すまで、この端末から操作できなくなります。書きかけの回答も消えます。元には戻せません。")
        }
    }

    private var formContent: some View {
        Form {
            Section("操作") {   // 端末の文字の大きさ → キーの使い方（次の段）。大きさは設定の中で変え、端末へは閉じた時に当てる
                fontSizeRow
                fontSampleRow
                NextPageRow(title: "キーの使い方") { page = .keyGuide }
                    .accessibilityHint("キーの操作一覧を開きます")
                    .accessibilityIdentifier("settings.keyGuideLink")
                    .background(TestMark(id: "mark.settings.keyGuideLink"))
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
                // 作り直しに失敗したままの時（PC の画面の文が、ここへ案内する）
                if let text = settings.keyError {
                    DeviceKeyView(settings: settings, key: .failed(text))
                }
                NextPageRow(title: "登録した PC の指紋") { page = .fingerprints }
                    .accessibilityIdentifier("settings.fingerprintsLink")
                    .background(TestMark(id: "mark.settings.fingerprintsLink"))
                Button("鍵を作り直す", role: .destructive) { settings.askRegenerate() }
                    .accessibilityIdentifier("settings.regenerateKey")
            }
        }
        .navigationTitle("設定")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(role: .close) { dismiss() }   // システムの × の印。読み上げの名前は日本語に
                    .accessibilityLabel("閉じる")
                    .accessibilityIdentifier("settings.close")
            }
        }
    }

    /// 「端末の文字の大きさ　− 13 pt ＋」。特に大きい文字では、題の下に置く
    private var fontSizeRow: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Text("端末の文字の大きさ")
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                Button { settings.stepFont(by: -1) } label: { Text("−").borderedTouchLabel() }
                    .buttonStyle(.bordered)
                    .disabled(settings.terminalFontSize <= TerminalGeometry.minFont)   // 7 のときは押せない（読み上げでも無効と分かる）
                    .accessibilityLabel("文字を小さく")
                    .accessibilityIdentifier("settings.fontSmaller")
                Text(String(format: "%g pt", settings.terminalFontSize))
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(minWidth: 48)
                    .accessibilityLabel(String(format: "%gポイント", settings.terminalFontSize))
                    .background(TestMark(id: "mark.settings.fontValue", text: String(format: "%g pt", settings.terminalFontSize)))
                Button { settings.stepFont(by: 1) } label: { Text("＋").borderedTouchLabel() }
                    .buttonStyle(.bordered)
                    .disabled(settings.terminalFontSize >= TerminalGeometry.maxFont)   // 28 のときは押せない
                    .accessibilityLabel("文字を大きく")
                    .accessibilityIdentifier("settings.fontLarger")
            }
            .fixedSize()
        }
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }   // 区切り線の頭を、行の左にそろえる
    }

    /// 見本と「標準に戻す」。見本が大きくて横に並ばない時は、縦に積む
    private var fontSampleRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                fontSample
                Spacer(minLength: 0)
                fontReset
            }
            VStack(alignment: .leading, spacing: 8) {
                fontSample
                fontReset
            }
        }
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    private var fontSample: some View {
        Text("$ ls -la  見本")
            .accessibilityHidden(true)
            .font(.system(size: settings.terminalFontSize, design: .monospaced))
            .lineLimit(1)
            .background(TestMark(id: "mark.settings.fontSample", text: String(format: "%g", settings.terminalFontSize)))
    }

    private var fontReset: some View {
        Button { settings.resetFont() } label: { Text("標準に戻す").borderedTouchLabel() }
            .buttonStyle(.bordered)
            .disabled(settings.terminalFontSize == 13)   // 既定のときは、押しても変わらない
            .accessibilityIdentifier("settings.fontReset")
    }
}
