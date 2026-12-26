import SwiftUI
import IkesuFeatures
/// PC 名の一覧の中身（**出すのは ScreenView の、ただ1つの短いシート**。ここは部品だけ。標準のプルダウンは使わない）。
/// screen.machineChoices を、上から順にボタンで並べる（ScrollView と VStack）。行の文字（「（未接続）」を付けるか）は、モデルが決める。押すと app.selectMachine(id:)。
/// **いちばん下に「設定」**= app.openSettings()。その下に「閉じる」= app.setMachineListShown(false)。
/// 識別子: screen.machine.<name>（PC の行）・screen.settings（「設定」）・screen.machines.close（「閉じる」）
struct MachineListSheet: View {
    let app: AppModel
    let screen: ScreenModel
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(screen.machineChoices) { machine in
                        Button {
                            app.selectMachine(id: machine.id)
                        } label: {
                            Text(machine.label)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 8)
                        }
                        .accessibilityIdentifier("screen.machine.\(machine.name)")
                    }
                }
            }
            Button {
                app.openSettings()
            } label: {
                Text("設定")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            }
            .accessibilityIdentifier("screen.settings")
            Button {
                app.setMachineListShown(false)
            } label: {
                Text("閉じる")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            }
            .accessibilityIdentifier("screen.machines.close")
        }
        .padding()
    }
}
