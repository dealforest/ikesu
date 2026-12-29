import Foundation
import IkesuCore
import Observation
import IkesuProtocol
import IkesuLink

public enum DeviceKey: Equatable, Sendable { case line(String), failed(String) }   // 設定の「この端末の鍵」の所に出す物。line = 鍵の1行、failed = 作れなかった理由の文
/// 設定の画面の状態（PC の一覧・削除の確認・この端末の鍵の1行・貼り付けでの追加）。設計 6.7・7.4・7.6
@MainActor @Observable public final class SettingsModel: LockSweeping {
    public struct Row: Equatable, Identifiable, Sendable { public let id: String; public let name: String; public let fingerprint: String; public let status: String }
    public enum PasteResult: Equatable, Sendable { case none, invalid(String), confirm(Machine, fingerprint: String) }
    public struct RemovalPrompt: Equatable, Sendable { public let id: String; public let title: String; public let message: String }   // 「<名前> を外しますか？」と「この端末から <名前> の登録を消します。PC 側の登録も外すには、PC で devices と revoke を実行してください。」。ボタンは「外す」「やめる」

    // 強い参照でよい: AppModel と、このモデルは、どちらもアプリの終わりまで生きる（register で互いに持ち合うので、試験の中でも解放されない）
    @ObservationIgnored let app: AppModel
    /// 「もう一度」の番号。進めると、画面が鍵の1行を読み直す（鍵そのものは変えない）
    private var keyRevision = 0

    /// 文字の大きさ（見える値）。端末へは入れない。閉じた時に TerminalInteractionModel.applySavedTextSize が当てる（U13 の a）
    public private(set) var terminalFontSize: Double = 13
    /// 「確かめてから送る」（声の入力）。入の時は、認識した文字を PC へ打たず、入力欄の末尾に足す。既定は切（U9）
    public private(set) var voiceConfirmFirst = false
    /// 保存の鍵（1 = 入、無い・0 = 切）。声の止めた時に、VoiceModel がここから読んで、その録音に固定する
    public static let voiceConfirmFirstKey = "voiceConfirmFirst"
    public static func savedVoiceConfirmFirst(_ prefs: any PreferencesStoring) -> Bool { prefs.double(voiceConfirmFirstKey) == 1 }

    public init(app: AppModel) {
        self.app = app
        // 全部の保存されるプロパティが入ってから、自分を登録する（作る側・試験は呼ばない）
        app.register(self)
        reloadTerminalFontSize()
        voiceConfirmFirst = Self.savedVoiceConfirmFirst(app.deps.preferences)
    }
    /// 「確かめてから送る」を切り替えて、保存する（次に止めた録音から効く。今の録音は、止めた時の値のまま）
    public func setVoiceConfirmFirst(_ on: Bool) {
        voiceConfirmFirst = on
        app.deps.preferences.set(on ? 1 : 0, Self.voiceConfirmFirstKey)
    }

    /// 保存値を読み直す（設定を開いた時）
    public func reloadTerminalFontSize() {
        terminalFontSize = TerminalInteractionModel.savedTextSize(app.deps.preferences)
    }
    /// 「−」「＋」: 7〜28 に丸めて、保存する。端末へは入れない
    public func stepFont(by delta: Double) {
        setTerminalFontSize(TerminalGeometry.clampFont(terminalFontSize + delta))
    }
    /// 「標準に戻す」: 13 に戻して、保存する。端末へは入れない
    public func resetFont() {
        setTerminalFontSize(13)
    }
    private func setTerminalFontSize(_ size: Double) {
        terminalFontSize = size
        app.deps.preferences.set(size, TerminalInteractionModel.fontKey)
    }

