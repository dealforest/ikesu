import Foundation
import Observation
import CryptoKit
import IkesuProtocol
import IkesuCore
/// メディアの取得元（設計 7.7）。取得を始める所で1回だけ作り、MediaFetcher・ViewerModel が同じ値を受け渡す。画面の側で組み立て直さない
public struct MediaOrigin: Equatable, Sendable {
    public let source: String   // 登録 ID。PC の登録の UUID
    public let generation: Int            // 作った時の、その PC の接続の世代
    public let locator: MediaLocator      // 置き場の鍵のもと
    public let openToken: Int             // 開く操作の番号（MediaFetcher が振る）
    public let kind: MediaKind            // 押す前に名前から決めた種類。**行の絵だけに使う**（上限・保存・ビューアの選択は、届いた media_meta.kind = MediaState.done の kind）
    public let name: String               // 表示用の名前（取得中の表示に出す。K/MediaOpener.kt:75）
    public let decisionId: String?        // この取得を始めた詳細の判断待ち（Decision.id）。端末の長押しから始めたものは nil。**詳細を離れたときに、その詳細から始めた取得だけを止めるための印**（本文のパスの行は locator が .path で、端末のパスと見分けられないので、取得元が運ぶ）
    public var cacheId: String { SecureMediaStore.cacheId(source: source, key: mediaCacheKey(locator)) }   // SecureMediaStore.cacheId(source:key:)。key は、判断待ちからは "d\0" + remoteId + "\0" + key、パスからは "p\0" + path
}

/// 置き場の鍵のもと（MediaOrigin.cacheId と MediaFetcher.cachedExpiry が同じ組み立てを使う）
fileprivate func mediaCacheKey(_ locator: MediaLocator) -> String {
    switch locator {
    case .decision(let remoteId, let key): return "d\0" + remoteId + "\0" + key
    case .path(let path): return "p\0" + path
    }
}

public enum MediaState: Equatable, Sendable {
    case idle
    case fetching(origin: MediaOrigin, received: Int64, total: Int64)   // total が 0（media_meta の前）の間は % を出さない（割らない）
    case done(origin: MediaOrigin, url: URL, name: String, mime: String, kind: MediaKind)   // kind は届いた media_meta.kind（置き場から出したときは、置き場に入れた時の値）。**知らない値は取得の時点で断る**（.failed「開けませんでした: 対応していない種類です」）
    case startFailed(origin: MediaOrigin)   // media_fetch を送る列に積めなかった（取得を始めていない）。知らせは「通信中のPCに接続できませんでした」（前に何も付けない）
    case failed(origin: MediaOrigin, message: String)   // 始めた後の失敗（上限を超えた・ハッシュが違う・PC 側のエラー など）。知らせは「開けませんでした: <message>」。どの取得の失敗かを origin で運ぶ
}

/// 取得の作業中の値（1回の取得ごと）。MainActor の中だけで使う
@MainActor private final class ActiveFetch {
    let requestId: String
    let origin: MediaOrigin
    var metaSeen = false
    var total: Int64 = 0
    var received: Int64 = 0
    var expectedIndex: Int64 = 0
    var hasher = SHA256()
    var name: String
    var mime = ""
    var kindText = ""
    var partialURL: URL?
    var handle: FileHandle?
    init(requestId: String, origin: MediaOrigin) {
        self.requestId = requestId
        self.origin = origin
        self.name = origin.name
    }
}

@MainActor @Observable public final class MediaFetcher {
    @ObservationIgnored private let connections: ConnectionManager
    @ObservationIgnored private let store: SecureMediaStore
    @ObservationIgnored private var openToken = 0          // 開く操作の番号（全体で1つ）
    @ObservationIgnored private var active: ActiveFetch?   // 取っている途中のもの（同時に1つ）

