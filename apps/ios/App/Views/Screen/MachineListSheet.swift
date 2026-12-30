import SwiftUI
import IkesuCore
import IkesuFeatures
/// PC 名の一覧（上の帯の PC 名を押すと出る。中身だけ。出すのは ScreenView の短いシート）。
/// screen.machineChoices を、上から順に並べる。行の文字（「（未接続）」を付けるか）と、今見ている PC かは、モデルが決める。押すと app.selectMachine(id:)。
/// 行の2段目に、つながり方（操作できる・顔と指紋で開く前・未接続）と判断待ちの件数を出す（読み上げには値として入れる。件数は、0件・未接続では出さない）。
/// 行の下に「PC を追加」（次の段 AddMachineView。段の出し入れは MachineSheetPages）。
/// 打ちかけの文字か、端末への声が残っている時に別の PC を押すと、替えずに、その行の下に確かめを出す（U10）。
/// 確かめの状態は、このシートの中だけ（閉じれば消える）。題の帯の右上に「設定」（歯車。台数に関係なく。0台でも。app.openSettings()）、左上に閉じる（app.setMachineListShown(false)）。
/// PC の行は、左へはじくと「外す」が出る（確認は removalAlert。設定と同じモデルの removal）。開いている間の保存の失敗だけ、一覧の上に出す。
/// 識別子: screen.machine.<name>・screen.machine.swipeDelete.<name>・screen.settings（題の帯の歯車）・screen.machines.close（題の帯）・screen.machines.confirm・screen.machines.cancel・screen.machines.add
struct MachineListSheet: View {
    let app: AppModel
    let screen: ScreenModel
    let settings: SettingsModel
    let input: InputLineModel
    let voice: VoiceModel
    let pairing: PairingModel
    let qrPreview: (any QRPreviewProviding)?   // 「PC を追加」のカメラの画面（本物だけ）
    let clock: any Clock<Duration>
    @State private var pending: Pending?
    /// 小さな一覧から開いて確かめが始まった時の、その PC の行（行を上へ送るため。普通に押した時は使わない）
    @State private var handoffTo: String?
    /// 行を押して確かめを出した回数（出すたびに、確かめの3行を窓の中へ送る合図）
    @State private var confirmShown = 0
    /// 読み上げの焦点の先: 確かめの文、または押した PC の行（「やめる」の後に戻る先）
    @AccessibilityFocusState private var focus: FocusTarget?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 確かめの状態。from = 押した時に見ていた PC、to = 押された行の PC、text = 押した時に見せていた文（替わったかを比べる）
    struct Pending: Equatable {
        let from: String?
        let to: String
        let text: String
    }

    enum FocusTarget: Hashable {
        case message
        case row(String)

        /// PC の行の焦点（id で作る。行を作る側と戻す側が、同じ作り方を使う）
        static func rowTarget(_ id: String) -> FocusTarget { .row(id) }
    }