    /// PC の一覧（今の登録の順）。状態の文は、接続の状態から毎回出す（保存しない）
    public var rows: [Row] {
        app.machines.map { m in
            Row(id: m.id, name: m.name, fingerprint: pcFingerprint(bridge: m.bridge) ?? "指紋を読めません",
                status: Self.statusText(app.connections.sources[m.id]?.auth))
        }
    }
    /// 外す前の確認。まだ消さない。ほかの確認が出ていれば、その中身は今の id で置き換える
    public private(set) var removal: RemovalPrompt?
    public func askRemove(id: String) {   // 確認を出す（まだ消さない）
        guard let m = app.machines.first(where: { $0.id == id }) else { return }
        error = nil
        removal = RemovalPrompt(id: id, title: "\(m.name) を外しますか？",
                                message: "この端末から \(m.name) の登録を消します。PC 側の登録も外すには、PC で devices と revoke を実行してください。" + sameNameLine(m))
    }
    /// 同じ名前の PC がほかにある時だけ、外す PC の指紋を1行足す（見分けて、正しい方を外すため）
    private func sameNameLine(_ m: Machine) -> String {
        guard app.machines.filter({ $0.name == m.name }).count > 1 else { return "" }
        return "\n鍵の指紋: \(pcFingerprint(bridge: m.bridge) ?? "指紋を読めません")"
    }
    public func cancelRemove() { removal = nil }                     // 「やめる」。何も変わらない
    public func confirmRemove() {                                    // 「外す」。app.removeMachine。投げたら error に「PC の一覧を保存できませんでした。もう一度試してください」
        guard let r = removal else { return }
        removal = nil
        error = nil
        do { try app.removeMachine(id: r.id) } catch { self.error = Self.saveFailedText }
    }
    /// PC の並び順を替える（一覧の長押し・「上へ／下へ」）。失敗は、外す時と同じ文を error に出す
    public func moveMachines(fromOffsets: IndexSet, toOffset: Int) {
        error = nil
        do { try app.moveMachines(fromOffsets: fromOffsets, toOffset: toOffset) } catch { self.error = Self.saveFailedText }
    }
    /// 保存できなかったときの文（削除・貼り付けでの追加・並べ替え）。次の操作で消す
    public private(set) var error: String?
    /// PC の一覧（PC の画面の一覧）を開いた時に、前に出ていた保存の文を消す（開いてからの失敗だけを、その一覧に出す）
    public func clearError() { error = nil }

    /// 鍵の1行（設計 7.4「操作用の鍵の状態と出来事」の表の「設定で鍵の1行を出す」の行が正）。**1回の取得で、行か、失敗の文かの、どちらかになる**。**覚えずに、読まれた時に決める**（画面の描画の中で、状態を書かない。画面は ui を直接読まない）。
    /// app.ui.keyError があれば、取りに行かずに .failed(その文)。無ければ、1回だけ取りに行き（操作用の公開鍵と Noise の鍵）、どちらが投げても .failed（OperateKeyFailure.notEnrolled は「設定アプリで Face ID / Touch ID を登録してください」、ほかは「鍵を作れませんでした。もう一度」）
    public var deviceKey: DeviceKey {
        _ = keyRevision   // 「もう一度」で読み直させる（この値を読むと、画面がこの計算をやり直す）
        if let text = app.ui.keyError { return .failed(text) }
        let spki: Data
        do {
            spki = try app.deps.operateKey.publicSPKI()
        } catch let failure as OperateKeyFailure {
            return .failed(operateKeyFailureText(failure))
        } catch {
            return .failed(keyFailedText)
        }
        do {
            return .line(try app.identity.deviceLine(name: app.deps.deviceName, operateSPKI: spki))
        } catch {
            return .failed(keyFailedText)
        }
    }
    /// 「もう一度」。**app.ui.keyError があれば regenerateKey() と同じ。無ければ、鍵は変えずに、鍵の1行を読み直させるだけ**（読み直させるための番号を1つ進める = 画面が deviceKey を読み直す）。文の比較で選ばない
    public func retryKey() {
        if app.ui.keyError != nil {
            regenerateKey()
        } else {
            keyRevision += 1
        }
    }
    /// この端末の鍵の指紋（DeviceIdentity.fingerprint）。鍵の1行と並べて出す（PC が出す指紋と同じなら、途中で差し替えられていない。K/MainActivity.kt:777-779）。投げたら nil
    public func deviceFingerprint() -> String? { try? app.identity.fingerprint() }

