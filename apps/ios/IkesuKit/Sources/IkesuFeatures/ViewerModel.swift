import Foundation
import ImageIO
import Observation
import IkesuCore
import IkesuLink
public protocol VideoProbing: Sendable { func probe(url: URL) async -> (playable: Bool, seconds: Double) }
/// 画像・動画・HTML のビューア（設計 6.7・7.2・7.7）。取り終えた取得元を受けて開き、片付け（LockSweeping）で閉じる
@MainActor @Observable public final class ViewerModel: LockSweeping {
    public struct Item: Equatable, Sendable { public let url: URL; public let name: String; public let mime: String; public let kind: MediaKind; public let remaining: String; public let origin: MediaOrigin }   // url は置き場のファイル（<id>.<拡張子>）。kind は届いた media_meta.kind。name は画面に出す
    public enum Presentation: Equatable, Sendable { case image(Item), video(Item), html(Item), exportOnly(Item, note: String) }   // exportOnly = 文と共有のボタン。**再生できない・長さ 0・壊れた動画**（「この動画はこの端末で再生できません」。K/VideoViewer.kt:84-101）
    // AppModel と、このモデルは、どちらもアプリの終わりまで生きる（register で互いに持ち合う）ので、弱くしない
    private let app: AppModel
    private let probe: any VideoProbing
    public init(app: AppModel, probe: any VideoProbing) {
        self.app = app
        self.probe = probe
        app.register(self)   // 片付け（sweep）を受ける。作る側・試験からは、ここ以外で登録しない
        app.media.onState = { [weak self] state in
            Task { await self?.mediaStateChanged(state) }
        }
    }
    public private(set) var presented: Presentation? {   // 書き換えてから知らせる（理由は AppModel.ui）
        get { access(keyPath: \.presented); return presentedNow }
        set { presentedNow = newValue; withMutation(keyPath: \.presented) {} }
    }
    @ObservationIgnored private var presentedNow: Presentation?
    /// 出す物がある・出す準備の最中（動画の確かめの間も含む）。押せる知らせの覆いと、描く時の判定に使う。閉じると、取得元が無効になって false に戻る
    public var openingOrShown: Bool {
        if hasContent { return true }
        if case .done(let origin, _, _, _, _) = app.media.state { return app.media.isCurrent(origin) }
        return false
    }
    public var hasContent: Bool { presented != nil || message != nil }   // presented != nil || message != nil。OverlayPresenter は、これで出す・出さないを決める（開けなかった理由だけがあるときも、ViewerHost が文と閉じるボタンを出す）
    /// 開けなかった理由（「ファイルの期限が切れました。もう一度開いてください」・「画像を開けませんでした」・「表示できません」。再生できない動画は、ここではなく .exportOnly）。ViewerHost が、閉じるボタンつきで出す。次に開く・close() で消す
    public private(set) var message: String? {   // 書き換えてから知らせる（理由は AppModel.ui）
        get { access(keyPath: \.message); return messageNow }
        set { messageNow = newValue; withMutation(keyPath: \.message) {} }
    }
    @ObservationIgnored private var messageNow: String?
    public private(set) var notice: String?    // ビューアの中に出す一時の知らせ（ViewerHost が描く。3秒で消す。次の linkBlocked() で数え直し、close()・片付けで文も時計も消す。設計 7.6「番号と実体の表」 の「短い時計」）。リンクを断った時と、共有の写しを作れなかった時に出す

    /// このビューアが最後に開こうとした物の取得元（動画の確かめ中と、開けなかった文だけの時も同じ）。閉じる時に、この取得元だけを無効にする
    @ObservationIgnored private var current: MediaOrigin?
    /// 扱った最後の番号（同じ番号の知らせは、もう一度来ても何もしない。状態は1つしか無いので、最後の1つだけ持てば足りる）
    @ObservationIgnored private var lastDoneToken: Int?
    @ObservationIgnored private var lastFailedToken: Int?
    @ObservationIgnored private var lastStartFailedToken: Int?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    /// リンクを断った知らせ。呼ぶたびに3秒を数え直す（時計は1つ。前の時計は取り消す）。期限は Task を作る前に決める
    public func linkBlocked() { show(notice: "安全表示のため外部リンクは開きません") }