    var body: some View {
        MachineSheetPages(app: app, settings: settings, pairing: pairing, qrPreview: qrPreview, clock: clock) {
            content
                .navigationTitle("PC")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) { app.setMachineListShown(false) }
                            .accessibilityIdentifier("screen.machines.close")
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            app.openSettings()
                        } label: {
                            Label("設定", systemImage: "gearshape")
                        }
                        .accessibilityIdentifier("screen.settings")
                        .background(TestMark(id: "mark.screen.machines.settings"))
                    }
                }
        }
        .background(TestMark(id: "mark.screen.machines"))
        .removalAlert(settings)
        // この一覧を開いてからの保存の失敗だけを出す（開く前に設定で出た文は、見せない）。閉じた時は、確認の印も残さない
        .onAppear {
            settings.clearError()
            startConfirmIfRequested()   // 小さな一覧から、確かめの要る PC を選んで来た時
        }
        .onDisappear { settings.cancelRemove() }
        // 確かめの材料が替わった時は、確かめを今の材料に合わせる（成り立たなければ消す。文だけ替わったら、見せている文を新しい物にする）
        .onChange(of: input.text) { _, _ in refreshConfirm() }
        .onChange(of: voiceOnScreen) { _, _ in refreshConfirm() }
        .onChange(of: app.screen.source) { _, _ in refreshConfirm() }
        // 行き先の PC が一覧から消えた時も、確かめを消す（同じ id の PC が戻っても、確かめは復活させない）
        .onChange(of: screen.machineChoices.map(\.id)) { _, _ in refreshConfirm() }
    }

    /// 確かめの材料が替わった時: 成り立たなければ消す。文だけが替わったら、見せている文に合わせる（読み上げの焦点も新しい文へ）
    private func refreshConfirm() {
        guard let p = pending else { return }
        guard confirmIsLive, let now = liveMessage else { pending = nil; return }
        if now != p.text {
            pending = Pending(from: p.from, to: p.to, text: now)
            focus = .message   // 行は作り直されないので、onAppear では移らない
        }
    }

    /// 中身（目印は、この外側に付ける）
    private var content: some View {
        ScrollViewReader { proxy in
            List {
                if let error = settings.error {
                    Section {
                        Text(error)
                            .foregroundStyle(Color.danger)
                            .background(TestMark(id: "mark.screen.machines.error", text: error))
                    }
                }
                if screen.machineChoices.isEmpty {
                    Section {
                        Text("まだ登録した PC はありません。")
                            .foregroundStyle(.secondary)
                            .background(TestMark(id: "mark.screen.machines.empty"))
                    }
                } else {
                    Section {
                        ForEach(screen.machineChoices) { machine in
                            row(machine)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button("外す") { settings.askRemove(id: machine.id) }
                                        .tint(.red)
                                        .accessibilityIdentifier("screen.machine.swipeDelete.\(machine.name)")
                                }
                                .moveDisabled(moveLocked)
                            if let p = pending, p.to == machine.id, confirmIsLive {
                                confirmRows(p, proxy: proxy)
                                    .moveDisabled(moveLocked)
                            }
                        }
                        .onMove { from, to in settings.moveMachines(fromOffsets: from, toOffset: to) }
                    }
                }
                Section {
                    NextPageRow(title: "PC を追加", image: "plus") { app.openAddMachine() }
                        .accessibilityIdentifier("screen.machines.add")
                        .background(TestMark(id: "mark.screen.machines.add"))
                } footer: {
                    if let hint = Self.hint(machines: screen.machineChoices.count) {
                        Text(hint).background(TestMark(id: "mark.screen.machines.hint", text: hint))
                    }
                }
            }
            .contentMargins(.top, 8, for: .scrollContent)
            // 最後の行の下にも余白を置く。最後の PC の確かめの3行を窓の中へ送れるように（送る分が要る）
            .contentMargins(.bottom, 72, for: .scrollContent)
            // 小さな一覧からの受け渡しの時だけ、その PC の行を上へ送る（行が窓の外で作られていなくても、送ると確かめの行が作られ、
            // 「やめる」の onAppear が最後に効く）。普通に押した時は送らない（「やめる」の行の onAppear の送りを、打ち消さないため）
            .onChange(of: handoffTo) { _, to in
                guard let to else { return }
                handoffTo = nil
                proxy.scrollTo(to, anchor: .top)
            }
            // 行を押して確かめを出した時は、「やめる」まで送る。「やめる」の行の onAppear だけに頼ると、低い窓でその行が窓の外に
            // 隠れた時に、一覧が行を作らず、送りが始まらない
            .onChange(of: confirmShown) { showCancelRow(proxy) }
        }
    }

    /// 行の操作の説明。外せる PC が無い時は出さず、並べ替えは2台以上の時だけ言う
    static func hint(machines: Int) -> String? {
        switch machines {
        case 0: return nil
        case 1: return "行を左へはじくと外せます。"
        default: return "行を左へはじくと外せます。長押しで並べ替えます。"
        }
    }

    static let cancelID = "machines.cancel"
    /// 件数・確かめの文の色。OS の .secondary は、明るい設定の半分の高さのシートの行（灰色）の上で約 3:1 しか無く、読みにくいため（小さな一覧の件数と同じ濃さ）
    static let quiet = Color.primary.opacity(0.75)

    /// 並べ替えを止める時: PC が1台だけ、または切り替えの確かめが出ている間（確かめの3行も含めて、動かさない）
    private var moveLocked: Bool {
        screen.machineChoices.count < 2 || confirmIsLive
    }

    /// 支援機能の「上へ移動」「下へ移動」。端の行には出さない。動かした後は、読み上げの焦点をその行に残す
    private func moveByAccessibility(_ machine: ScreenModel.MachineChoice, to offset: Int) {
        guard let from = screen.machineChoices.firstIndex(where: { $0.id == machine.id }) else { return }
        settings.moveMachines(fromOffsets: IndexSet(integer: from), toOffset: offset)
        focus = .rowTarget(machine.id)
    }

    /// 確かめが今も成り立つか: 見ている PC が押した時のまま・行き先が一覧にある・消える物がまだある
    private var confirmIsLive: Bool {
        guard let p = pending else { return false }
        return app.screen.source == p.from
            && screen.machineChoices.contains { $0.id == p.to }
            && liveMessage != nil
    }

    /// 今の確かめの文（今実際に消える物だけ）。何も消えない時は nil
    private var liveMessage: String? {
        MachineSwitch.confirmMessage(inputText: input.text, voiceOnScreen: voiceOnScreen)
    }

    /// 今の PC の行。今見ている PC には、チェックの印を付ける
    private func row(_ machine: ScreenModel.MachineChoice) -> some View {
        Button {
            press(machine)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                nameAndState(machine)
                Spacer(minLength: 8)
                if machine.isCurrent {
                    Image(systemName: "checkmark").fontWeight(.semibold)
                        .background(TestMark(id: "mark.screen.machine.current"))
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(machine.name)
        .accessibilityValue(Self.rowValue(machine))
        .accessibilityAddTraits(machine.isCurrent ? .isSelected : [])
        .accessibilityIdentifier("screen.machine.\(machine.name)")
        .accessibilityFocused($focus, equals: .rowTarget(machine.id))
        .accessibilityActions {
            if !moveLocked, let index = screen.machineChoices.firstIndex(where: { $0.id == machine.id }) {
                if index > 0 {
                    Button("上へ移動") { moveByAccessibility(machine, to: index - 1) }
                }
                if index < screen.machineChoices.count - 1 {
                    Button("下へ移動") { moveByAccessibility(machine, to: index + 2) }
                }
            }
        }
        .background(TestMark(id: "mark.screen.machines.row.\(machine.name)"))
        .listRowBackground(rowBackground(isCurrent: machine.isCurrent))
        .id(machine.id)
    }

    /// 行の地。今見ている PC だけ、いつもの行の地に薄い緑を重ねる（印はチェックと読み上げの「選択中」も出すので、色だけには頼らない）
    private func rowBackground(isCurrent: Bool) -> some View {
        Color(.secondarySystemGroupedBackground)
            .overlay(Color.accentColor.opacity(isCurrent ? 0.12 : 0))
    }

    /// 名前と、2段目のつながり方・判断待ちの件数
    private func nameAndState(_ machine: ScreenModel.MachineChoice) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(machine.name).foregroundStyle(Color.primary)
                .fontWeight(.medium)
                .background(TestMark(id: "mark.screen.machine.name", text: machine.name))
            let state = Self.stateText(machine)
            Text(state)
                .font(.footnote)
                .foregroundStyle(Self.quiet)   // 確かめの文と同じ色
                .background(TestMark(id: "mark.screen.machine.state", text: state))
                .background { if countText(machine) != nil { TestMark(id: "mark.screen.machine.count") } }
            // 同じ名前の PC がほかにある時だけ、指紋を名前の下に出す（見分けるため）
            if let fingerprint = machine.fingerprint {
                Text(fingerprint)
                    .font(.footnote.monospaced())
                    .foregroundStyle(Color.primary)   // 指紋は見比べる物なので濃く（設定の行と同じ）
                    .background(TestMark(id: "mark.screen.machine.fingerprint", text: fingerprint))
            }
        }
        .accessibilityHidden(true)   // 読み上げは、行の名前と値（accessibilityValue）で言う
    }

    /// 2段目の文（「操作できる・判断待ち 1件」）
    static func stateText(_ machine: ScreenModel.MachineChoice) -> String {
        [machine.state, countText(machine.count)].compactMap { $0 }.joined(separator: "・")
    }

    /// 行の読み上げの値: つながり方・件数と、同じ名前の PC がある時の指紋
    static func rowValue(_ machine: ScreenModel.MachineChoice) -> String {
        [machine.state, valueText(machine)].filter { !$0.isEmpty }.joined(separator: "、")
    }

    /// 小さな一覧（MachinePopup）の行の読み上げの値: 件数と、同じ名前の PC がある時の指紋
    static func valueText(_ machine: ScreenModel.MachineChoice) -> String {
        [countText(machine.count), machine.fingerprint.map { "指紋 \($0)" }].compactMap { $0 }.joined(separator: "、")
    }

    /// 判断待ちの件数の文。0件・つながっていない PC（件数が nil）は出さない（小さな一覧と、同じ文）
    static func countText(_ count: Int?) -> String? {
        guard let count, count > 0 else { return nil }
        return "判断待ち \(count)件"
    }
    private func countText(_ machine: ScreenModel.MachineChoice) -> String? { Self.countText(machine.count) }

    /// 行を押した時。今見ている PC、または確かめる物が無ければ、そのまま替える（今と同じ）。残っていれば、替えずに確かめを出す
    private func press(_ machine: ScreenModel.MachineChoice) {
        // 見ている PC は、描いた後に替わる事がある（描いた時の印に頼らず、今見ている PC と比べる）
        if machine.id != app.screen.source, let text = liveMessage {
            pending = Pending(from: app.screen.source, to: machine.id, text: text)
            confirmShown += 1
        } else {
            app.selectMachine(id: machine.id)
        }
    }

    /// 確かめの3つの行（文・切り替える・やめる）。文は、今実際に消える物だけ。切り替える・やめるは、別々の行。
    /// 送り先は最後の行（「やめる」）。見えていれば動かない（押した行と文は、その上に続いているので見える）
    @ViewBuilder private func confirmRows(_ p: Pending, proxy: ScrollViewProxy) -> some View {
        if let message = liveMessage {
            Text(message)
                .foregroundStyle(Self.quiet)
                .accessibilityFocused($focus, equals: .message)
                .onAppear { focus = .message }   // 文の行ができてから焦点を移す（できる前に指定しない）
                .background(TestMark(id: "mark.screen.machines.confirm.message", text: message))
            Button(role: .destructive) {
                confirm(p)
            } label: {
                Text("切り替える").foregroundStyle(Color.danger)   // OS の赤は、灰色の行の上で薄いため（ほかの危ない操作と同じ赤）
            }
            .accessibilityIdentifier("screen.machines.confirm")
            .background(TestMark(id: "mark.screen.machines.confirm"))
            Button {
                pending = nil
                focus = .rowTarget(p.to)   // 押した PC の行へ、焦点を戻す（行と同じ作り方）
            } label: {
                Text("やめる")
            }
            .accessibilityIdentifier("screen.machines.cancel")
            .background(TestMark(id: "mark.screen.machines.cancel"))
            .id(MachineListSheet.cancelID)
            .onAppear { showCancelRow(proxy) }
        }
    }

    /// 確かめの最後の行（「やめる」）が見える所まで送る。もう見えていれば動かない
    private func showCancelRow(_ proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(Self.cancelID)
        } else {
            withAnimation { proxy.scrollTo(Self.cancelID) }
        }
    }

    /// 「切り替える」: 押した時に見せていた文と今の文が同じで、今も確かめが成り立つ時だけ替える（見ている PC・行き先・消える物）。
    /// 文が替わっていれば（録音が入った直後など）替えず、新しい文の確かめを出したままにする。別の行の確かめに替わっていれば、何もしない。
    /// 古い画面の押し（材料が替わった後に描かれた行）は、pending == p で止まる。
    /// ふだんは onChange が先に確かめを消すか合わせる。ここで比べるのは、それより前に届いた押しのため
    private func confirm(_ p: Pending) {
        guard pending == p else { return }
        guard confirmIsLive, liveMessage == p.text else { refreshConfirm(); return }
        pending = nil
        app.selectMachine(id: p.to)
    }

    /// 端末への声が、このPCのために動いている（準備中・録音中・文字にしている間）。コメントの声は数えない（小さな一覧と同じ）
    static func voiceIsOnScreen(_ voice: VoiceModel) -> Bool {
        if case .screen(_)? = voice.owner { return true }
        return false
    }
    private var voiceOnScreen: Bool { Self.voiceIsOnScreen(voice) }

    /// 小さな一覧で、打ちかけの文字・声が残っている PC を選んだ時は、一覧をその PC の確かめから始める（確かめは1つだけ。ここで作る）
    private func startConfirmIfRequested() {
        guard pending == nil, let id = app.takeMachineConfirm(), id != app.screen.source,
              screen.machineChoices.contains(where: { $0.id == id }), let text = liveMessage else { return }
        pending = Pending(from: app.screen.source, to: id, text: text)
        handoffTo = id
        focus = .message
    }
}
