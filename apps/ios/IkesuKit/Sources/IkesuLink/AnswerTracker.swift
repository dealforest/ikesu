import Foundation
import Observation
import IkesuProtocol
import IkesuCore
public struct Draft: Equatable, Sendable {   // 見える状態。判断待ちの id ごと
    public var options: [String]   // 選んだ順ではなく、判断待ちの選択肢の並びの順に保つ
    public var text: String
    /// 写真（4枚まで）。変える道は appendImage・removeImage(id:)・insertImage だけ（imageIds と一緒に動かすため）
    public private(set) var images: [Data]
    /// images と同じ並び・同じ数の、写真ごとの id（画面が行を見分けるのに使う）。送る物には入らない
    public private(set) var imageIds: [UUID]
    public var groupChoice: [ExactText: String]   // 組の名前 → その行に出す選択肢の id
    public init(options: [String] = [], text: String = "", images: [Data] = [], groupChoice: [ExactText: String] = [:]) {
        self.options = options
        self.text = text
        self.images = images
        self.imageIds = images.map { _ in UUID() }   // 渡された数だけ、新しい id
        self.groupChoice = groupChoice
    }
    public mutating func appendImage(_ data: Data) {
        images.append(data)
        imageIds.append(UUID())
    }
    /// id の写真を外し、その中身と場所を返す（無ければ何もしない）
    @discardableResult public mutating func removeImage(id: UUID) -> (data: Data, index: Int)? {
        guard let index = imageIds.firstIndex(of: id) else { return nil }
        imageIds.remove(at: index)
        return (images.remove(at: index), index)
    }
    /// 外した写真を、元の id と場所へ戻す（場所は今の数を超えない）
    public mutating func insertImage(_ data: Data, id: UUID, at index: Int) {
        let place = min(max(index, 0), images.count)
        images.insert(data, at: place)
        imageIds.insert(id, at: place)
    }
    /// 中身（選択・文字・写真・組）が同じなら等しい。写真の id は比べない
    public static func == (l: Draft, r: Draft) -> Bool {
        l.options == r.options && l.text == r.text && l.images == r.images && l.groupChoice == r.groupChoice
    }
    /// 下書きの中身が無い（選択・文字・写真が全部空）。送れるかは、allow_text も見る payload で決まる（ここは下書きだけを見る）。組の選択は下書きの中身ではないので見ない。文字は trim しない（空白1つでも空でない）
    public var isBlank: Bool { options.isEmpty && text.isEmpty && images.isEmpty }
}
/// 下書きから送る中身（選択肢の並び・コメント・写真）。**送る時と、画面の要約が、同じこの値を使う**
public struct AnswerPayload: Equatable, Sendable {
    public let options: [String]
    public let text: String
    public let images: [Data]
}
public struct FrozenAnswer: Equatable, Sendable {   // 「回答する」を押した時点で固めた値。後から変えない
    public let source: String   // PC の登録の UUID
    public let decisionId: String   // 表示用の id
    public let message: JSONValue   // Outgoing.answer(...) の値そのもの（変えられない値。**ここでは書き出さない・読み直さない**。書き出しは RelayLink.send の中の1回だけ。serialized() はキーを並べ替えるので、送り直しは1バイトも違わない = 設計 4.1「重い処理」）
    public let sequence: String
}
public enum AnswerStatus: Equatable, Sendable {
    case idle   // 送っていない
    case sending   // 送って、結果待ち
    case awaitingReconnect   // 再接続待ち
    case unknown(sequence: String)   // 利用者の確認待ち（「保存状態を確認」）
    case failed(String)   // 文は AnswerOutcome.failed と同じ（PC の文 message。無ければ「回答できませんでした」）
    case answered   // 「回答しました」。判断待ちが一覧から消えるまで。**消すのは reconcile と discardAll だけ**（鍵の片付け = discardDrafts・awaitReconnect、setDraft では消えない。消すと、開き直した後にもう一度押せて、2通目が出る）。answered_elsewhere・cancelled・expired の後は .idle に戻る（もう一度押しても、PC が「既に終わっている」と返すだけ。K/MainActivity.kt）
}
/// 受け入れた回答の結果（source と sequence の両方が合ったものだけ）。Coordinator が、1回だけ一時の知らせにする
public enum AnswerOutcome: Equatable, Sendable {
    case answered             // 「回答しました」
    case answeredElsewhere    // 「ほかの窓口で回答されました」
    case cancelled            // 「判断待ちは取り消されました」
    case expired              // 「判断待ちは期限切れです」
    case failed(String)       // PC の文（message）。無ければ「回答できませんでした」。sequence 付きの error もここ。**E10 の operate required も、結果待ち・再接続待ちの送信待ちが合えば .failed を返す（確認待ち = unknown の間は、ほかの結果と同じに受け入れない = nil）**（知らせは Coordinator が出さず、続けて鍵をかける）
    case reauth(String)       // SSH の再承認が要る（status が reauth）。送信待ちを解き、下書きは残す（状態は .idle に戻る）。知らせは PC の文（message。無ければ「SSH の再承認が必要です」）。**再送しない**（再試行は bridge が自分で行う）
    case unknown(String)      // 届いたか分からない。知らせは PC の文（message。無ければ「保存結果を確認できません」）。詳細には「保存状態を確認」が出る（K/MainActivity.kt:198）
    case endedUnknown         // unknown のまま、その判断待ちが一覧から消えた（reconcile が解いた）。「判断待ちは終わりました。この端末の回答が使われたかは、PC で確かめてください」
    public var toast: String? {   // 一時の知らせの文（K/MainActivity.kt:193-199 と同じ）
        switch self {
        case .answered: return "回答しました"
        case .answeredElsewhere: return "ほかの窓口で回答されました"
        case .cancelled: return "判断待ちは取り消されました"
        case .expired: return "判断待ちは期限切れです"
        case .failed(let text), .reauth(let text), .unknown(let text): return text
        case .endedUnknown: return "判断待ちは終わりました。この端末の回答が使われたかは、PC で確かめてください"
        }
    }
}
@MainActor @Observable public final class AnswerTracker {
    /// 送信待ちの3つの状態（AnswerStatus の 3 つに対応）
    private enum PendingState: Equatable { case sending, awaitingReconnect, unknown }
    /// 確定した回答の送信待ち。キーは判断待ちの id（1つの判断待ちに送信待ちは1つ）
    private struct Pending {
        let frozen: FrozenAnswer
        var state: PendingState
        var decision: Decision?   // 送った時の判断待ち（鍵の片付けの discardDrafts で消す）
        let order: Int            // 固めた順（認証し直した後に、この順で送る）
        let size: Int             // 本体の大きさ（バイト）。見積もりで通した時は見積もり。結果待ちの合計に足す
    }
    @ObservationIgnored private let connections: ConnectionManager
    @ObservationIgnored private let maxMessage: Int   // 1通の上限（NoiseSession.maxMessage。これを超える回答は、送信待ちを作らずに断る）
    @ObservationIgnored private let window: Int       // PC ごとの、結果待ちの合計の上限（これ以下なら、次の1件を送る）
    @ObservationIgnored private let maxInFlight: Int  // PC ごとの、結果待ちの件数の上限
    @ObservationIgnored private let maxHeld: (count: Int, bytes: Int)   // 持っている送信待ちの全部（3つの状態・全部の PC）の、件数と合計の上限
    static let defaultWindow = 134_217_728            // 結果待ちの合計の上限（128 MiB）
    static let defaultMaxInFlight = 64                // 結果待ちの件数の上限（送信待ちの列は、画面の操作なども入れて 256 通まで。回答だけで使い切らない）
    /// 持っている送信待ちの上限（256件・256 MiB）。画像つきの回答が結果を待ったまま増え続けて、メモリを使い切らないため。
    /// 件数の上限は、結果が1件返るたびに全部を見直す処理（sendWaiting・reconcile）の重さも抑える
    static let defaultMaxHeld = (count: 256, bytes: 268_435_456)
    static let emptyText = "回答が空です"   // PC が断る文と同じ（registry.go:820）。送らずに、この文を出す
    static let tooLargeText = "回答が大きすぎて送れません。コメントか画像を減らしてください"
    static let tooManyText = "結果を待っている回答が多すぎます。先の回答の結果を待ってから、もう一度回答してください"
    private var drafts: [String: Draft] = [:]
    private var pending: [String: Pending] = [:]
    /// 送信待ちが無い間の表示用の状態（.failed と .answered だけを持つ）
    private var statuses: [String: AnswerStatus] = [:]
    private var nextOrder = 0

