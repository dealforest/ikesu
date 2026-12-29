import SwiftUI
import IkesuCore
import IkesuFeatures

/// PC の帯の PC 名を長押しした時に出す、PC の小さな一覧（PC の画面の上に重ねる。PC 名の下から広がる。iOS のメニューに近い形）。
/// 中身は screen.machineChoices を、上から順に並べるだけ（今見ている PC にはチェック。判断待ちの件数は行の右）。設定・並べ替えは入れない。
/// 押すと app.choosePopupMachine（今見ている PC なら閉じるだけ。打ちかけの文字・声が残っていれば、一覧を確かめから開く）。
/// 外側は ScreenView の透明な面が受けて、閉じる（端末へは抜けない）。Esc（外付けキー）は、隠した cancelAction のボタンが受ける。
/// 幅・位置・高さは static func layout が決める（試験は、この値で見る）。
struct MachinePopup: View {
    let app: AppModel
    let screen: ScreenModel
    let input: InputLineModel
    let voice: VoiceModel
    /// PC 名のボタンの枠（PC の画面の列の座標）。小さな一覧は、この下に出す
    let anchor: CGRect
    let columnWidth: CGFloat
    let columnHeight: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 行の並びの高さ（測った値。小さな一覧の高さは、これを列の下端までの中で使う）
    @State private var rowsHeight: CGFloat = 0
    /// 開いた時の読み上げの焦点（今見ている PC の行）
    @AccessibilityFocusState private var focused: String?

    /// 出す場所と大きさ（列の座標）
    struct Frame: Equatable {
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
        let maxHeight: CGFloat
    }

    /// 行の高さの下限（指で押せる広さ）
    static let rowMinHeight: CGFloat = 44

    /// 位置と大きさ（純粋な関数）。幅は PC 名のボタン以上（最低 240）で、列の幅の中に収める。左は PC 名に合わせ、右の端からはみ出さない。
    /// 高さは PC 名の下から列の下端まで（端末の枠の中に収める。下限 120）
    static func layout(anchor: CGRect, columnWidth: CGFloat, columnHeight: CGFloat) -> Frame {
        let margin: CGFloat = 8
        let width = min(max(anchor.width, 240), max(columnWidth - margin * 2, 0))
        let x = min(max(anchor.minX, margin), max(columnWidth - width - margin, margin))
        let y = anchor.maxY + 6
        let maxHeight = max(columnHeight - y - margin, 120)
        return Frame(x: x, y: y, width: width, maxHeight: maxHeight)
    }

    var body: some View {
        let frame = Self.layout(anchor: anchor, columnWidth: columnWidth, columnHeight: columnHeight)
        // 高さは中身を測った値（行が大きな文字で高くなっても切れない）。列の下端までを上限にして、超えた分は送る
        ScrollView { rows.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 } }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: frame.width, height: min(max(rowsHeight, Self.rowMinHeight), frame.maxHeight))
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .background(TestMark(id: "mark.screen.popup"))
        .padding(.leading, frame.x)
        .padding(.top, frame.y)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .transition(reduceMotion ? .opacity : .scale(scale: 0.85, anchor: .topLeading).combined(with: .opacity))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { app.closeMachinePopup() }
        // Esc（外付けキー）。見えない押し口で、出している間だけ存在する
        .background {
            Button("閉じる") { app.closeMachinePopup() }
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .onAppear {
            // 開いた時は、今見ている PC の行へ読み上げの焦点を移す（行ができてから。onAppear の中で作られる行なので、次の回に移す）
            focused = screen.machineChoices.first(where: \.isCurrent)?.id ?? screen.machineChoices.first?.id
        }
    }

    /// 行の並び（上から順に。今見ている PC にチェック）
    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(screen.machineChoices) { machine in
                row(machine)
            }
        }
        .padding(.vertical, 6)
    }

    /// 1つの PC の行（押すと、choosePopupMachine）。名前は切らずに折り返す（大きな文字でも）
    private func row(_ machine: ScreenModel.MachineChoice) -> some View {
        Button {
            choose(machine)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(machine.label)
                    .foregroundStyle(Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(TestMark(id: "mark.screen.popup.name", text: machine.name))
                Spacer(minLength: 8)
                if let text = MachineListSheet.countText(machine.count) {
                    Text(text)
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                        .accessibilityHidden(true)   // 読み上げは、行の値で言う
                }
                if machine.isCurrent {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .background(TestMark(id: "mark.screen.popup.current"))
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: Self.rowMinHeight, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(machine.label)
        .accessibilityValue(MachineListSheet.countText(machine.count) ?? "")
        .accessibilityAddTraits(machine.isCurrent ? .isSelected : [])
        .accessibilityIdentifier("screen.popup.machine.\(machine.name)")
        .accessibilityFocused($focused, equals: machine.id)
        .background(TestMark(id: "mark.screen.popup.row.\(machine.name)"))
    }

    /// 行を押した。確かめが要るかは、今の打ちかけの文字と声から決める（一覧と同じ式: MachineSwitch.confirmMessage）
    private func choose(_ machine: ScreenModel.MachineChoice) {
        let needs = MachineSwitch.confirmMessage(inputText: input.text,
                                                 voiceOnScreen: MachineListSheet.voiceIsOnScreen(voice)) != nil
        app.choosePopupMachine(id: machine.id, needsConfirm: needs)
    }
}