    public init(connections: ConnectionManager, store: SecureMediaStore) {
        self.connections = connections
        self.store = store
    }
    public private(set) var state: MediaState = .idle {
        didSet { onState?(state) }
    }
    /// 状態が変わるたびに、抜けなく・変わった順に呼ぶ。つなぐのは ViewerModel の init の1か所だけ。
    /// **画面の `.onChange(of:)` で受けない**: 同じ1コマの中で何度も変わると、SwiftUI は後の分を捨てる（小さいファイルは、取り始めから取り終えまでが数ミリ秒で終わり、最後の .done が捨てられて、ビューアが開かなかった）
    @ObservationIgnored public var onState: ((MediaState) -> Void)?
    /// **メディアを開く口は、ここ1つ**（判断待ちの行・端末の長押しの両方が呼ぶ。端末からは decisionId が nil）。
    /// **開けないなら false を返し、番号・state・進行中の取得のどれにも触らない**（呼ぶ側は「顔・指紋で開いて接続中にすると取得できます」を出すだけ）。開けない = connections.canReadBody(source:) が false、または、置き場に無くてその PC が操作できない。
    /// 開けるなら true: **ここで初めて**開く操作の番号を進めて取得元を作り（その PC の今の世代を入れる）、取っている途中の前の取得を取り消す。**置き場にあれば、接続の状態を見る前に** state を .done（閲覧のみでも開ける。K/MediaOpener.kt:32-54）。無ければ media_fetch を送り（**request_id は、通信で取り始めるたびに新しい UUID。その取得の間は変えない**。同じ行をもう一度押した時も新しい番号で、media_cancel は前の番号で送る）、送れなかった（connections.send が false）ときは state を .startFailed（このときも true）
    @discardableResult public func open(source: String, locator: MediaLocator, kind: MediaKind, name: String, decisionId: String?) -> Bool {
        guard connections.canReadBody(source: source) else { return false }
        let cacheKey = SecureMediaStore.cacheId(source: source, key: mediaCacheKey(locator))
        let generation = connections.sources[source]?.generation ?? 0
        if let hit = store.lookup(id: cacheKey) {
            dropActive(sendCancel: true)
            openToken &+= 1
            let origin = makeOrigin(source: source, generation: generation, locator: locator, kind: kind, name: name, decisionId: decisionId)
            state = .done(origin: origin, url: hit.url, name: hit.name, mime: hit.mime, kind: MediaKind(rawValue: hit.kind) ?? .other)
            return true
        }
        guard connections.sources[source]?.auth == .operable else { return false }
        dropActive(sendCancel: true)
        openToken &+= 1
        let origin = makeOrigin(source: source, generation: generation, locator: locator, kind: kind, name: name, decisionId: decisionId)
        let requestId = UUID().uuidString
        let payload: JSONValue
        switch locator {
        case .decision(let remoteId, let key): payload = Outgoing.mediaFetch(requestId: requestId, decisionId: remoteId, key: key)
        case .path(let path): payload = Outgoing.mediaFetch(requestId: requestId, path: path)
        }
        guard connections.send(payload, to: source, generation: generation) else {
            state = .startFailed(origin: origin)
            return true
        }
        active = ActiveFetch(requestId: requestId, origin: origin)
        state = .fetching(origin: origin, received: 0, total: 0)
        return true
    }
    public func isCurrent(_ origin: MediaOrigin) -> Bool { origin.openToken == openToken && connections.canReadBody(source: origin.source) }   // 番号が今の開く操作と同じで、**connections.canReadBody(source:)（origin の PC）が true**。②③・E27 の後は false
    /// ビューアを閉じた。**閉じた取得元が、最後に開こうとした物の時だけ**、開く操作の番号を進める（取得は取り消さない）。後から別の物を開き始めていれば、何もしない（その取得を無効にしない）。呼ぶのは ViewerModel.close() だけ
    public func invalidateOpen(_ origin: MediaOrigin) {
        guard origin.openToken == openToken else { return }
        openToken &+= 1
    }
    /// その PC から取っている途中のものだけ（nil は全部）。**取っている途中なら、media_cancel をちょうど1通送る**（取り終えた後・取得が無い時は、送らない）。その PC の取得元の番号も無効にする。**state は .idle**（鍵・PC を消した・裏へ回った。知らせは出さない）
    public func cancel(source: String?) {
        guard source == nil || stateOrigin?.source == source else { return }
        dropActive(sendCancel: true)
        openToken &+= 1
        state = .idle
    }
    /// 出している取得を、どこから始めたものでも止める。取得を取り消し、開く操作の番号を進め、state を .idle に戻す。呼ぶのは、取得中の表示の「キャンセル」= T26v だけ（詳細を離れたとき = 下の cancel(decisionId:)、今見ている PC を替えたとき = cancelFromTerminal()）。**media_cancel を送るのは、取っている途中のときだけ**（取り終えて表示の前 = .done・動画の確かめ中は、送らずに state と番号だけ）
    public func cancelCurrent() {
        dropActive(sendCancel: true)
        openToken &+= 1
        state = .idle
    }
    /// **詳細を離れた**（利用者が閉じた・別の詳細に替えた・判断待ちが一覧から消えた・片付けで閉じた、のどれでも同じ）。今の取得元（取っている途中・取り終えて表示の前・動画の確かめ中）の decisionId がこれと同じときだけ、cancelCurrent() と同じことをする。**違えば何もしない**（ほかの判断待ち・端末の長押しから始めた取得は続く。番号も進めない）。呼ぶのは DecisionsPanelModel の、詳細を閉じる1か所だけ
    public func cancel(decisionId: String) {
        guard let origin = stateOrigin, origin.decisionId == decisionId else { return }
        cancelCurrent()
    }
    /// **今見ている PC を替えた**。今の取得元の decisionId が nil（端末の長押しから始めた）ときだけ、cancelCurrent() と同じことをする。判断待ちの詳細から始めた取得には触らない（パネルで開いている詳細の取得は続く。番号も進めない）。呼ぶのは AppModel の1か所だけ
    public func cancelFromTerminal() {
        guard let origin = stateOrigin, origin.decisionId == nil else { return }
        cancelCurrent()
    }
    /// 設計 7.6「画面のメッセージの照合」。取り終えた時点で操作できなければ、commit せずに作りかけを消し、**state は .idle**（片付けの知らせが後から来る）
    public func handle(message: JSONValue, source: String, generation: Int) {
        guard let a = active, a.origin.source == source, a.origin.generation == generation,
              message.string("request_id") == a.requestId else { return }
        switch message.string("type") {
        case "media_meta": onMeta(a, message)
        case "media_chunk": onChunk(a, message)
        case "media_end": onEnd(a, message)
        case "media_error":
            let text = message["message"]?.stringValue ?? ""
            fail(a, text.isEmpty ? "取得できませんでした" : text, sendCancel: false)
        default: return
        }
    }
    /// 片付け①。その PC から取っている途中のものを捨て（作りかけを消す）、**state を .failed(origin: origin, message: "接続が切れました") にする**（知らせ「開けませんでした: 接続が切れました」。K/DecisionService.kt:347）。取り終えて置き場にあるものの取得元は無効にしない（閲覧のみでも開ける）
    public func transportLost(source: String) {
        guard let a = active, a.origin.source == source else { return }
        discard(a)
        active = nil
        state = .failed(origin: a.origin, message: "接続が切れました")
    }
    /// 置き場にあれば期限（取りに行かない）。MediaRows.rows の cached に渡す
    public func cachedExpiry(source: String, locator: MediaLocator) -> Date? {
        store.lookup(id: SecureMediaStore.cacheId(source: source, key: mediaCacheKey(locator)))?.expires
    }