    public init(connections: ConnectionManager) {
        self.connections = connections
        self.maxMessage = NoiseSession.maxMessage
        self.window = Self.defaultWindow
        self.maxInFlight = Self.defaultMaxInFlight
        self.maxHeld = Self.defaultMaxHeld
    }

    /// 試験用（internal）。上限を変えられる（大きな回答・多数の回答の試験を、小さな値で行うため）
    init(connections: ConnectionManager, maxMessage: Int, window: Int, maxInFlight: Int = AnswerTracker.defaultMaxInFlight,
         maxHeld: (count: Int, bytes: Int) = AnswerTracker.defaultMaxHeld) {
        self.connections = connections
        self.maxMessage = maxMessage
        self.window = window
        self.maxInFlight = maxInFlight
        self.maxHeld = maxHeld
    }

    /// 回答の大きさの見積もり（上限の判定に使う。実際の本体より小さくならないように多めに見る）:
    /// 固定分 4096・画像は base64 の長さ・文字（判断の id・選択肢・コメント）は逃がした後の長さ。画像と選択肢は、1つごとに「""」と「,」の3バイトを足す。
    /// 本当の大きさに近いので、書き出して数え直すのは、上限のすぐ手前（4096 バイトの中）だけ
    private static func estimatedSize(remoteId: String, options: [String], text: String, images: [Data]) -> Int {
        var total = 4096 + escapedLength(remoteId) + escapedLength(text)
        for image in images { total += (image.count + 2) / 3 * 4 + 3 }
        for option in options { total += escapedLength(option) + 3 }
        return total
    }