    private func show(notice text: String) {
        noticeTask?.cancel()
        notice = text
        let wait = deadlineSleep(app.deps.clock, after: .seconds(3))
        noticeTask = Task { [weak self] in
            do { try await wait() } catch { return }   // 取り消された（閉じた・数え直した）
            guard !Task.isCancelled else { return }    // 待ちが明けた後、走る前に取り消された
            self?.notice = nil
            self?.noticeTask = nil
        }
    }

    /// 共有するファイル。先に前の写しを消し、今出している項目の元の名前の写しを作って返す。作れなければ、理由をビューアの中に知らせて nil（共有シートは SharePresenter が出す。閉じた知らせは受けない）
    /// 写しは待たずに作る: 置き場と同じ所（APFS）の複製なので、中身を読み書きしない（50 MiB で約 0.1 ms）
    public func shareURL() -> URL? {
        app.mediaStore.removeExportCopies()
        guard let origin = presentedItem?.origin else { return nil }
        do {
            if let copy = try app.mediaStore.exportCopy(id: origin.cacheId) { return copy }
            show(notice: "ファイルの期限が切れました。もう一度開いてください")
        } catch {
            show(notice: "共有するファイルを作れませんでした")
        }
        return nil
    }

    /// 取り終えたメディアを開く。origin は MediaState.done が運んできた値をそのまま渡す。**出してよいかの確認は、出す直前の1か所**（`showIfCurrent`）:
    /// app.media.isCurrent(origin) が true で、**mediaStore.lookup(origin.cacheId) が今も返る（期限を過ぎていない）**ときだけ出す。動画は、確かめ（probe）から戻った後に、ここを通る。
    /// **ビューアは、届いた kind で選ぶ**（置き場の記録の kind。html は必ず HTML のビューア = 設計 7.2 の守りを通る）。画像は、開く前に CGImageSource で読めるかを見て、読めなければ message に「画像を開けませんでした」。動画は probe が再生できない・長さ 0 なら .exportOnly
    public func open(_ origin: MediaOrigin) async {
        guard app.media.isCurrent(origin) else { return }   // 番号が古い・PC が操作できない。何も変えない
        current = origin
        clearShown()   // 前に出していたものを消す（開く操作の番号は進めない。共有の写しも消さない = 前の物の共有の途中かもしれない）
        guard let record = lookupOrExpire(origin) else { return }
        switch record.kind {
        case MediaKind.image.rawValue:
            guard Self.imageReadable(record.url) else {
                message = "画像を開けませんでした"
                return
            }
            showIfCurrent(origin) { .image($0) }
        case MediaKind.html.rawValue:
            showIfCurrent(origin) { .html($0) }
        case MediaKind.video.rawValue:
            let answer = await probe.probe(url: record.url)   // 待つ。戻った後に、もう一度すべての確認を通す
            showIfCurrent(origin) { item in
                answer.playable && answer.seconds > 0 ? .video(item) : .exportOnly(item, note: "この動画はこの端末で再生できません")
            }
        default:
            message = "表示できません"
        }
    }

    /// ビューアを閉じる。閉じて、写しを消し、開いていた取得元を無効にする（動画の確かめから戻っても出ない）。取得は取り消さない。後から開き始めた別の物は無効にしない
    public func close() {
        clearShown()
        app.mediaStore.removeExportCopies()
        if let current { app.media.invalidateOpen(current) }   // もう無効な取得元なら、何も起きない
    }