    // MARK: 内部

    private var stateOrigin: MediaOrigin? {
        switch state {
        case .idle: return nil
        case .fetching(let o, _, _), .done(let o, _, _, _, _), .startFailed(let o), .failed(let o, _): return o
        }
    }

    private func makeOrigin(source: String, generation: Int, locator: MediaLocator, kind: MediaKind, name: String, decisionId: String?) -> MediaOrigin {
        MediaOrigin(source: source, generation: generation, locator: locator, openToken: openToken,
                    kind: kind, name: name, decisionId: decisionId)
    }

    /// 取っている途中のものを捨てる。sendCancel のときは、PC へ media_cancel を1通送る（送れなくても、手元では捨てる）
    private func dropActive(sendCancel: Bool) {
        guard let a = active else { return }
        if sendCancel {
            _ = connections.send(Outgoing.mediaCancel(requestId: a.requestId), to: a.origin.source, generation: a.origin.generation)
        }
        discard(a)
        active = nil
    }

    /// 作りかけを閉じて消す（情報の置き場には触らない）
    private func discard(_ a: ActiveFetch) {
        try? a.handle?.close()
        a.handle = nil
        if let url = a.partialURL { try? FileManager.default.removeItem(at: url) }
        a.partialURL = nil
    }

    private func fail(_ a: ActiveFetch, _ message: String, sendCancel: Bool) {
        dropActive(sendCancel: sendCancel)
        state = .failed(origin: a.origin, message: message)
    }