    /// JSON の文字列に逃がした後の長さ（JSONValue.serialized と同じ数え方: 短い形のある制御文字は2バイト、ほかの制御文字は \u00XX の6バイト。スラッシュは逃がさない）
    static func escapedLength(_ s: String) -> Int {
        s.utf8.reduce(0) { sum, byte in
            switch byte {
            case 0x22, 0x5C, 0x08, 0x09, 0x0A, 0x0C, 0x0D: return sum + 2   // " \ と、\b \t \n \f \r
            case 0..<0x20: return sum + 6
            default: return sum + 1
            }
        }
    }

    /// 判断待ちの id（"<PC の UUID>~<PC 側の id>"）の、PC の部分。最初の "~" の前（結合文字があっても、"~" のスカラーだけで切る）
    private static func source(of decisionId: String) -> String {
        let scalars = decisionId.unicodeScalars
        guard let cut = scalars.firstIndex(of: "~") else { return "" }
        var head = String.UnicodeScalarView()
        head.append(contentsOf: scalars[..<cut])
        return String(head)
    }

    /// 選択肢の並び: 判断待ちの並びの順。一覧に無いものは後ろへ、入力の順で付ける（捨てない・重複は1つにする）
    /// 比べるのは UTF-16 の並び（Swift の == は、合成済みの文字と結合文字の並びを同じと見るので使わない）。Set は1回だけ作る（選んだ数 + 選択肢の数に比例）
    private static func orderedOptions(_ chosen: [String], decision: Decision) -> [String] {
        let chosenKeys = Set(chosen.map { Array($0.utf16) })
        var seen = Set<[UInt16]>()
        var out: [String] = []
        for id in decision.raw.array("options").map({ $0.string("id") }) {
            let key = Array(id.utf16)
            if chosenKeys.contains(key), seen.insert(key).inserted { out.append(id) }
        }
        for id in chosen where seen.insert(Array(id.utf16)).inserted { out.append(id) }
        return out
    }

    /// 下書きから、送る中身を作る。allow_text が false なら、コメントと写真を外す（下書きには残す）。選択肢は orderedOptions の並び（一覧に無い物も捨てない）
    public static func payload(draft: Draft, decision: Decision) -> AnswerPayload {
        let allowText = decision.raw.bool("allow_text")
        return AnswerPayload(options: orderedOptions(draft.options, decision: decision),
                             text: allowText ? draft.text : "",
                             images: allowText ? draft.images : [])
    }

