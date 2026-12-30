import Foundation
/// **PC の画面（ScreenView）が出す、ただ1つの短いシートの中身**（設計 6.1。写真・カメラ・書類を選ぶ画面は別 = PickerSheetHost）。
/// 4つが同時にあっても、出すのは1つ。PC のメニューが後から来れば入れ替わって出て、閉じると下の物（長押しのメニュー・ペインの文字・PC 名の一覧）に戻る
public enum ShortSheet: Equatable, Sendable {
    case native       // ikesu のメニュー・ダイアログ（NativeUiModel.shownID がある）
    case longPress    // 長押しのメニュー（TerminalInteractionModel.menu がある）
    case paneText     // ペインの文字（TerminalInteractionModel.paneText がある）
    case machines     // PC 名の一覧（app.ui.showMachines）。**標準のプルダウンは使わない**（開いているかが分からず、開いている間も外付けキーが PC へ行く。設計 6.1）
    /// adding = PC の一覧で「PC を追加」を出している: 登録の途中を、PC のメニューで壊さないように、一覧が先（メニューは、一覧を閉じた後に出る）。
    /// 純粋な関数。上から順に: native → .native、longPress → .longPress、paneText → .paneText、machines → .machines、どれも無い → nil
    public static func resolve(native: Bool, longPress: Bool, paneText: Bool, machines: Bool, adding: Bool = false) -> ShortSheet? {
        if machines && adding { return .machines }
        if native { return .native }
        if longPress { return .longPress }
        if paneText { return .paneText }
        if machines { return .machines }
        return nil
    }
}
