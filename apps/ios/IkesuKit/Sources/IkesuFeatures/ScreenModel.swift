import Foundation
import Observation
import IkesuCore
import IkesuLink
@MainActor @Observable public final class ScreenModel {   // 片付け（sweep）で消す物を持たないので、LockSweeping ではない
    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private var terminalVisible = true   // 端末が見えているか（最後に知らせた値。初めは ScreenSession と同じ true）
    public init(app: AppModel) { self.app = app }
    public var status: ScreenStatus.Result? { ScreenStatus.resolve(statusInput) }
    public var inputPlaceholder: String { ScreenStatus.inputPlaceholder(statusInput) }
    /// 入力欄と送信を使えるか。**status?.inputEnabled ?? true を返すだけ**（条件を、ここで組み立て直さない）。false は、status が設計 6.7 の表の 1 の行（PC が1台も無い）と 3 の行（登録を外された）の間だけ（ほかの全部の行と、何も出していない時は true: 5 の行 = 小さすぎる、でも true: 無効にするとキーボードが閉じ、広さが戻ってまた開く、をくり返す）（出したまま無効にする。隠さない）。ふつうの切断・鍵・開く応答待ち・小さすぎる、では true（打った文字は残る。Enter で送れなかった時の知らせは、設計 6.7 の「送れなかった時の知らせと認証」の表）
    public var inputFieldEnabled: Bool { status?.inputEnabled ?? true }
    public var machineName: String { // 最後の画面を残して帯を出している間（設計 6.7 の表の 6・8 の行）は「<PC の名前>（閲覧のみ）」。中央に文を出している間は、読む画面が無いので名前だけ（K/ScreenActivity.kt:285-300）
        guard let app, let src = app.screen.source, let source = app.connections.sources[src] else { return "" }
        return source.machine.name + (source.auth != .operable && status?.place == .banner ? "（閲覧のみ）" : "")
    }
    public struct MachineChoice: Equatable, Identifiable, Sendable { public let id: String; public let name: String; public let label: String; public let isCurrent: Bool; public let state: String; public let count: Int?; public let fingerprint: String? }   // isCurrent = 今見ている PC（一覧で印を付ける）。count = その PC の判断待ちの数（つながっていない PC は nil）。fingerprint = 同じ名前の PC がほかにある時だけ、その PC の指紋（見分けるため）。ほかは nil
    public var machineChoices: [MachineChoice] { // 上の帯の一覧。つながっていない PC は「<名前>（未接続）」。「設定」は一覧（PC の一覧のシート）の題の帯の右上に出し、台数に関係なく出る（この配列には入れない。0台・1台でも名前を押すと一覧が出る。K/ScreenActivity.kt:346-360）
        guard let app else { return [] }
        let sameNames = Dictionary(grouping: app.machines, by: \.name).filter { $0.value.count > 1 }.keys
        return app.machines.map { m in
            let auth = app.connections.sources[m.id]?.auth
            let connected: Bool
            switch auth {
            case .headingsOnly?, .awaitingOperateOK?, .operable?: connected = true
            case .disconnected?, .connecting?, nil: connected = false
            }
            let count = connected ? app.store.items.filter { $0.source == m.id }.count : nil
            let fingerprint = sameNames.contains(m.name) ? (pcFingerprint(bridge: m.bridge) ?? "指紋を読めません") : nil
            return MachineChoice(id: m.id, name: m.name, label: connected ? m.name : "\(m.name)（未接続）", isCurrent: m.id == app.screen.source, state: Self.stateText(auth), count: count, fingerprint: fingerprint)
        }
    }
    public var spaceName: String { // スペース名。最後の画面（panes）は残しても、画面の番号が無い間は空（表示だけを空にする）
        guard let app, app.screen.screenId != nil else { return "" }
        return app.screen.panes?.space ?? ""
    }
    /// 一覧の行の2段目に出す、つながり方の文（設計 6.7「PC の行の状態」）。切れている・つなぎ中は「未接続」
    static func stateText(_ auth: AuthState?) -> String {
        switch auth {
        case nil, .disconnected?, .connecting?: return "未接続"
        case .headingsOnly?, .awaitingOperateOK?: return "顔と指紋で開く前"
        case .operable?: return "操作できる"
        }
    }
    /// 上の帯に出すスペース名。幅の狭い画面では、PC がすぐ下の行に同じ名前を描くので、出さない（読み上げは ≡ の値で言う）
    public var barSpaceName: String {
        guard let app, app.ui.compactWidth, let cols = app.screen.panes?.size.cols, cols > 0, cols <= TerminalPaneLayout.phoneCols else { return spaceName }
        return ""
    }
    /// PC のスペースの一覧が開いていて、下の入力欄の代わりに「PC」「設定」を出すか（幅の狭い時だけ）。
    /// 状態の文が出ている間・送れない間は出さない（文とボタンと、送り直しの口を隠さない）
    public var spacesShown: Bool {
        guard let app, app.ui.compactWidth, app.screen.spacesOpen else { return false }
        return screenOperable && status == nil
    }
    /// PC の名前だけ（「（閲覧のみ）」を付けない）
    public var plainMachineName: String { app?.screen.source.flatMap { app?.connections.sources[$0]?.machine.name } ?? "" }
    public var decisionCount: Int { app?.store.items.count ?? 0 }   // 全部の PC の合計（鍵がかかっていて見出しだけのものも数える）
    public var screenOperable: Bool { // 操作できて、表示できる大きさで、画面の番号がある（KeyFocusPolicy の screenOperable に渡す）。画面が開いていない間は false
        // 入力を受けられる（メニュー・ダイアログ・応答待ちの間は受けない）。受けない間は、送り先の文も「オフ」になる
        guard let app, app.screen.source != nil, app.screen.screenId != nil else { return false }
        return app.screen.displayable && app.screen.currentTarget() != nil && app.screen.acceptsUserInput
    }
    /// 状態の文のボタン（設計 6.7 の表の「ボタン」の列）を押した。「顔・指紋で開く」と「顔・指紋で操作再開」は、文が違うだけで同じ動き
    public func statusTapped(_ button: ScreenStatus.Button) {
        switch button {
        case .openSettings: app?.openSettings()
        case .addMachine: app?.openAddMachine()
        case .unlock, .resume: app?.unlockTapped()
        case .reopen: reopenTapped()
        case .none: break
        }
    }
    public func menuTapped() { // ≡ = F12（送れなかった時は、設計 6.7 の「送れなかった時の知らせと認証」の表の、≡ の行）
        guard let app, let f12 = KeyBytes.code(.f(12), mods: [], cursorApp: false) else { return }
        if app.screen.input(f12) == .failed { app.sendFailed() }
    }
    public func reopenTapped() { app?.screen.reopen() }   // 帯は、開けた時に AppModel が消す。ここでは消さない
    /// パネルを出している・いないと、幅が狭い・広いの、どちらが変わっても呼ぶ（初めに1回も）。shown && compactWidth（パネルがシートで端末を隠している）の間は setTerminalVisible(false)、そうでなければ true。値が前と同じなら何もしない。app.ui.compactWidth にも入れる
    public func panelLayoutChanged(shown: Bool, compactWidth: Bool) {
        guard let app else { return }
        app.ui.compactWidth = compactWidth
        let visible = !(shown && compactWidth)
        guard visible != terminalVisible else { return }
        terminalVisible = visible
        app.setTerminalVisible(visible)
    }
    public func screenSheetChanged(shown: Bool) { app?.ui.screenSheet = shown }   // PC の画面が自分のシートを出した・閉じた。app.ui.screenSheet に入れる（ScreenView が、自分のシートの出ている・いないを1つの値にまとめて渡す）

