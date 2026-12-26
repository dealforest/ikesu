import SwiftUI
import IkesuFeatures
import IkesuLink
import IkesuProtocol
/// PC 名の一覧の中身（**出すのは ScreenView の、ただ1つの短いシート**。ここは部品だけ。標準のプルダウンは使わない）。
/// app.machines を、上から順にボタンで並べる（ScrollView と VStack）。つながっていない PC は名前の後ろに「（未接続）」。押すと app.selectMachine(id:)。
/// **いちばん下に「設定」**= app.openSettings()。その下に「閉じる」= app.setMachineListShown(false)。
/// 識別子: screen.machine.<name>（PC の行）・screen.settings（「設定」）・screen.machines.close（「閉じる」）
struct MachineListSheet: View {
    let app: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(app.machines, id: \.id) { machine in
                        Button {
                            app.selectMachine(id: machine.id)
                        } label: {
                            Text(label(for: machine))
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

    /// 行の文字。つながっていない PC は「<名前>（未接続）」（ScreenModel.machineChoices と同じ文）
    private func label(for machine: Machine) -> String {
        switch app.connections.sources[machine.id]?.auth {
        case .headingsOnly?, .awaitingOperateOK?, .operable?: return machine.name
        case .disconnected?, .connecting?, nil: return "\(machine.name)（未接続）"
        }
    }
}
