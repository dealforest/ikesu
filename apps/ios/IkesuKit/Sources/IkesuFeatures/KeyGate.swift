/// 外付けキーを止める間と、PC へ送るかの式を、値だけで決める（画面と部品は、この2つを呼ぶだけ）。
/// 試験は、OverlayHost.resolve → stops → sends の順に値を入れて見る（KeyGateTests）。
public enum KeyGate {
    /// キーを止める間（上に何かが出ている）。ScreenView の presenting はこれを呼ぶだけにする
    public static func stops(overlayHost: OverlayHost, viewerHasContent: Bool) -> Bool {
        overlayHost != .root || viewerHasContent
    }

    /// PC へ送るか（操作できる・止める間でない・利用者が端末を選んでいる、の3つ）。HardwareKeyController の sendsToTerminal はこれを呼ぶだけにする
    public static func sends(screenOperable: Bool, stops: Bool, terminalChosen: Bool) -> Bool {
        KeyFocusPolicy.shouldCaptureHardwareKeys(screenOperable: screenOperable, presenting: stops) && terminalChosen
    }
}
