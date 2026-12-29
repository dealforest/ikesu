/// 設計 6.7「見せられないときの文言」の表。上の行から順に当てはめる
public enum ScreenStatus {
    public enum Place: Equatable, Sendable { case center, banner, placeholder }
    public enum Button: Equatable, Sendable { case none, openSettings, unlock, resume, reopen }
    public enum Auth: Equatable, Sendable { case disconnected, connecting, headingsOnly, awaitingOperateOK, operable }
    public enum Lost: Equatable, Sendable { case none, unauthorized, revoked, setupFailed, other }
    public struct Input: Equatable, Sendable {
        public var machineName: String?           // nil = PC が1台も登録されていない
        public var keyError: Bool
        public var auth: Auth
        public var lost: Lost
        public var isOpening: Bool                // 今見ている PC が、開く応答待ち
        public var canInput: Bool                 // 今の画面に入力できる（開いた画面があり、操作でき、表示できる）
        public var hasLastScreen: Bool            // 端末に、最後の画面が残っている（今は入力できなくてもよい）
        public var displayable: Bool
        public var manualReopenRequired: Bool     // 今見ている PC の ScreenSession.manualReopenRequired（「開き直す」が出るのは、resolve が設計 6.7 の表の 10 の行を返す時だけ = これが true で、上の行がどれも選ばれていない時。**開く応答待ちは 11 の行 = 下の行なので、応答待ちと重なっていても、10 の行が出て、押せる**。エラーの帯 ui.banner は見ない）
        public init(machineName: String?, keyError: Bool, auth: Auth, lost: Lost, isOpening: Bool, canInput: Bool, hasLastScreen: Bool,
                    displayable: Bool, manualReopenRequired: Bool) {
            self.machineName = machineName
            self.keyError = keyError
            self.auth = auth
            self.lost = lost
            self.isOpening = isOpening
            self.canInput = canInput
            self.hasLastScreen = hasLastScreen
            self.displayable = displayable
            self.manualReopenRequired = manualReopenRequired
        }
    }
    /// 文・ボタンの下に足す中身。0台の行（1）だけが `.pairingSteps`（登録の手順4つと「QR を読み取る」）を入れる。ボタンの列挙（Button）は変えない
    public enum Extra: Equatable, Sendable { case pairingSteps }
    public struct Result: Equatable, Sendable {
        public let place: Place
        public let text: String
        public let button: Button
        public let inputEnabled: Bool   // 入力欄と送信を使えるか（**表の行ごとに、文・ボタンと一緒に決まる**。false は 1 の行 = PC が1台も無い（手順が隠れないように）と、3 の行 = 登録を外された、だけ）
        public let extra: Extra?
        public init(place: Place, text: String, button: Button, inputEnabled: Bool, extra: Extra? = nil) {
            self.place = place
            self.text = text
            self.button = button
            self.inputEnabled = inputEnabled
            self.extra = extra
        }
    }
    public static func resolve(_ input: Input) -> Result? {
        // 1: PC が1台も無い
        if input.machineName == nil {
            // 入力欄は無効（押すとキーボードが出て、手順が隠れる。PC を登録すると、有効に戻る）
            return Result(place: .center, text: "PC が登録されていません。設定で、PC を登録してください。", button: .openSettings, inputEnabled: false, extra: .pairingSteps)
        }
        // 2: 鍵の作り直しに失敗したまま
        if input.keyError {
            return Result(place: .center, text: "鍵を作れませんでした。設定で、もう一度作ってください。", button: .openSettings, inputEnabled: true)
        }
        // 3: 登録を外された（取り消しの印が先）。この行の間だけ入力欄を無効にする
        if input.lost == .revoked {
            return Result(place: .center, text: revokedText, button: .openSettings, inputEnabled: false)
        }
        // 4: 中継に入れなかった
        if input.lost == .unauthorized {
            return Result(place: .center, text: "中継に入れませんでした", button: .none, inputEnabled: true)
        }
        // 4a: 接続を準備できなかった
        if input.lost == .setupFailed {
            return Result(place: .center, text: "接続を準備できませんでした。設定で、PC を登録し直してください。", button: .openSettings, inputEnabled: true)
        }
        // 5: 表示できる大きさでない
        if !input.displayable {
            return Result(place: .center, text: "表示するには画面が小さすぎます", button: .none, inputEnabled: true)
        }
        let disconnected = input.auth == .disconnected || input.auth == .connecting
        let locked = input.auth == .headingsOnly || input.auth == .awaitingOperateOK
        // 6・7: 切れている
        if disconnected {
            if input.hasLastScreen {
                return Result(place: .banner, text: "回線が切れました · 再接続中（閲覧のみ）", button: .none, inputEnabled: true)
            }
            return Result(place: .center, text: "\(input.machineName ?? "") に接続しています…", button: .none, inputEnabled: true)
        }
        // 8・9: つながっていて鍵がかかっている
        if locked {
            if input.hasLastScreen {
                return Result(place: .banner, text: "再接続しました（閲覧のみ）", button: .resume, inputEnabled: true)
            }
            return Result(place: .center, text: "\(input.machineName ?? "") の画面は、顔・指紋で開くと出ます。", button: .unlock, inputEnabled: true)
        }
        // 10: 操作できて、画面が無く、手動で開く印が立っている（開く応答待ちと重なっていても、こちら）
        if input.manualReopenRequired && !input.canInput {
            return Result(place: .banner, text: "PC の画面が開いていません", button: .reopen, inputEnabled: true)
        }
        // 11: 操作できて、開く応答待ち
        if input.isOpening && !input.canInput {
            return Result(place: .placeholder, text: "画面を開いています…", button: .none, inputEnabled: true)
        }
        return nil
    }
    /// 行 3 の文（入力欄の案内も、この値で行 3 かを見分ける）
    static let revokedText = "この端末は PC の登録から外されています。もう一度登録してください"

    public static func inputPlaceholder(_ input: Input) -> String {   // 設計 6.7「入力欄の案内」。画面が無い間は、10 の行（manualReopenRequired）なら「「開き直す」を押すと、画面を開きます」、ほかは「画面を開いています…」
        if input.machineName == nil { return "PC を登録すると使えます" }   // 0台は、resolve の行 1 と同じ判定（つなぐ相手が無いので「再接続中」と言わない）
        if resolve(input)?.text == revokedText { return "登録し直すと使えます" }   // 登録を外された（行 3 と同じ値。待ってもつながらないので「再接続中」と言わない）
        if input.canInput { return "ここに打って Enter で送る（空で Enter は改行を送る）" }
        if input.auth == .disconnected || input.auth == .connecting { return "再接続中（送信できません）" }
        if input.auth == .headingsOnly || input.auth == .awaitingOperateOK { return "閲覧のみ（顔・指紋で操作再開すると送れます）" }
        if resolve(input)?.button == .reopen { return "「開き直す」を押すと、画面を開きます" }
        return "画面を開いています…"
    }
}
