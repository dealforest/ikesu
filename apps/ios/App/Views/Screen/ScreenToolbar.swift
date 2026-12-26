import SwiftUI
import IkesuCore
import IkesuFeatures

/// PC の画面の上の帯（1行。HStack）: ≡（F12）・PC 名（押すと PC 名の一覧）・スペース名・ベル（判断待ちのパネル）。
/// 縮めない物（≡・ベル）は .fixedSize()。PC 名とスペース名は1行に収め、長いと中ほどを省く。
/// 識別子が先、目印が後（TestMark の決まり）。
struct ScreenToolbar: View {
    let app: AppModel
    let screen: ScreenModel

    var body: some View {
        HStack(spacing: 10) {
            menuButton
            machineButton
            spaceLabel
            Spacer(minLength: 0)
            bellButton
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var menuButton: some View {
        Button {
            screen.menuTapped()
        } label: {
            Text("≡")
                .font(.title3)
                .frame(minWidth: 36, minHeight: 36)
        }
        .fixedSize()
        .accessibilityLabel("スペース一覧")
        .accessibilityIdentifier("screen.menu")
        .background(TestMark(id: "mark.screen.menu"))
    }

    /// PC 名は、ふつうのボタン。文字は headerLabel の1つの文（▾ は2台以上の時だけ）
    @ViewBuilder private var machineButton: some View {
        let label = ScreenRouting.headerLabel(base: screen.machineName, sourceCount: app.machines.count)
        // PC が無い間は出さない（中央の文の「設定を開く」だけにする）
        if !label.isEmpty {
            Button {
                app.setMachineListShown(true)
            } label: {
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minWidth: 36, minHeight: 36)   // 名前が1文字でも、指で押せる広さにする
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("screen.machine")
            .background(TestMark(id: "mark.screen.machine"))
        }
    }

    private var spaceLabel: some View {
        Text(screen.spaceName)
            .lineLimit(1)
            .truncationMode(.middle)
            .foregroundStyle(.secondary)
            .accessibilityLabel(screen.spaceName.isEmpty ? "" : "スペース \(screen.spaceName)")
            .accessibilityIdentifier("screen.space")
            .background(TestMark(id: "mark.screen.space"))
    }

    /// ベル。件数は全部の PC の判断待ちの合計（0 のときは数字を出さない）
    private var bellButton: some View {
        Button {
            app.setDecisionsShown(!app.ui.showDecisions)
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "bell")
                    .imageScale(.large)
                let count = screen.decisionCount
                if count > 0 {
                    Text("\(count)")
                        .font(.caption.bold())
                        .accessibilityIdentifier("screen.bell.count")
                }
            }
            .frame(minWidth: 36, minHeight: 36)
            .contentShape(Rectangle())
        }
        .fixedSize()
        .accessibilityLabel("判断待ち")
        .accessibilityIdentifier("screen.bell")
        .background(TestMark(id: "mark.screen.bell"))
    }
}
