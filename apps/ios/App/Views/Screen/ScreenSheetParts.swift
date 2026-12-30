import SwiftUI
import IkesuCore
import IkesuLink
import IkesuFeatures

/// 短いシートの高さ（計画 2.5 節）。幅が狭く、端末の高さが普通で、文字がアクセシビリティの大きさでない時だけ、半分の高さ（つまみ付き）から始める。ほかは全部の高さ。
enum ShortSheetRule {
    static func startsHalf(compactWidth: Bool, shortHeight: Bool, accessibilitySize: Bool) -> Bool {
        compactWidth && !shortHeight && !accessibilitySize
    }
}

/// 短いシートに、上の決まりの高さを付ける（文字の大きさは、この部品が環境から読む）。full = いつも全部の高さ（ダイアログ・「PC を追加」）
struct ShortSheetHeight: ViewModifier {
    let compactWidth: Bool
    let shortHeight: Bool
    var full = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme

    /// 枝は1つだけにする（枝が替わると、SwiftUI は中身を作り直し、@State が消える）。替わるのは高さとつまみ、地の色だけ。
    /// 半分の高さの明るい設定では、OS が後ろの画面を透かす（黒い端末が透けて、文字との対比が足りなくなる）。そこだけ、中身の後ろに不透明な地を敷く。
    /// 半分の高さから始まるシートでは、引き上げても敷いたまま（全部の高さの OS の地と同じ色。写真で確かめた: 同じ (242,242,247)）。暗い設定と、最初から全部の高さのシートは、今のままの見た目（敷かない）。
    func body(content: Content) -> some View {
        let half = !full && ShortSheetRule.startsHalf(compactWidth: compactWidth, shortHeight: shortHeight,
                                             accessibilitySize: dynamicTypeSize.isAccessibilitySize)
        let opaque = half && colorScheme == .light
        content
            .presentationDetents(half ? [.medium, .large] : [.large])
            .presentationDragIndicator(half ? .visible : .automatic)
            .background {
                if opaque {
                    Color(.systemGroupedBackground)
                        .ignoresSafeArea()
                        .background(TestMark(id: "mark.shortSheet.opaqueBackground"))
                }
            }
    }
}

/// PC の画面の短いシートを、前に何も出ていない時だけ出す（判断は、ここ1か所）。
/// 前にあるのは、設定・狭い幅のパネル・📎 の選択・写真・ファイルを選ぶ画面。前にある間は、出すのを待つ（シートは出さない）。
enum ScreenSheetGate {
    static func visible(_ sheet: ShortSheet?, settings: Bool, narrowPanel: Bool, attach: Bool, picker: Bool) -> ShortSheet? {
        guard !settings, !narrowPanel, !attach, !picker else { return nil }
        return sheet
    }
}

/// 写真・ファイルを選ぶ依頼のうち、前の物が閉じ切るまで待たせている1つ（送り先は、依頼した時の物）
struct PendingPick: Equatable {
    let kind: PickKind
    let target: SendTarget
}

/// 選ぶ画面の出し方の待ち。ScreenView が @State で1つ持つ。
/// 「前の物が画面から消え終わったか」は、`sheetOnScreen`（シートの中身の onAppear で立て、onDismiss で下ろす）で見る。
@MainActor @Observable final class PickWaitState {
    /// 📎 の選択が出ている（押した時に下ろす）
    var attachShown = false
    /// 短いシート・📎 の選択が、まだ画面に出ている（中身の onAppear で立て、onDismiss で下ろす）
    var sheetOnScreen = false
    private(set) var pending: PendingPick?

    /// 前の物がある（モデルの値 `modelShown`、📎 の選択、画面に出ているシート）なら、選ぶ画面は今は出さない
    func mustWait(modelShown: Bool) -> Bool {
        modelShown || attachShown || sheetOnScreen
    }

    /// 待たせる依頼を覚える（1つだけ。新しい依頼は前の依頼を置き換える）
    func hold(_ pick: PendingPick) {
        pending = pick
    }

    /// 前の物が閉じ切った後、待たせていた依頼を取り出す。まだ前がある間は残す。送り先が無効なら捨てて、nil を返す（confirm が知らせを出す）。
    /// `frontTaken` = 待っている間に、利用者が設定か狭い幅のパネルを開いた。2つのシートを同時に出そうとすると、どちらかが失われるので、依頼を捨てる
    func takeReady(modelShown: Bool, frontTaken: Bool, confirm: (SendTarget) -> Bool) -> PendingPick? {
        if frontTaken {
            pending = nil
            return nil
        }
        guard let pick = pending, !mustWait(modelShown: modelShown) else { return nil }
        pending = nil
        return confirm(pick.target) ? pick : nil
    }

    /// 場面が変わった。裏へ回った時は、待たせている依頼と 📎 の選択を捨てる（配線は、ここ1か所）
    func phaseChanged(to phase: ScenePhase) {
        if phase == .background { enteredBackground() }
    }

    private func enteredBackground() {
        pending = nil
        attachShown = false
    }
}

/// 送っている間の文（入力欄の上に重ねる）。文は files.progress の3状態から作る（判断は FileSendModel）
struct FileProgressLine: View {
    let progress: FileSendModel.Progress
    /// 文の行数の上限（普段は2行。入りきらない時だけ、下の端の重ねで1行にする）
    var lines: Int = 2

    static func text(for progress: FileSendModel.Progress) -> String {
        switch progress {
        case .loading(let name): return "「\(name)」を読み込んでいます…"
        case .waitingOpen(let name): return "画面が開いたら「\(name)」を送ります…"
        case .sending(let name): return "「\(name)」を送っています…"
        }
    }

    var body: some View {
        Text(Self.text(for: progress))
            .font(.footnote)
            .lineLimit(lines)
            .truncationMode(.middle)
            .padding(.horizontal, 8)
            .padding(.vertical, lines == 1 ? 4 : 8)   // 1行の時だけ詰める（下の端の重ねが、半分の高さに入るように）
            .frame(maxWidth: 420)
            .noteSurface()
            .padding(.horizontal, 8)
            .padding(.vertical, lines == 1 ? 2 : 8)
            .accessibilityIdentifier("screen.fileProgress")
            .background(TestMark(id: "mark.screen.fileProgress"))
    }
}

/// 保存に成功した帯（PC の名前とパス）。端末の上の帯の並びに、エラーの帯の下に出す。文は2行まで、長い所は中を省く
struct SavedBannerLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .lineLimit(2)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .noteSurface()
            .accessibilityIdentifier("screen.saved")
            .background(TestMark(id: "mark.screen.saved"))
    }
}