    /// app.media.state が変わるたびに、**init でつないだ1か所だけ**が呼ぶ（画面からは呼ばない）。.done は、その取得元の openToken をまだ扱っていなければ open を1回（同じ番号の .done がもう一度来ても何もしない）。
    /// .failed は、同じく1回だけ app.showToast（「開けませんでした: <message>」）。.startFailed は、同じく1回だけ「通信中のPCに接続できませんでした」。ほかの状態では何もしない。
    /// **今の取得元の知らせだけを扱う**（片付けの後や、別の物を開いた後に遅れて来た知らせは、番号も覚えず、文も出さない）
    public func mediaStateChanged(_ state: MediaState) async {
        switch state {
        case .done(let origin, _, _, _, _):
            guard app.media.isCurrent(origin), lastDoneToken != origin.openToken else { return }
            lastDoneToken = origin.openToken
            await open(origin)
        case .failed(let origin, let text):
            guard app.media.isCurrent(origin), lastFailedToken != origin.openToken else { return }
            lastFailedToken = origin.openToken
            app.showToast("開けませんでした: " + text)
        case .startFailed(let origin):
            guard app.media.isCurrent(origin), lastStartFailedToken != origin.openToken else { return }
            lastStartFailedToken = origin.openToken
            app.showToast("通信中のPCに接続できませんでした")
        case .idle, .fetching:
            return
        }
    }

    /// 止める規則をコンパイルできなかった。**今出している HTML がその取得元のものであるときだけ**、読み込まずに閉じて「表示できません」（設計 7.2）。違えば何もしない
    public func htmlRulesFailed(for origin: MediaOrigin) {
        guard case .html(let item)? = presented, item.origin == origin else { return }
        close()
        message = "表示できません"
    }

    /// 規則ができた時に、読み込みを始めてよいか（今出している HTML が、その取得元のものであるときだけ true）
    public func shouldLoadHTML(for origin: MediaOrigin) -> Bool {
        guard case .html(let item)? = presented else { return false }
        return item.origin == origin
    }

    /// 片付け（設計 7.6 の片付けの表のビューアの行）。①は何もしない。② は、今のビューアがその PC の画像・動画・HTML のときだけ閉じる（文だけの時は、残す）。③ は、開いているものがあれば閉じる
    public func sweep(_ scope: SweepScope) {
        switch scope {
        case .transportLost:
            return
        case .machine(let source, _):
            guard presentedItem?.origin.source == source else { return }
            close()
        case .all:
            guard hasContent else { return }
            close()
        }
    }

    // MARK: 内部

    /// 今出している項目（表示の無い文だけの時は nil）
    private var presentedItem: Item? {
        switch presented {
        case .image(let i)?, .video(let i)?, .html(let i)?, .exportOnly(let i, _)?: return i
        case nil: return nil
        }
    }

    /// 出している物・文・知らせ（時計も）を消す
    private func clearShown() {
        presented = nil
        message = nil
        noticeTask?.cancel()
        noticeTask = nil
        notice = nil
    }

    /// 出すための置き場の記録。今の取得元でなければ nil（何も言わない）。期限を過ぎていれば、期限切れの文を出して nil
    private func lookupOrExpire(_ origin: MediaOrigin) -> Found? {
        guard app.media.isCurrent(origin) else { return nil }
        guard let found = app.mediaStore.lookup(id: origin.cacheId) else {
            message = "ファイルの期限が切れました。もう一度開いてください"
            return nil
        }
        return found
    }

    /// 出す直前の1か所（画像・HTML・動画・文だけ）。今も有効で、期限内なら、項目を作って make で出す物を決める
    private func showIfCurrent(_ origin: MediaOrigin, make: (Item) -> Presentation) {
        guard let found = lookupOrExpire(origin) else { return }
        let item = Item(url: found.url, name: found.name, mime: found.mime,
                        kind: MediaKind(rawValue: found.kind) ?? .other,
                        remaining: MediaText.remaining(until: found.expires, now: app.deps.now()), origin: origin)
        presented = make(item)
    }

    /// 画像を、開く前に CGImageSource で読む（大きさが取れるか）。読めなければ false
    private static func imageReadable(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return false }
        return props[kCGImagePropertyPixelWidth] != nil
    }
}

/// 置き場の記録（SecureMediaStore.lookup の結果）
private typealias Found = (url: URL, name: String, mime: String, kind: String, expires: Date)