    private func onMeta(_ a: ActiveFetch, _ m: JSONValue) {
        guard !a.metaSeen else { return fail(a, "受信順序が一致しません", sendCancel: true) }
        let kindText = m["kind"]?.stringValue ?? ""
        guard ["image", "video", "html"].contains(kindText) else { return fail(a, "対応していない種類です", sendCancel: true) }
        let limit: Int64
        switch kindText {
        case "video": limit = 50 * 1024 * 1024
        case "html": limit = 15 * 1024 * 1024
        default: limit = 20 * 1024 * 1024
        }
        guard let size = m["size"]?.intValue, size >= 1 else { return fail(a, "サイズが正しくありません", sendCancel: true) }
        guard size <= limit else { return fail(a, "サイズが上限を超えています", sendCancel: true) }
        // 保護できない作りかけには書かない（openTemp が、保護してからハンドルを返す）
        let opened: (url: URL, handle: FileHandle)
        do {
            opened = try store.openTemp(for: a.origin.cacheId)
        } catch {
            return fail(a, "一時ファイルを開けませんでした", sendCancel: true)
        }
        a.partialURL = opened.url
        a.handle = opened.handle
        a.metaSeen = true
        a.total = size
        a.kindText = kindText
        a.mime = m["mime"]?.stringValue ?? ""
        a.name = m["name"]?.stringValue ?? a.origin.name
        state = .fetching(origin: a.origin, received: 0, total: size)
    }

    private func onChunk(_ a: ActiveFetch, _ m: JSONValue) {
        guard a.metaSeen, let handle = a.handle else { return fail(a, "受信順序が一致しません", sendCancel: true) }
        guard let index = m["index"]?.intValue, index == a.expectedIndex else { return fail(a, "受信順序が一致しません", sendCancel: true) }
        guard let text = m["data"]?.stringValue, let bytes = Data(base64Encoded: text) else {
            return fail(a, "受信データが正しくありません", sendCancel: true)
        }
        let (sum, overflow) = a.received.addingReportingOverflow(Int64(bytes.count))
        guard !overflow, sum <= a.total else { return fail(a, "サイズが一致しません", sendCancel: true) }
        do {
            try handle.write(contentsOf: bytes)
        } catch {
            return fail(a, "保存に失敗しました", sendCancel: true)
        }
        a.hasher.update(data: bytes)
        a.received = sum
        a.expectedIndex &+= 1
        state = .fetching(origin: a.origin, received: sum, total: a.total)
    }

    private func onEnd(_ a: ActiveFetch, _ m: JSONValue) {
        guard a.metaSeen else { return fail(a, "受信データがありません", sendCancel: false) }
        // 取り終えた時点でも、同じ PC・世代で操作できるかを確かめる。違えば、保存せずに作りかけを消して idle
        guard let s = connections.sources[a.origin.source], s.auth == .operable, s.generation == a.origin.generation else {
            discard(a)
            active = nil
            state = .idle
            return
        }
        let digest = a.hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard a.received == a.total else { return fail(a, "サイズが一致しません", sendCancel: false) }
        guard m["sha256"]?.stringValue == digest else { return fail(a, "ハッシュが一致しません", sendCancel: false) }
        try? a.handle?.close()
        a.handle = nil
        do {
            let url = try store.commit(id: a.origin.cacheId, name: a.name, mime: a.mime, kind: a.kindText)
            a.partialURL = nil
            active = nil
            state = .done(origin: a.origin, url: url, name: SecureMediaStore.sanitizeFilename(a.name), mime: a.mime,
                          kind: MediaKind(rawValue: a.kindText) ?? .other)
        } catch {
            discard(a)
            active = nil
            state = .failed(origin: a.origin, message: "保存に失敗しました")
        }
    }
}