    /// **貼り付けの欄の文字（原文）。画面の TextField は、これに直接つなぐ**（画面の @State に持たない。中継の鍵が入った文字なので、③ = sweep(.all) で、paste と一緒に空にする）。
    /// 空にするのは: 追加できた時（confirmPasted が成功）・sweep(.all)。**残すのは: 断られた時（.invalid）・取り消した時・保存に失敗した時**（直して、もう一度「追加」を押せる）
    public var linkText: String = ""
    public private(set) var paste: PasteResult = .none
    public func pasted(_ text: String) {   // 「追加」が呼ぶ（画面は linkText を渡す）。ManualLink.parse が投げたら .invalid(ParseRejection.message)
        error = nil
        do {
            let m = try ManualLink.parse(text, policy: app.deps.urlPolicy, newId: app.deps.newId())
            guard let fingerprint = pcFingerprint(bridge: m.bridge) else {
                paste = .invalid("接続情報の中身の長さが合いません")
                return
            }
            paste = .confirm(m, fingerprint: fingerprint)
        } catch let rejection as ParseRejection {
            paste = .invalid(rejection.message)
        } catch {
            paste = .invalid("ikesu の接続情報ではありません")
        }
    }
    public func confirmPasted() {   // app.addMachine。**成功しても投げても、paste を .none に戻す**（確認は閉じる）。投げたら error に同じ文を入れる（貼った文字は画面の欄に残っているので、もう一度「追加」を押せる）
        guard case .confirm(let m, _) = paste else { return }
        error = nil
        do {
            try app.addMachine(m)
            linkText = ""
        } catch {
            self.error = Self.saveFailedText
        }
        paste = .none
    }
    public func cancelPasted() {   // **貼り付けの確認を取り消す、ただ1つの入口**（「いいえ」・確認が閉じた知らせ = Binding.presented の closed）。paste を .none に戻す。.confirm でなければ何もしない
        guard case .confirm = paste else { return }
        paste = .none
    }

    /// 「鍵を作り直す」を押した後の確認（出している間は true）。全部の PC の登録が使えなくなり、取り消せないので、押しただけでは作り直さない
    public private(set) var confirmsRegenerate = false
    public func askRegenerate() { confirmsRegenerate = true }       // 確認を出す（まだ作り直さない）
    public func cancelRegenerate() { confirmsRegenerate = false }   // 「やめる」・確認が閉じた知らせ。何も変わらない
    public func confirmRegenerate() {                               // 「作り直す」。確認を出していなければ、何もしない
        guard confirmsRegenerate else { return }
        confirmsRegenerate = false
        regenerateKey()
    }

    /// 鍵を作り直す（確認の後と、失敗したままの「もう一度」から）。app.regenerateOperateKey()（失敗は ui.keyError に入る）。読み直させるために番号も進める
    public func regenerateKey() {
        app.regenerateOperateKey()
        keyRevision += 1
    }

    /// 設計 7.6 の片付けの表の、このクラスの行。③（.all）だけ: 貼った文字・確認・外すの確認・鍵を作り直す確認を消す。①②は触らない（欄の文字は残る）。PC の一覧・保存の文は、どれでも残す
    public func sweep(_ scope: SweepScope) {
        guard case .all = scope else { return }
        paste = .none
        linkText = ""
        removal = nil
        confirmsRegenerate = false
    }

    // MARK: internal

    private static let saveFailedText = "PC の一覧を保存できませんでした。もう一度試してください"

    /// 状態の文（設計 6.7「PC の行の状態」）。切れている・つなぎ中は「未接続」
    static func statusText(_ auth: AuthState?) -> String {
        switch auth {
        case nil, .disconnected?, .connecting?: return "未接続"
        case .headingsOnly?, .awaitingOperateOK?: return "接続中・顔と指紋で開く前"
        case .operable?: return "接続中・操作できる"
        }
    }
}

/// 鍵を作れなかった理由の文（設計 6.7「鍵を作れない」の2行）
func operateKeyFailureText(_ failure: OperateKeyFailure) -> String {
    failure == .notEnrolled ? "設定アプリで Face ID / Touch ID を登録してください" : keyFailedText
}

/// 鍵を作れなかった（ほか）の文
let keyFailedText = "鍵を作れませんでした。もう一度"

/// PC の指紋（登録の確認・PC の行に出す）。PC の鍵（bridge）の SHA-256 の先頭8バイト。読めなければ nil
func pcFingerprint(bridge: String) -> String? {
    B64.urlDecode(bridge).map(RelayMath.fingerprint)
}