    /// 新しい回答を、もう1件持ってよいか。**1件も持っていなければ、大きさに関係なくよい**（1通の上限は別に見る）。
    /// 今ある送信待ちは、上限を理由に捨てない（届いたか分からない回答を、黙って消さない）
    private func canHold(_ size: Int) -> Bool {
        guard !pending.isEmpty else { return true }
        return pending.count < maxHeld.count && pending.values.reduce(size) { $0 + $1.size } <= maxHeld.bytes
    }

    /// 送信（同期）。PC の今の世代へ送る。送れたら true（列に積めた）
    private func transmit(_ frozen: FrozenAnswer) -> Bool {
        guard let generation = connections.sources[frozen.source]?.generation else { return false }
        return connections.send(frozen.message, to: frozen.source, generation: generation)
    }

    /// PC ごとに、再接続待ちの回答を送る。**3つの入口（submit・operable・結果を受け入れた後）が、ここを通る**。
    /// 固めた順に見て、結果待ちに足してよい物（fits）を送る。収まらない物・送れなかった物が出たら、そこで止める（順を崩さない）
    private func sendWaiting(source: String) {
        guard connections.sources[source]?.auth == .operable else { return }   // 握手だけでは送らない
        let waiting = pending
            .filter { $0.value.frozen.source == source && $0.value.state == .awaitingReconnect }
            .sorted { $0.value.order < $1.value.order }
        var flight = inFlight(source: source)   // 1回だけ数え、積めた分を足していく
        for (id, entry) in waiting {
            guard fits(entry, flight), transmit(entry.frozen) else { break }
            pending[id]?.state = .sending
            flight.count += 1
            flight.bytes += entry.size
        }
    }

    /// その PC の結果待ちの、件数と大きさの合計
    private func inFlight(source: String) -> (count: Int, bytes: Int) {
        pending.values.reduce(into: (count: 0, bytes: 0)) { sum, entry in
            guard entry.frozen.source == source, entry.state == .sending else { return }
            sum.count += 1
            sum.bytes += entry.size
        }
    }

    /// 結果待ちに、この1件を足してよいか: 件数が上限より少なく、合計が window 以下。結果待ちが1件も無ければ、大きさに関係なくよい
    private func fits(_ next: Pending, _ flight: (count: Int, bytes: Int)) -> Bool {
        flight.count == 0 || (flight.count < maxInFlight && flight.bytes + next.size <= window)
    }

    /// 送る前の判定: その PC が操作できて、判断待ちが見出しだけ・閲覧のみでない
    private func canOperate(_ decision: Decision) -> Bool {
        guard connections.sources[decision.source]?.auth == .operable else { return false }
        return !decision.readOnly && !connections.isLocked(decision)
    }

