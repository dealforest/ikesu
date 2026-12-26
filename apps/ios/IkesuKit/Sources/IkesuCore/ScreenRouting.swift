import IkesuProtocol
/// sequence の**キーが無い** error を、文で分ける（設計 7.6「キーが無い error の分け方」の表が正。bridge の文は internal/bridge/android/hub.go:1220-1223, 1374-1423, 1504, 1594-1596、registry.go:731-735）
public enum UnsequencedError: Equatable, Sendable {
    case operateRequired    // "operate required" → E11
    case operateRejected    // "operate rejected" → E12
    case laterNotFound      // "判断待ちが見つかりません"（later の返事）→ E14a
    case fileSaveFailed     // "保存できませんでした" で始まる・"ファイルが大きすぎます" → E14b
    case staleBeat          // "stale beat"（screen_open には beat が無いので、開く要求の返事ではない）→ 保存の知らせを待っているファイルがあれば「分からない」扱い（ScreenSession.fileReplyUnclear）、無ければ E15
    case permissionDenied   // "permission denied" → 保存の知らせを待っているファイルがあれば同じ「分からない」扱い、無ければ other と同じ（E14・E15）。**ただし、同じ接続で screen_opened が1回でも届いた後は（採用したかは問わない）、開く応答待ち・期限に触らない**（E15。判定は ScreenSession.hasOpened と、RelayLink の期限の決まり）
    case other              // 開く応答待ちがあれば E14、無ければ E15
    // 完全一致の行は、文が完全に一致したときだけ当たる（末尾の空白なども別の文）。前方一致は「保存できませんでした」だけ。
    public static func classify(message: String) -> UnsequencedError {
        switch message {
        case "operate required": return .operateRequired
        case "operate rejected": return .operateRejected
        case "判断待ちが見つかりません": return .laterNotFound
        case "ファイルが大きすぎます": return .fileSaveFailed
        case "stale beat": return .staleBeat
        case "permission denied": return .permissionDenied
        default:
            return message.hasPrefix("保存できませんでした") ? .fileSaveFailed : .other
        }
    }
}
public enum ScreenSendBlock: Equatable, Sendable { case none, disconnected, locked, screenNotOpen
    /// 利用者が打った・送ろうとしたのに送れなかったときの、一時の知らせの文（**文は、設計 6.7「一時の知らせ」の表の1か所**。ここに書き写さない。screenNotOpen と none の2つは、Android と文が違う = どの理由で送れなくても合う言い方にしてある）。none = 状態は送れるはずなのに、送る列に積めなかった
    public var failureText: String {
        switch self {
        case .disconnected: return "回線が切れています。再接続後に送り直してください"
        case .locked: return "閲覧のみです。顔・指紋で操作再開してから送ってください"
        case .screenNotOpen: return "PC の画面が開いていないので、送れませんでした"
        case .none: return "送信できませんでした。もう一度送ってください"
        }
    }
    public static let fileFailureText = "ファイルを送れませんでした"   // ファイル・写真を送れなかったときの文（その場で送れなかった = FileSendModel、預かった物を手放した = AppModel が ScreenSession.onHeldFileDropped で、の両方がこれを使う。**出す・消す決まりは、設計 6.7「エラーの帯」の表の「ファイル」の行の1か所**）
}
/// **大きさ（screen_resize）を PC へ送るかを、今の状態だけで決める、ただ1つの関数**（Kotlin の ScreenSizeGate は移さない。「送る予定」を、状態と別に持たない）
public enum ScreenSizing {
    /// **true = 画面がある・表示できる・見えている・今の大きさが分かっている・最後に送った大きさと違う、の全部**（lastSent が nil = 忘れている時も「違う」）。1つでも欠ければ false
    public static func shouldSend(hasScreen: Bool, displayable: Bool, visible: Bool, current: (cols: Int, rows: Int)?, lastSent: (cols: Int, rows: Int)?) -> Bool {
        guard hasScreen, displayable, visible, let current else { return false }
        guard let lastSent else { return true }   // 忘れている = 違う
        return lastSent.cols != current.cols || lastSent.rows != current.rows
    }
}
/// K/ScreenActivity.kt:36-88 の規則のうち、iOS で使う2つ。Kotlin の screenId < 0（画面が無い）は、ここでは nil。**Kotlin の screenRoute・shouldOpenOnSize・terminalReplyMessageType は、移さない**（届いた通の照合は、設計 7.6 の照合の表 = ScreenSession が持つ。Kotlin の規則は「捨てる」の印を知らない）
public enum ScreenRouting {
    /// 届いた通の画面の番号（`screen`）。**読めるのは整数（小数部 0 の小数も可）だけ**。無い・文字列・小数は nil。
    /// ScreenSession.handle（画面の照合）と RelayLink の期限（screen_opened を見たかどうか）は、この1つの読み方を使う
    public static func screenNumber(_ message: JSONValue) -> Int64? {
        message["screen"]?.intValue
    }
    public static func sendBlock(connected: Bool, operable: Bool, screenId: Int?) -> ScreenSendBlock {   // Kotlin の screenSendBlock。**送れなかった理由を求める入口の全部が、screenId に渡すのは、ScreenSession.currentTarget()?.screenId**（nil = 画面が無い扱い。表示できない大きさ（E24）の間は、画面が開いたままでも送り先が無いので nil → .screenNotOpen。ScreenSession.screenId を直接渡さない）
        if !connected { return .disconnected }
        if !operable { return .locked }
        if screenId == nil { return .screenNotOpen }
        return .none
    }
    public static func headerLabel(base: String, sourceCount: Int) -> String {   // Kotlin の formatScreenHeaderLabel
        sourceCount >= 2 ? "\(base) ▾" : base
    }
}
