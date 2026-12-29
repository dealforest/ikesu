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
    /// 行の並びの高さ（測った値。小さな一覧の高さは、これを列の下端までの中で使う）
    @State private var rowsHeight: CGFloat = 0
    /// 開いた時の読み上げの焦点（今見ている PC の行）
    @AccessibilityFocusState private var focused: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    /// 出す場所と大きさ（列の座標）
    struct Frame: Equatable {
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
        let maxHeight: CGFloat
    }

    /// 行の高さの下限（指で押せる広さ）
    static let rowMinHeight: CGFloat = 44

    /// 位置と大きさ（純粋な関数）。幅は PC 名のボタン以上（最低 minWidth。ふだんは 240）で、列の幅の中に収める。左は PC 名に合わせ、右の端からはみ出さない。
    /// 高さは PC 名の下から列の下端まで（端末の枠の中に収める）。残りが minListHeight に足りない時は、上へずらして、その分を取る（上の端は margin まで）。
    static func layout(anchor: CGRect, columnWidth: CGFloat, columnHeight: CGFloat, minWidth: CGFloat = 240) -> Frame {
        let margin: CGFloat = 8
        let width = min(max(anchor.width, minWidth), max(columnWidth - margin * 2, 0))
        let x = min(max(anchor.minX, margin), max(columnWidth - width - margin, margin))
        var y = anchor.maxY + 6
        if columnHeight - y - margin < minListHeight {
            y = max(columnHeight - margin - minListHeight, margin)
        }
        let maxHeight = max(columnHeight - y - margin, 0)
        return Frame(x: x, y: y, width: width, maxHeight: maxHeight)
    }

    /// 一覧に見せる高さの下限の目安（上の余白 6 + 1行目 44 + 2行目の文字の下まで。2行目が続いて見える高さ）
    static let minListHeight: CGFloat = 80

    /// 指紋を出す時の幅の下限（チェックの印のある行でも、標準の文字の大きさで指紋が1行に入る。最後の組だけ次の行に落とさない）
    static let fingerprintWidth: CGFloat = 272

    var body: some View {
        let frame = Self.layout(anchor: anchor, columnWidth: columnWidth, columnHeight: columnHeight,
                                minWidth: screen.machineChoices.contains { $0.fingerprint != nil } ? Self.fingerprintWidth : 240)
        // 高さは中身を測った値（行が大きな文字で高くなっても切れない）。列の下端までを上限にして、超えた分は送る
        ScrollView { rows.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 } }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: frame.width, height: min(max(rowsHeight, Self.rowMinHeight), frame.maxHeight))
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
            .background(TestMark(id: "mark.screen.popup"))
            .padding(.leading, frame.x)
            .padding(.top, frame.y)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
                // 開いた時は、今見ている PC の行へ読み上げの焦点を移す。その場で入れる（行は、この画面が出る時に作られている）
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
        // 最大の文字と、指紋を出す行では、件数を名前の下へ回す（名前も指紋も切らない）
        let below = typeSize.isAccessibilitySize || machine.fingerprint != nil
        let count = MachineListSheet.countText(machine.count)
        return Button {
            choose(machine)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(machine.label)
                        .foregroundStyle(Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(TestMark(id: "mark.screen.popup.name", text: machine.name))
                    // 同じ名前の PC がほかにある時だけ、指紋を出す（見分けるため。下の一覧と同じ）
                    if let fingerprint = machine.fingerprint {
                        Text(fingerprint)
                            .font(.footnote.monospaced())
                            .foregroundStyle(Color.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityHidden(true)   // 読み上げには、行の値で言う
                            .background(TestMark(id: "mark.screen.popup.fingerprint", text: fingerprint))
                    }
                    if below, let count {
                        countLabel(count)
                    }
                }
                Spacer(minLength: 8)
                if !below, let count {
                    countLabel(count)
                }
                if machine.isCurrent {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .background(TestMark(id: "mark.screen.popup.current"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)   // 2行以上になる行（指紋・大きな文字）が、隣の行と詰まらないように。1行の行の高さ（44）は変わらない
            .frame(maxWidth: .infinity, minHeight: Self.rowMinHeight, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(machine.label)
        .accessibilityValue(MachineListSheet.valueText(machine))
        .accessibilityAddTraits(machine.isCurrent ? .isSelected : [])
        .accessibilityIdentifier("screen.popup.machine.\(machine.name)")
        .accessibilityFocused($focused, equals: machine.id)
        .background(TestMark(id: "mark.screen.popup.row.\(machine.name)"))
    }

    /// 判断待ちの件数（読み上げには、行の値で言う）
    private func countLabel(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(MachineListSheet.quiet)   // 暗いガラスの上の小さな字。secondary だと 4.5:1 に届かなかった
            .accessibilityHidden(true)
    }

    /// 行を押した。確かめが要るかは、今の打ちかけの文字と声から決める（一覧と同じ式: MachineSwitch.confirmMessage）
    private func choose(_ machine: ScreenModel.MachineChoice) {
        let needs = MachineSwitch.confirmMessage(inputText: input.text,
                                                 voiceOnScreen: MachineListSheet.voiceIsOnScreen(voice)) != nil
        app.choosePopupMachine(id: machine.id, needsConfirm: needs)
    }
}
