import SwiftUI
import IkesuFeatures
/// PC 名の一覧（上の帯の PC 名を押すと出る。中身だけ。出すのは ScreenView の短いシート）。
/// screen.machineChoices を、上から順に並べる。行の文字（「（未接続）」を付けるか）と、今見ている PC かは、モデルが決める。押すと app.selectMachine(id:)。
/// その下に、別の組で「設定」（台数に関係なく。0台でも。app.openSettings()）。閉じるは題の帯の閉じるボタン（app.setMachineListShown(false)）。
/// 識別子: screen.machine.<name>・screen.settings・screen.machines.close（題の帯）
struct MachineListSheet: View {
    let app: AppModel
    let screen: ScreenModel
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
                    .background(TestMark(id: "mark.screen.machines.row.close"))
            }
        }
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
