/// 外付けキーを止める間と、PC へ送るかの式を、値だけで決める（画面と部品は、この2つを呼ぶだけ）。
/// 試験は、OverlayHost.resolve → stops → sends の順に値を入れて見る（KeyGateTests）。
public enum KeyGate {
    /// キーを止める間（上に何かが出ている・写真などを選ぶ依頼を預かっていて、選ぶ画面をまだ出していない）。ScreenView の presenting はこれを呼ぶだけにする。
    /// pickPending は、ここだけに入れる（選ぶ画面を出すかの判断や、待ちを解く判断には入れない = 入れると、選ぶ画面が出なくなる）
    public static func stops(overlayHost: OverlayHost, viewerHasContent: Bool, pickPending: Bool, popupShown: Bool) -> Bool {
        overlayHost != .root || viewerHasContent || pickPending || popupShown   // popupShown: PC の帯の長押しで出す小さな一覧（出している間は、外付けキーを PC へ送らない）
    }

    /// PC へ送るか（操作できる・止める間でない・利用者が端末を選んでいる、の3つ）。HardwareKeyController の sendsToTerminal はこれを呼ぶだけにする
    public static func sends(screenOperable: Bool, stops: Bool, terminalChosen: Bool) -> Bool {
        KeyFocusPolicy.shouldCaptureHardwareKeys(screenOperable: screenOperable, presenting: stops) && terminalChosen
    }

    /// キーの送り先の文（U13 の b）。送る時は PC 名、送らない時は「端末への直接入力はオフ」。止まっているのは端末へ直に打つ道だけ（入力欄の Return などは PC へ届くので、「PC へのキーは停止中」とは言わない）
    public static func label(sends: Bool, machineName: String) -> String {
        sends ? "外付けキー → \(machineName)" : "端末への直接入力はオフ"
    }
    /// 読み上げの文（U13 の b）。「→」は読みにくいので、送る時は「送り先は PC 名」と言う。文は、ここで組み立てる（画面では組み立てない）
    public static func spokenLabel(sends: Bool, machineName: String) -> String {
        sends ? "外付けキーの送り先は \(machineName)" : "端末への直接入力はオフ"
    }
}
