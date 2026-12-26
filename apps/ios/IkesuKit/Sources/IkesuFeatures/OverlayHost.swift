/// 重ねて出すもの（ビューア・取得中の表示・一時の知らせ）を、どの画面から出すか。**いつも、ちょうど1つ**（設計 6.1「重ねて出すものの置き場所」）。
/// シートが出ている間に、その下の画面から出すと、**シートと入れ替わって**出る（シートの印が false に戻り、閉じてもシートは戻らない。iOS 27 の iPhone と iPad で親が測った）。
/// 読んでいた詳細に戻れなくなるので、いちばん上のシートの中身から出す（中身から出したものは、シートの上に重なり、閉じるとシートが残る）
public enum OverlayHost: Equatable, Sendable {
    case root        // シートが無い。RootView から出す
    case panel       // 判断待ちのパネルがシートで出ている（幅が狭い）。パネルの中身から出す
    case settings    // 設定のシートが出ている。設定の中身から出す
    case waiting     // PC の画面が自分のシート（設計 6.1 の「待つ」の行の物）を出している。閉じるまで待つ（閉じたら root）
    /// 純粋な関数。上から順に: showSettings → settings、**pickerShown → waiting**（写真・カメラ・書類を選ぶ画面。**狭い幅のパネルより先** = パネルの中の添付の写真を選んでいる間も待つ）、showDecisions && compactWidth → panel、screenSheet → waiting、ほか → root
    public static func resolve(showSettings: Bool, pickerShown: Bool, showDecisions: Bool, compactWidth: Bool, screenSheet: Bool) -> OverlayHost {
        if showSettings { return .settings }
        if pickerShown { return .waiting }
        if showDecisions && compactWidth { return .panel }
        if screenSheet { return .waiting }
        return .root
    }
}
