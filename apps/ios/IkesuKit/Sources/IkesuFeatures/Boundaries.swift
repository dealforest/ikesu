import Foundation
import IkesuProtocol
import IkesuCore
import IkesuLink
// OperateSigning と LinkMaking は IkesuLink にある。ここでは宣言し直さない
public protocol SecretStoring { func read(_ key: String) throws -> Data?; func write(_ key: String, _ value: Data) throws; func delete(_ key: String) throws }   // **delete は、項目が無い時は成功**（投げない。作り直しで書けなかった後は項目が無いので、投げると「もう一度」が毎回失敗する。正は、ここ）
/// 鍵を作れなかった理由。notEnrolled = 端末に顔・指紋が登録されていない（LAContext.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics) が biometryNotEnrolled）→ 文は「設定アプリで Face ID / Touch ID を登録してください」。failed = ほか →「鍵を作れませんでした。もう一度」
public enum OperateKeyFailure: Error, Equatable, Sendable { case notEnrolled, failed }
public protocol OperateKeyProviding { func publicSPKI() throws -> Data; func signer() -> any OperateSigning; func reset() throws; var exists: Bool { get }; func existingSPKI() -> Data? }   // publicSPKI(): 鍵が無ければ作ってから返し、あれば読んで返す（いつ呼ぶかは、設計 7.4「操作用の鍵の状態と出来事」の表）。作れなければ・読めなければ投げる。exists は作らずに答える。**existingSPKI(): 作らず・投げずに、今ある鍵の公開鍵を返す（無い・読めない時は nil）。使うのは、登録を保存する直前の確認だけ**。**鍵を読めない時（Keychain の読み取りが投げた）の、4つの口の意味は、設計 7.4 の表の下の1か所**。publicSPKI・reset が投げるのは OperateKeyFailure
/// load: ファイルが無ければ空。読めない・壊れているときは投げる（空として進まない。ファイルには触らない）。
/// save: 一時ファイルに書いてから、原子的に置き換える。失敗したら、元のファイルはそのまま（どの時点で止まっても、元か新しい方のどちらかが丸ごとある）。
/// preserveUnreadable: 今あるファイルを、保護付きで別の名前（1つだけ）へ**コピー**する（元は動かさない。前のコピーがあれば置き換える）。コピーできなければ投げる
public protocol MachinePersisting { func load() throws -> [Machine]; func save(_ machines: [Machine]) throws; func preserveUnreadable() throws }
public enum CaptureState: Equatable, Sendable { case unknown, inactive, active }   // 収録・ミラーリングの状態。unknown は「まだ受けていない・OS が不明と言っている・知らない値」。覆いを外してよいのは inactive のときだけ
public protocol PreferencesStoring { func double(_ key: String) -> Double?; func set(_ value: Double, _ key: String) }
@MainActor public protocol PathMonitoring: AnyObject { var onChange: ((Bool) -> Void)? { get set }; func start(); func stop() }   // 回線の監視。onChange は、回線が使える（true）・使えない（false）を、知らせが来るたびに渡す（同じ値が続いてもよい。変わり目の判定は AppModel がする）
@MainActor public protocol BackgroundTasking { func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int; func end(_ id: Int) }
@MainActor public protocol PasteboardAccessing { var string: String? { get }; func setString(_ s: String) }
@MainActor public protocol URLOpening { func open(_ url: URL) }
@MainActor public protocol PrivacyCovering: AnyObject { func show(message: String?); func hide(); var isShown: Bool { get } }   // 覆いの窓（設計 7.1）
public enum QRReadiness: Equatable, Sendable { case ready, unsupported, denied }
/// prepare: 読み取りを始める前の準備。カメラの許可がまだなら、ここで求める（AVCaptureDevice.requestAccess(for: .video)）。ready = 使える、unsupported = この端末では読み取れない、denied = 許可されていない（画面が、設定アプリを開くボタンを出す）。
/// **読み取り1回 = start から stop まで**。実装は、前の回の知らせ（文字・失敗）を、stop の後・次の start の後に届けない（受ける側の PairingModel も、番号で捨てる）。
/// start: 読み取りを始めるように頼む（**投げない**）。**始められなかった・始めた後に使えなくなった、は onFailure の1つ**（どちらも1回。start の中から同期で呼んでもよい）。onText も、start の中から同期で呼ばれることがある。stop: 止める。**start より後・カメラの画面が出るより前に stop が来ていたら、始めない**
@MainActor public protocol QRScanning: AnyObject { func prepare() async -> QRReadiness; func start(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void); func stop() }
public enum SpeechFailure: Error, Equatable, Sendable { case noAudio, failed(String) }   // noAudio = 録音できなかった（「録音できませんでした」）。failed = 文字起こしの失敗（文があればそれ、無ければ「文字起こしに失敗しました」）
/// requestAccess: マイクと音声認識の許可だけを求めて待つ（**録音装置には触らない**。許可済みならすぐ true）。start: **同期**。録音を始める（録音装置を動かすのは、ここだけ）。始められなければ SpeechFailure を投げる。**投げる前に、cancel() と同じ片付け（その呼び出しで付けた tap・エンジン・認識の要求・音声セッション）を済ませる**（失敗した後に、もう一度 start() を呼べる。呼ぶ側は、start() が投げた後に cancel() を呼ばない）。
/// stop: 録音を止めて文字にする。空の文字 = 聞き取れなかった（「声を聞き取れませんでした」）。失敗は SpeechFailure を投げる。cancel: 今の録音を止めて捨てる（**呼ぶのは、今の録音の持ち主の道だけ**。古い開始の後始末では呼ばない）
@MainActor public protocol SpeechRecognizing: AnyObject { var isAvailable: Bool { get }; func requestAccess() async -> Bool; func start() throws; func stop() async throws -> String; func cancel() }
@MainActor public protocol TerminalRendering: AnyObject {
    func feed(_ data: Data)
    func reset()
    var hasWaitingOutput: Bool { get }   // 受けたが、まだ画面に出していない物があるか（重い出力は小分けに出す）。ある間の snapshot は、最後に受けた合図（ペインの範囲）より古い
    var outputOverflowed: Bool { get }   // 溜まった量が上限を超えて、全部捨てた。reset まで、受けた物を出さない
    func snapshot() -> TerminalScreenData
    var fontSize: Double { get set }
    var cellSize: (width: Double, height: Double) { get }
    var gridSize: (cols: Int, rows: Int) { get }   // 今の列・行（狭すぎて画面を出さない間も）。最初の配置の前は 0
    var cursorKeysApplicationMode: Bool { get }   // KeyBytes.code の cursorApp に渡す
    var onReply: ((Data) -> Void)? { get set }
    var onSize: ((Int, Int) -> Void)? { get set }
    var onCellSize: ((Int, Int) -> Void)? { get set }
    var onDisplayable: ((Bool) -> Void)? { get set }
}
@MainActor public protocol LockSweeping: AnyObject { func sweep(_ scope: SweepScope) }   // 各モデルが実装する
@MainActor public protocol SelectionObserving: AnyObject { func selectedMachineChanged(to source: String?) }   // 今見ている PC が替わった（設計 7.6 の組み合わせの表の コ）。実装するのは VoiceModel（録音を取り消す）と TerminalInteractionModel（長押しのメニューとペインの文字を消す）と InputLineModel（打ちかけの文字を消す）と ExtraKeysModel（押し続け・吹き出しを止める）。メディアの取得を止めるのは AppModel が自分で行う OperateSigning と LinkMaking は IkesuLink に宣言してある。ここでは宣言し直さず、import IkesuLink して使う
/// 判断待ちの一覧が変わった（.decisionsChanged）・回答の結果を受け入れた、のどちらの後でも、Coordinator が同じこの1つを呼ぶ。実装するのは DecisionsPanelModel だけ。answered は、受け入れた結果が .answered のときだけ true
/// パネルの開閉（panelShownChanged）は、AppModel.setDecisionsShown と openSettings が、ui.showDecisions の値が実際に変わったときだけ呼ぶ（幅の変化では呼ばない）
@MainActor public protocol DecisionsObserving: AnyObject { func decisionsOrAnswersChanged(answered: Bool); func panelShownChanged(_ shown: Bool) }
/// 利用者が詳細を離れた（一覧へ戻る・別の詳細を開く・パネルを閉じる・設定へ移る）。DecisionsPanelModel が、詳細を閉じる・替える1か所から app.detailLeft を呼ぶ。実装するのは VoiceModel（その判断待ちの準備中・録音中なら止めて捨てる）。片付け（sweep）では呼ばない
/// commentClosed は、開いている詳細が、コメントを書けない物になった（新しい一覧で allow_text が false になった・見出しだけになった）。🎤 が消えて止められなくなるので、DecisionsPanelModel が、一覧が変わるたびに見て呼ぶ
@MainActor public protocol DetailObserving: AnyObject { func detailLeft(decisionId: String); func commentClosed(decisionId: String) }
public enum ScenePhase3: Sendable { case active, inactive, background }   // 画面で使う境界（UIKit を触るもの）は @MainActor。SecretStoring・OperateKeyProviding・MachinePersisting・PreferencesStoring は付けない
@MainActor public struct Dependencies {
    public var secrets: any SecretStoring
    public var operateKey: any OperateKeyProviding
    public var machines: any MachinePersisting
    public var preferences: any PreferencesStoring
    public var path: any PathMonitoring
    public var background: any BackgroundTasking
    public var pasteboard: any PasteboardAccessing
    public var urls: any URLOpening
    public var cover: any PrivacyCovering
    public var qr: any QRScanning
    public var speech: any SpeechRecognizing
    public var links: any LinkMaking
    public var clock: any Clock<Duration>
    public var mediaRoot: URL
    public var urlPolicy: RelayURLPolicy
    public var deviceName: String   // PC の devices の一覧に出る名前。「<機種の種類> (<機種の識別子>)」（例 iPhone (iPhone18,1)。UIDevice.current.model と uname の machine）。利用者が付けた名前（UIDevice.current.name）は使わない
    public var newId: () -> String
    public var now: () -> Date
    public init(secrets: any SecretStoring, operateKey: any OperateKeyProviding, machines: any MachinePersisting, preferences: any PreferencesStoring,
                path: any PathMonitoring, background: any BackgroundTasking, pasteboard: any PasteboardAccessing, urls: any URLOpening,
                cover: any PrivacyCovering, qr: any QRScanning, speech: any SpeechRecognizing,
                links: any LinkMaking, clock: any Clock<Duration>, mediaRoot: URL, urlPolicy: RelayURLPolicy, deviceName: String,
                newId: @escaping () -> String, now: @escaping () -> Date) {   // 上の全部を、この順で受ける
        self.secrets = secrets; self.operateKey = operateKey; self.machines = machines; self.preferences = preferences
        self.path = path; self.background = background; self.pasteboard = pasteboard; self.urls = urls
        self.cover = cover; self.qr = qr; self.speech = speech; self.links = links; self.clock = clock
        self.mediaRoot = mediaRoot; self.urlPolicy = urlPolicy; self.deviceName = deviceName; self.newId = newId; self.now = now
    }
}