    // MARK: 内部

    /// 表の入力（3つの値は、別々に作る）
    private var statusInput: ScreenStatus.Input {
        guard let app else {
            return ScreenStatus.Input(machineName: nil, keyError: false, auth: .disconnected, lost: .none, isOpening: false,
                                      canInput: false, hasLastScreen: false, displayable: true, manualReopenRequired: false)
        }
        let src = app.screen.source
        let source = src.flatMap { app.connections.sources[$0] }
        let lost: ScreenStatus.Lost
        if let source {
            if source.revoked {
                lost = .revoked
            } else {
                switch source.lastClose {
                case .unauthorized?: lost = .unauthorized
                case .setupFailed?: lost = .setupFailed
                default: lost = .other
                }
            }
        } else {
            lost = .none
        }
        return ScreenStatus.Input(
            machineName: app.machines.isEmpty ? nil : (source?.machine.name ?? ""),
            keyError: app.ui.keyError != nil,
            auth: ScreenStatus.Auth(source?.auth ?? .disconnected),
            lost: lost,
            isOpening: src.map { app.screen.isOpening(source: $0) } ?? false,
            canInput: app.screen.currentTarget() != nil && app.screen.screenId != nil,
            hasLastScreen: app.screen.hasLastScreen,
            displayable: app.screen.displayable,
            manualReopenRequired: app.screen.manualReopenRequired)
    }
}

extension ScreenStatus.Auth {
    init(_ auth: AuthState) {
        switch auth {
        case .disconnected: self = .disconnected
        case .connecting: self = .connecting
        case .headingsOnly: self = .headingsOnly
        case .awaitingOperateOK: self = .awaitingOperateOK
        case .operable: self = .operable
        }
    }
}

extension AppModel {
    /// 送れなかった理由（送り先の画面の番号は、currentTarget() のものだけ。表示できない大きさの間は nil = 画面が無い扱い）
    func screenSendBlock() -> ScreenSendBlock {
        let auth = screen.source.flatMap { connections.sources[$0]?.auth } ?? .disconnected
        let connected = auth != .disconnected && auth != .connecting
        return ScreenRouting.sendBlock(connected: connected, operable: auth == .operable, screenId: screen.currentTarget()?.screenId)
    }
    /// 送れなかった時の知らせと、認証（入力欄の Return・≡・追加のキーの最初の1打の入口）。
    /// 認証を始めるのは、**見ている PC に鍵がかかっている時だけ**（切れた・画面が無いのに始めると、鍵のかかった別の PC の認証が出る）
    func sendFailed() {
        let block = screenSendBlock()
        showToast(block.failureText)
        if block == .locked { unlockTapped() }
    }
}