    public func draft(for decisionId: String) -> Draft { drafts[decisionId] ?? Draft() }
    /// 送らずに残っている下書きがあるか。下書きが空でなく、送信待ちが無く、回答済みでもない時だけ true（後の U2・U3・U4・U6 は、これだけを使う）
    public func hasUnsentDraft(for decisionId: String) -> Bool {
        guard let draft = drafts[decisionId], !draft.isBlank else { return false }
        if pending[decisionId] != nil { return false }
        if case .answered = statuses[decisionId] { return false }
        return true
    }
    public func setDraft(_ d: Draft, for decisionId: String) {   // **送信中でも拒まない**（触れなくするのは DecisionDetailModel.canEdit）。失敗の後の下書きは、その時に持っている下書きのまま
        drafts[decisionId] = d
        if case .failed = statuses[decisionId] { statuses[decisionId] = nil }   // 次に setDraft したら .idle に戻る
    }
    public func submit(decision: Decision) -> String? {   // 固めて送る。送れない状態（鍵・閲覧のみ・送信中）なら nil。固めた後で connections.send が false を返したら、「再接続待ち」として持つ（捨てない。認証し直された後に1回送る）。1通の上限を超える回答と、持っている送信待ちの上限に当たる回答は、送信待ちを作らず、下書きを残して .failed にし、nil（大きさは、まず見積もり、1通の上限を超えた時だけ実際に数える）
        let id = decision.id
        if pending[id] != nil { return nil }
        if case .answered = statuses[id] { return nil }
        guard canOperate(decision) else { return nil }
        let sequence = UUID().uuidString
        let payload = Self.payload(draft: drafts[id] ?? Draft(), decision: decision)   // 画面に出ていないコメントと写真を、知らないうちに送らない（下書きには残す）
        if payload.options.isEmpty && payload.text.isEmpty && payload.images.isEmpty {   // 送る中身が無い回答は、PC が必ず断るので送らない（送信待ちを作らない。下書きは残す）
            statuses[id] = .failed(Self.emptyText)
            return nil
        }
        let estimate = Self.estimatedSize(remoteId: decision.remoteId, options: payload.options, text: payload.text, images: payload.images)
        guard canHold(estimate <= maxMessage ? estimate : 0) else {   // 画像を base64 にする前に断る（断る回答のために、大きな写しを作らない）
            statuses[id] = .failed(Self.tooManyText)
            return nil
        }
        let message = Outgoing.answer(
            id: decision.remoteId, options: payload.options,
            text: payload.text, images: payload.images, sequence: sequence)
        let size: Int
        if estimate <= maxMessage {
            size = estimate
        } else {
            let actual = message.serialized().count   // 見積もりを超えた時だけ、実際の本体の大きさを数える
            guard actual <= maxMessage else {
                statuses[id] = .failed(Self.tooLargeText)   // 下書きは残す（次に下書きを変えたら、setDraft で .idle に戻る）
                return nil
            }
            guard canHold(actual) else {
                statuses[id] = .failed(Self.tooManyText)
                return nil
            }
            size = actual
        }
        let frozen = FrozenAnswer(source: decision.source, decisionId: id, message: message, sequence: sequence)
        nextOrder += 1
        pending[id] = Pending(frozen: frozen, state: .awaitingReconnect, decision: decision, order: nextOrder, size: size)
        statuses[id] = nil
        sendWaiting(source: decision.source)
        return sequence
    }
    public func later(decision: Decision) -> Bool {   // later を送る。**送る列に積めたら true**（呼ぶ側は、true のときだけ一覧へ戻る。K/MainActivity.kt:528）。送り直さない
        guard canOperate(decision), let generation = connections.sources[decision.source]?.generation else { return false }
        return connections.send(Outgoing.later(id: decision.remoteId), to: decision.source, generation: generation)
    }
    /// answer_result と、sequence 付きの error。**source と sequence の両方が、持っている送信待ちと合ったときだけ**状態を変え、その結果を返す（合わなければ nil で、何も変えない。同じ結果が2回来ても、2回目は送信待ちがもう無いので nil）。**送信待ちの3つの状態（結果待ち・再接続待ち・確認待ち）で違う動きは、設計 7.0「送信待ちの状態と出来事」の表の1か所**（この型の関数は、その表の行を1つずつ行う。ここに書き写さない）。**失敗（failed・sequence 付きの error・operate required）は、送信待ちを解くだけで、下書きには触らない**（固めた回答から下書きを作り直さない。送った後に変えた下書き・鍵の片付けで消した下書きは、そのまま）
    @discardableResult public func handle(result: JSONValue, source: String) -> AnswerOutcome? {
        let outcome = applyResult(result, source: source)
        // 結果を受け入れたら、その分は結果待ちでなくなるので、続きを送る（operate required の後は、すぐ鍵がかかるので送らない）
        let operateRequired = result.string("type") == "error" && result.string("message") == "operate required"
        if outcome != nil, !operateRequired { sendWaiting(source: source) }
        return outcome
    }

    /// その結果が、どの判断待ちの送信待ちへの返事か（source と sequence の両方で照らす。無ければ nil。sequence が無い・null・文字以外は、回答の結果ではない）
    public func decisionId(ofResult result: JSONValue, source: String) -> String? {
        guard let sequence = result["sequence"]?.stringValue else { return nil }
        return pending.first(where: { $0.value.frozen.source == source && $0.value.frozen.sequence == sequence })?.key
    }

