import SwiftUI
import IkesuCore
import IkesuFeatures
/// PC 名の一覧（上の帯の PC 名を押すと出る。中身だけ。出すのは ScreenView の短いシート）。
/// screen.machineChoices を、上から順に並べる。行の文字（「（未接続）」を付けるか）と、今見ている PC かは、モデルが決める。押すと app.selectMachine(id:)。
/// 判断待ちの件数は、行の右に小さく出す（読み上げには値として入れる。0件・未接続は出さない）。
/// 打ちかけの文字か、端末への声が残っている時に別の PC を押すと、替えずに、その行の下に確かめを出す（U10）。
/// 確かめの状態は、このシートの中だけ（閉じれば消える）。その下に、別の組で「設定」（台数に関係なく。0台でも。app.openSettings()）。閉じるは題の帯の閉じるボタン（app.setMachineListShown(false)）。
/// 識別子: screen.machine.<name>・screen.settings・screen.machines.close（題の帯）・screen.machines.confirm・screen.machines.cancel
struct MachineListSheet: View {
    let app: AppModel
    let screen: ScreenModel
    let input: InputLineModel
    let voice: VoiceModel
    @State private var pending: Pending?
    @AccessibilityFocusState private var messageFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 確かめの状態。from = 押した時に見ていた PC、to = 押された行の PC
    struct Pending: Equatable {
        let from: String?
        let to: String
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("PC")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) { app.setMachineListShown(false) }
                            .accessibilityIdentifier("screen.machines.close")
                    }
                }
        }
        .background(TestMark(id: "mark.screen.machines"))
    }

    /// 中身（目印は、この外側に付ける）
    private var content: some View {
        ScrollViewReader { proxy in
            List {
                if !screen.machineChoices.isEmpty {
                    Section {
                        ForEach(screen.machineChoices) { machine in
                            row(machine)
                            if let p = pending, p.to == machine.id {
                                confirmRows(p, proxy: proxy)
                            }
                        }
                    }
                }
                Section {
                    Button {
                        app.openSettings()
                    } label: {
                        Label("設定", systemImage: "gearshape")
                    }
                    .accessibilityIdentifier("screen.settings")
                    .background(TestMark(id: "mark.screen.machines.row.settings"))
                }
            }
            .contentMargins(.top, 8, for: .scrollContent)
            .onChange(of: pending) { _, now in
                guard now != nil else { return }
                messageFocused = true   // 読み上げの焦点は、確かめの文へ（1回）
                if reduceMotion {
                    proxy.scrollTo(MachineListSheet.confirmID)
                } else {
                    withAnimation { proxy.scrollTo(MachineListSheet.confirmID) }
                }
            }
            .onChange(of: app.screen.source) { _, _ in
                pending = nil   // 見ている PC が替わった（片付けや登録の外し）時は、確かめを消す
            }
        }
    }

    static let confirmID = "machines.confirm"

    /// 今の PC の行。今見ている PC には、チェックの印を付ける
    private func row(_ machine: ScreenModel.MachineChoice) -> some View {
        Button {
            press(machine)
        } label: {
            HStack {
                nameAndCount(machine)
                Spacer(minLength: 8)
                if machine.isCurrent {
                    Image(systemName: "checkmark").fontWeight(.semibold)
                        .background(TestMark(id: "mark.screen.machine.current"))
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(machine.label)
        .accessibilityValue(countText(machine) ?? "")
        .accessibilityAddTraits(machine.isCurrent ? .isSelected : [])
        .accessibilityIdentifier("screen.machine.\(machine.name)")
        .background(TestMark(id: "mark.screen.machines.row.\(machine.name)"))
    }

    /// 名前と件数。大きい文字では、件数を名前の下へ回す（名前を切らない）
    @ViewBuilder private func nameAndCount(_ machine: ScreenModel.MachineChoice) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        layout {
            Text(machine.label).foregroundStyle(Color.primary)
                .background(TestMark(id: "mark.screen.machine.name", text: machine.name))
            if let text = countText(machine) {
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)   // 読み上げは、行の値（accessibilityValue）で言う
                    .background(TestMark(id: "mark.screen.machine.count"))
            }
        }
    }

    /// 判断待ちの件数の文。0件・つながっていない PC（件数が nil）は出さない
    private func countText(_ machine: ScreenModel.MachineChoice) -> String? {
        guard let count = machine.count, count > 0 else { return nil }
        return "判断待ち \(count)件"
    }

    /// 行を押した時。今見ている PC、または確かめる物が無ければ、そのまま替える（今と同じ）。残っていれば、替えずに確かめを出す
    private func press(_ machine: ScreenModel.MachineChoice) {
        if !machine.isCurrent, MachineSwitch.confirmMessage(inputText: input.text, voiceOnScreen: voiceOnScreen) != nil {
            pending = Pending(from: app.screen.source, to: machine.id)
        } else {
            app.selectMachine(id: machine.id)
        }
    }

    /// 確かめの3つの行（文・切り替える・やめる）。文は、今実際に消える物だけ。切り替える・やめるは、別々の行
    @ViewBuilder private func confirmRows(_ p: Pending, proxy: ScrollViewProxy) -> some View {
        if let message = MachineSwitch.confirmMessage(inputText: input.text, voiceOnScreen: voiceOnScreen) {
            Text(message)
                .foregroundStyle(.secondary)
                .accessibilityFocused($messageFocused)
                .id(MachineListSheet.confirmID)
                .background(TestMark(id: "mark.screen.machines.confirm.message", text: message))
            Button {
                confirm(p)
            } label: {
                Text("切り替える")
            }
            .accessibilityIdentifier("screen.machines.confirm")
            .background(TestMark(id: "mark.screen.machines.confirm"))
            Button {
                pending = nil
            } label: {
                Text("やめる")
            }
            .accessibilityIdentifier("screen.machines.cancel")
            .background(TestMark(id: "mark.screen.machines.cancel"))
        }
    }

    /// 「切り替える」: 今も同じ PC を見ていて、行き先がまだ一覧にある時だけ替える。違えば、確かめを消すだけ。
    /// 注: 試験では、onChange が先に消し、欄の文字・声も PC が替わると消えるので、この `from` の比べだけを外しても落ちない（二重の守り）
    private func confirm(_ p: Pending) {
        pending = nil
        guard app.screen.source == p.from, screen.machineChoices.contains(where: { $0.id == p.to }) else { return }
        app.selectMachine(id: p.to)
    }

    /// 端末への声が、このPCのために動いている（準備中・録音中・文字にしている間）。コメントの声は数えない
    private var voiceOnScreen: Bool {
        if case .screen(_)? = voice.owner { return true }
        return false
    }
}
