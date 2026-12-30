/// エラーの帯の種類。**種類ごとの、出す文・どの PC の・消える時は、設計 6.7「エラーの帯」の表の1か所**（ここに書き写さない）
public enum BannerKind: Equatable, Sendable {
    case screenOpen    // 表の「画面を開く」
    case auth          // 表の「認証」
    case machineList   // 表の「PC の一覧」
    case fileSend      // 表の「ファイル」
    case key           // 表の「鍵」
    case answer        // 表の「回答」
    case other         // 表の「そのほか」
}
/// 回答の結果の触感の合図。受け入れた結果（回答しました・失敗）の時だけ、serial を進めて入れる（Coordinator.answerResult だけ）。画面は serial の変わりを見て1回鳴らす
public struct AnswerFeedback: Equatable, Sendable {
    public var serial: Int
    public var success: Bool
}
/// 新しい質問の知らせ。serial は出すたびに進み、消した後も戻さない（古い押しを、別の知らせに当てない）
public struct Arrival: Equatable, Sendable {
    public let serial: Int
    public let source: String   // PC の登録の UUID
    public let id: String?      // 1件の時だけ。押すと、その詳細を開く
    public let count: Int
    public let heading: String  // 1件の時の見出し（「判断待ち: 〈見出し〉」）
    public init(serial: Int, source: String, id: String?, count: Int, heading: String) {
        self.serial = serial; self.source = source; self.id = id; self.count = count; self.heading = heading
    }
}

extension Arrival {
    /// 押せる行の文。読める一覧（本文が読める PC）だけ見出しを出す。鍵のかかった一覧は件数だけ（見出しを出さない）
    public func line(readable: Bool) -> String {
        if count == 1, readable, id != nil, !heading.isEmpty { return "判断待ち: \(heading)" }
        return "判断待ち \(count)件"
    }
}

public struct UIState: Equatable, Sendable {
    public struct Banner: Equatable, Sendable { public var text: String; public var source: String?; public var kind: BannerKind
        public init(text: String, source: String?, kind: BannerKind) { self.text = text; self.source = source; self.kind = kind } }
    public var showDecisions = false          // 片付け ①②③ では変えない。**入れるのは AppModel.setDecisionsShown（と、その中を通る openSettings）だけ**。画面は、ベルで setDecisionsShown(!showDecisions)、シートが閉じた時に Binding.presented の closed から setDecisionsShown(false) を呼ぶ
    public var showSettings = false           // 片付け ①②③ では変えない
    public var showMachines = false           // PC 名の一覧（PC の画面の短いシートの1つ）を出しているか。**入れるのは AppModel.setMachineListShown だけ**。false に戻るのは: PC を選んだ（selectMachine）・設定を選んだ（openSettings）・払った・「閉じる」・**③（裏へ回った）**。①② では変えない
    public var addingManually = false         // 「PC を追加」の、さらに次の段「接続情報で追加」を出しているか（addingMachine が true の時だけ意味がある）。**入れるのは AppModel.setManualAddShown だけ**。シートが一度引っ込んで出し直される事がある（幅が変わって、判断待ちのシートが先に出る）ので、画面の部品には持たせない
    public var addingMachine = false {        // PC の一覧のシートで、次の段「PC を追加」を出しているか（showMachines が true の時だけ意味がある）。**入れるのは AppModel.openAddMachine・closeAddMachine・setMachineListShown(false)・openSettings だけ**。true の間は、裏へ回っても一覧を閉じず（接続情報やカメラの許可を取りに、別のアプリへ行って戻るため）、PC のメニューも一覧の後ろで待つ
        didSet { if !addingMachine { addingManually = false } }   // 閉じたら、次の段も残さない
    }
    public var machinePopupShown = false      // PC の帯の長押しで出す、PC の小さな一覧（PC の画面の上に重ねる）。**入れるのは AppModel.openMachinePopup・closeMachinePopup・setMachineListShown(true)・openSettings・setDecisionsShown(true)・setPickerShown(true)・片付け（sweep(.all)）だけ**。出している間は外付けキーを PC へ送らない（KeyGate）
    public var machineConfirmFor: String?     // 一覧を、この PC の確かめから始める（小さな一覧で、打ちかけの文字がある時に選んだ PC）。入れるのは AppModel.choosePopupMachine、消すのは AppModel.takeMachineConfirm だけ
    public var compactWidth = false           // 幅が狭いか。入れるのは ScreenModel.panelLayoutChanged だけ
    public var screenSheet = false            // PC の画面が自分のシート（短いシート・📎 の選択）を出しているか。入れるのは ScreenModel.screenSheetChanged だけ
    public var pickerShown = false            // **写真・カメラ・書類を選ぶ画面が出ているか**（PC の画面へ送る物も、回答に添付する物も）。入れるのは AppModel.setPickerShown だけ = PickerSheetHost の中の1か所
    public var commentFocused = false         // 判断待ちの詳細のコメントの欄にフォーカスがあるか。入れるのは AppModel.setCommentFocused だけ（DecisionDetailView）。使うのは、端末をキーボードで縮めるかの判定だけ
    public var answerFeedback: AnswerFeedback?   // 回答の結果の触感の合図。入れるのは Coordinator.answerResult だけ（送った時・確認待ち・ほかの結果では鳴らさない）
    public var toast: String?                 // 一時の知らせ。入れるのは AppModel.showToast だけ（決まりは 設計 6.7）
    public var arrival: Arrival?              // 開いている間に来た新しい質問の、押せる知らせ（5秒）。入れるのは AppModel.showArrival、消すのは AppModel.dropArrival だけ（見出しを鍵で消すのは hideArrivalHeading）
    public var banner: Banner?                // エラーの帯（1つだけ）。入れるのは AppModel.showBanner だけ（消える時は 設計 6.7「エラーの帯」）
    public var keyError: String?              // 鍵を作れなかった（E23 の (7)）。**書くのは E23 の (6)・(7) だけ**: (7) で入れ、(6)（作り直しの成功）で消す = 接続を始めない印が立っている間だけ、文がある。publicSPKI() の失敗は、どこからも入れない（鍵の1行は SettingsModel.deviceKey、登録は PairingModel.step の文）。鍵の状態ごとの扱いは、設計 7.4 の表が正
    public init() {}   // 初めは、何も出していない（覆いは AppModel.covered が true で別に持つ）
}
