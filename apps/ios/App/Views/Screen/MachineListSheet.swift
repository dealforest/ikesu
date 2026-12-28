import SwiftUI
import IkesuFeatures
/// PC 名の一覧（上の帯の PC 名を押すと出る。中身だけ。出すのは ScreenView の短いシート）。
/// screen.machineChoices を、上から順に並べる。行の文字（「（未接続）」を付けるか）と、今見ている PC かは、モデルが決める。押すと app.selectMachine(id:)。
/// その下に、別の組で「設定」（台数に関係なく。0台でも。app.openSettings()）と「閉じる」（app.setMachineListShown(false)）。
/// 識別子: screen.machine.<name>・screen.settings・screen.machines.close
struct MachineListSheet: View {
    let app: AppModel
    let screen: ScreenModel
    var body: some View {
        content.background(TestMark(id: "mark.screen.machines"))
    }

    /// 中身（目印は、この外側に付ける）
    private var content: some View {
        List {
            if !screen.machineChoices.isEmpty {
                Section("PC") {
                    ForEach(screen.machineChoices) { machine in row(machine) }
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
                Button("閉じる") { app.setMachineListShown(false) }
                    .accessibilityIdentifier("screen.machines.close")
                    .background(TestMark(id: "mark.screen.machines.row.close"))
            }
        }
        .contentMargins(.top, 28, for: .scrollContent)   // 見出しを、シートの上のつまみから離す
        // iPhone は縦のシートを半分まで（一覧が長いときは、大きくして送れる）。広い幅の iPad は、標準の大きさのまま（中身に合わせると、名前が短い時に細長くなる）
        .presentationDetents(app.ui.compactWidth ? [.medium, .large] : [.large])
    }

    /// PC の1行。今見ている PC には、チェックの印を付ける
    private func row(_ machine: ScreenModel.MachineChoice) -> some View {
        Button {
            app.selectMachine(id: machine.id)
        } label: {
            HStack {
                Text(machine.label).foregroundStyle(Color.primary)
                Spacer(minLength: 8)
                if machine.isCurrent {
                    Image(systemName: "checkmark").fontWeight(.semibold)
                        .background(TestMark(id: "mark.screen.machine.current"))
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(machine.label)
        .accessibilityAddTraits(machine.isCurrent ? .isSelected : [])
        .accessibilityIdentifier("screen.machine.\(machine.name)")
        .background(TestMark(id: "mark.screen.machines.row.\(machine.name)"))
    }
}