    private func applyResult(_ result: JSONValue, source: String) -> AnswerOutcome? {
        guard let id = decisionId(ofResult: result, source: source), let entry = pending[id] else { return nil }
        if entry.state == .unknown { return nil }   // 確認待ちは、ほかの結果を受け入れない（利用者が「保存状態を確認」を押すまで）
        let text = result.string("message")
        let message: String? = text.isEmpty ? nil : text
        switch result.string("type") {
        case "answer_result":
            switch result.string("status") {
            case "answered":
                pending[id] = nil
                drafts[id] = nil   // 最終の結果: 下書きも消す（表示用の状態の .answered は残す）
                statuses[id] = .answered
                return .answered
            case "answered_elsewhere":
                pending[id] = nil
                drafts[id] = nil
                statuses[id] = nil
                return .answeredElsewhere
            case "cancelled":
                pending[id] = nil
                drafts[id] = nil
                statuses[id] = nil
                return .cancelled
            case "expired":
                pending[id] = nil
                drafts[id] = nil
                statuses[id] = nil
                return .expired
            case "unknown":
                // 届いたか分からない: 確認待ちにする（送信待ちと下書きは残す。自動では送り直さない）
                let t = message ?? "保存結果を確認できません"
                pending[id]?.state = .unknown
                return .unknown(t)
            case "reauth":
                // SSH の再承認が要る: 送信待ちを解き、下書きは残し、送り直さない（再試行は bridge が自分で行う）
                pending[id] = nil
                statuses[id] = nil
                return .reauth(message ?? "SSH の再承認が必要です")
            default:
                // failed と、知らない status: 送信待ちを解くだけ
                let t = message ?? "回答できませんでした"
                pending[id] = nil
                statuses[id] = .failed(t)
                return .failed(t)
            }
        case "error":
            // sequence 付きの error。operate required（E10）も失敗として消す（知らせは Coordinator が出さない）
            let t = message ?? "回答できませんでした"
            pending[id] = nil
            statuses[id] = .failed(t)
            return .failed(t)
        default:
            return nil
        }
    }
    /// 認証し直された。待っている回答を、固めた順に1回ずつ送る（送れなければ、そこで止めて再接続待ちのまま）
    public func operable(source: String) {   // 認証し直された。待っている回答を、固めた順に送る（sendWaiting）
        sendWaiting(source: source)
    }
    /// 切れた・鍵がかかった（片付け①②③）。結果待ちを再接続待ちに変える（確認待ちはそのまま）。nil は全部の PC。新しく変わった数を返す
    @discardableResult public func awaitReconnect(source: String?) -> Int {   // 片付け①②③ のどれでも呼ばれる（表の「切れた・鍵がかかった」の行）。nil は全部の PC。**このとき新しく再接続待ちに変わった数を返す**（① で 1 以上なら、Coordinator が「接続が切れました。つながったら、回答を送り直します」を1回出す）
        var changed = 0
        for id in Array(pending.keys) {
            guard let entry = pending[id], entry.state == .sending,
                  source == nil || entry.frozen.source == source else { continue }
            pending[id]?.state = .awaitingReconnect
            changed += 1
        }
        return changed
    }
    /// 利用者が「保存状態を確認」を押した。列に積めたら結果待ちに戻して true。積めなければ確認待ちのまま false
    public func retryUnknown(sequence: String) -> Bool {   // 利用者が「保存状態を確認」を押した。**動きは、設計 7.0「送信待ちの状態と出来事」の表の「保存状態を確認」の行**（列に積めたら結果待ちに戻して true。積めなければ unknown のままで false = 呼ぶ側が、送れなかった知らせを出す）
        guard let id = pending.first(where: { $0.value.state == .unknown && $0.value.frozen.sequence == sequence })?.key,
              let entry = pending[id] else { return false }
        guard connections.sources[entry.frozen.source]?.auth == .operable else { return false }
        guard fits(entry, inFlight(source: entry.frozen.source)), transmit(entry.frozen) else { return false }   // 大きな回答の結果待ちが残っている間も、積めなかった時と同じ（あふれて切断しない）
        pending[id]?.state = .sending
        return true
    }
    public func status(for decisionId: String) -> AnswerStatus {   // 送信待ちがあればその状態。無ければ表示用の状態（無ければ .idle）
        if let entry = pending[decisionId] {
            switch entry.state {
            case .sending: return .sending
            case .awaitingReconnect: return .awaitingReconnect
            case .unknown: return .unknown(sequence: entry.frozen.sequence)
            }
        }
        return statuses[decisionId] ?? .idle
    }
    /// 送った時の判断待ち（送信待ちがある間だけ持つ）。一覧から消えた後も、詳細がこの中身を出す（K/MainActivity.kt:246, 880）。**送信待ちと同じ時に消す。鍵がかかる片付け（②③）では、送信待ちが残っていても、これは消す**（中身を残さない。詳細は片付けで閉じている）
    public func submittedDecision(for decisionId: String) -> Decision? { pending[decisionId]?.decision }
    /// 返す値: 送らずに残っていた下書き（hasUnsentDraft）を捨てた PC の集まり。空の下書き・送信待ち・回答済みだけの PC は入らない
    @discardableResult public func discardDrafts(source: String?) -> Set<String> {   // その PC の判断待ちの下書きと失敗の文を捨てる（送信待ちと .answered は残す）。nil は全部の PC
        var dropped = Set<String>()
        for id in Array(drafts.keys) where source == nil || Self.source(of: id) == source {
            if hasUnsentDraft(for: id) { dropped.insert(Self.source(of: id)) }
            drafts[id] = nil
        }
        for id in Array(pending.keys) where source == nil || pending[id]?.frozen.source == source {
            pending[id]?.decision = nil   // 送った時の中身は、鍵の片付けで残さない
        }
        // PC が返した失敗の文も、鍵の片付けで捨てる（.answered は残す。消すのは reconcile と discardAll だけ）
        for id in Array(statuses.keys) where source == nil || Self.source(of: id) == source {
            if case .failed = statuses[id] { statuses[id] = nil }
        }
        return dropped
    }
    /// PC を消した・取り消された・operate rejected・接続を作れなかった（E27）。その PC の送信待ち・下書き・表示用の状態を、確認待ちも含めて捨てる。捨てた送信待ちの数を返す
    @discardableResult public func discardAll(source: String) -> Int {   // PC を消した・取り消された・operate rejected・**接続を作れなかった（E27 = .prepareFailed）**。送信待ちも捨てる（unknown も含めて、その PC の分を 0 にする。復旧しても送り直さない。ほかの PC の分には触らない）。捨てた送信待ちの数を返す（1 以上なら、呼ぶ側が帯に出す）
        let ids = pending.filter { $0.value.frozen.source == source }.map(\.key)
        for id in ids { pending[id] = nil }
        for id in Array(drafts.keys) where Self.source(of: id) == source { drafts[id] = nil }
        for id in Array(statuses.keys) where Self.source(of: id) == source { statuses[id] = nil }
        return ids.count
    }
    public var pendingCount: Int { pending.count }
    /// **一覧を受けた後の整理**（呼ぶのは Coordinator だけ。その PC が今の世代の snapshot を受けているときだけ呼ぶ）。その PC の判断待ちのうち、id が remaining に無いものについて:
    /// 送信待ちが無ければ（.idle・.failed・.answered）、下書きと表示用の状態を消す。送信待ちがあれば、表の「一覧から消えた」の行。**解いた unknown の数を返す**
    @discardableResult public func reconcile(source: String, remaining: Set<String>) -> Int {
        var ids = Set<String>()
        for id in drafts.keys where Self.source(of: id) == source { ids.insert(id) }
        for (id, entry) in pending where entry.frozen.source == source { ids.insert(id) }
        for id in statuses.keys where Self.source(of: id) == source { ids.insert(id) }
        var resolved = 0
        for id in ids where !remaining.contains(id) && endRemoved(id: id) { resolved += 1 }
        return resolved
    }
    /// 一覧に無い判断待ち1件の整理（reconcile の1件分）。回答の結果を受け入れた後は、変わったのはその1件だけなので、これだけを呼ぶ。unknown を解いたら true
    @discardableResult public func endRemoved(id: String) -> Bool {
        let entry = pending[id]
        // 結果待ち・再接続待ちは、結果を待つので残す（下書きも表示用の状態も）
        if let entry, entry.state != .unknown { return false }
        pending[id] = nil
        drafts[id] = nil
        statuses[id] = nil
        return entry != nil
    }
}
