import XCTest
import Network
import Synchronization
import WebKit
import IkesuFeatures
@testable import Ikesu

/// `ikesu-local://` の答え（LocalSchemeHandler）と、HTML の守り（設計 7.2）。
/// 守りつきは、本物の組み立て（HtmlViewer.makeWebView・規則・移動の守り）で読ませる。対照は、同じ HTML を守りの無い WKWebView で読ませる。
@MainActor final class LocalSchemeHandlerTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: 答え（LocalSchemeHandler）

    /// 配る URL は、charset の無い日本語の HTML を UTF-8 として出す（文字化けしない）
    func testEntryServesUTF8WithoutMetaCharset() async throws {
        let file = folder.appendingPathComponent("index.html")
        try "<p id=\"mark\">日本語のテキスト</p>".write(to: file, atomically: true, encoding: .utf8)
        let web = Self.webView(file: file, configuration: WKWebViewConfiguration())
        let waiter = LoadWaiter()
        web.navigationDelegate = waiter
        await waiter.load(LocalContentPolicy.entryURL, in: web)
        let charset = try await web.evaluateJavaScript("document.characterSet") as? String
        let text = try await web.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertEqual(charset, "UTF-8")
        XCTAssertEqual(text, "日本語のテキスト")
    }

    /// 配る URL 以外（利用者名・問い合わせ付きを含む）は 403 で、本文は出ない
    func testOtherURLsGetForbiddenWithoutBody() async throws {
        let file = folder.appendingPathComponent("index.html")
        try "<p id=\"mark\">秘密の本文</p>".write(to: file, atomically: true, encoding: .utf8)
        let web = Self.webView(file: file, configuration: WKWebViewConfiguration())
        let waiter = LoadWaiter()
        web.navigationDelegate = waiter
        for other in ["ikesu-local://local/other.html", "ikesu-local://local/index.html?x=1", "ikesu-local://user@local/index.html"] {
            await waiter.load(URL(string: other)!, in: web)
            let text = try await web.evaluateJavaScript("document.body ? document.body.innerText : ''") as? String ?? ""
            XCTAssertFalse(text.contains("秘密の本文"), other)
        }
    }

    // MARK: 守り（守りつきの組み立て。対照は守りの無い WKWebView）

    /// 守りの組み立て。full = 本物（makeWebView・規則・読み込み）、cspOnly = 本物の作りで規則を入れない、rulesOnly = CSP の無い応答で規則だけ
    private enum GuardMode { case full, cspOnly, rulesOnly }

    /// 1つの通信のしかたを、1つの試験で確かめる（守りつき = full の組み立て）
    private func runCase(_ kind: CommCase) async throws -> (guarded: Int, control: Int, notice: String?) {
        let r = try await runMode(kind, mode: .full)
        CommTable.record(kind.label, guarded: r.guarded, control: r.control)
        return r
    }

    /// 守りつきと対照を同時に読ませる。それぞれ別の HTTP サーバー（数が混ざらない）と、別の WKWebView。
    /// 守りつき = 印が ran になってから2秒の間に届いた要求の数（0 が正しい）。対照 = 同じ HTML を守りの無い WKWebView で読ませ、届くまで最大2秒待つ。
    private func runMode(_ kind: CommCase, mode: GuardMode) async throws -> (guarded: Int, control: Int, notice: String?) {
        let guardServer = try await LoopbackServer.start()
        let controlServer = try await LoopbackServer.start()
        defer {
            guardServer.stop()
            controlServer.stop()
        }
        let dir = folder!
        async let guardSide = Self.guardedRun(kind, mode: mode, server: guardServer, folder: dir)
        async let controlSide = Self.controlRun(kind, server: controlServer)
        let (g, control) = try await (guardSide, controlSide)
        return (g.hits, control, g.notice)
    }

    /// 守りつきの側。印が ran になってから2秒の間に届いた要求を数える（設計 7.2 の 1）。知らせは3秒で消えるので、窓の後に読む
    private static func guardedRun(_ kind: CommCase, mode: GuardMode, server: LoopbackServer, folder: URL) async throws -> (hits: Int, notice: String?) {
        let html = page(kind.action, port: server.port)
        let file = folder.appendingPathComponent(UUID().uuidString + ".html")
        try html.write(to: file, atomically: true, encoding: .utf8)
        let viewer = ViewerModel(app: makeApp(folder: folder), probe: NeverProbe())
        var keep: AnyObject?   // WKWebView は移動の守りを弱く持つので、読み終えるまで生かす
        let web: WKWebView
        switch mode {
        case .full:
            let (w, nav) = HtmlViewer.makeWebView(file: file, viewer: viewer)
            keep = nav
            web = w
            let compiled = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
            HtmlViewer.load(try XCTUnwrap(compiled, "規則が入る"), into: web)
        case .cspOnly:
            let (w, nav) = HtmlViewer.makeWebView(file: file, viewer: viewer)
            keep = nav
            web = w
            web.load(URLRequest(url: LocalContentPolicy.entryURL))
        case .rulesOnly:
            web = WKWebView(frame: .zero, configuration: plainConfiguration(html: html))
            let compiled = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
            HtmlViewer.load(try XCTUnwrap(compiled, "規則が入る"), into: web)
        }
        let ran = await waitForMark(web)
        XCTAssertEqual(ran, "ran", "印が ran になる（試す処理が走った）")
        try await Task.sleep(for: .seconds(2))
        let hits = server.hitCount
        let notice = viewer.notice
        web.stopLoading()
        withExtendedLifetime(keep) {}
        return (hits, notice)
    }

    /// 対照の側。守りの無い WKWebView で同じ HTML を読ませ、要求が届くまで最大2秒待つ（届けば、その通信のしかたは確かめ済み）
    private static func controlRun(_ kind: CommCase, server: LoopbackServer) async -> Int {
        let web = WKWebView(frame: .zero, configuration: plainConfiguration(html: page(kind.action, port: server.port)))
        let waiter = LoadWaiter()
        web.navigationDelegate = waiter
        await waiter.load(LocalContentPolicy.entryURL, in: web)
        _ = await waitForMark(web)
        let hits = await waitForHits(server, above: 0, within: .seconds(2))
        web.stopLoading()
        return hits
    }

    func testImageRequestIsBlocked() async throws {
        let r = try await runCase(.image)
        XCTAssertEqual(r.guarded, 0)
    }

    func testFetchIsBlocked() async throws {
        let r = try await runCase(.fetch)
        XCTAssertEqual(r.guarded, 0)
    }

    func testXMLHttpRequestIsBlocked() async throws {
        let r = try await runCase(.xhr)
        XCTAssertEqual(r.guarded, 0)
    }

    func testStylesheetLinkIsBlocked() async throws {
        let r = try await runCase(.stylesheet)
        XCTAssertEqual(r.guarded, 0)
    }

    func testScriptSourceIsBlocked() async throws {
        let r = try await runCase(.script)
        XCTAssertEqual(r.guarded, 0)
    }

    func testIframeIsBlocked() async throws {
        let r = try await runCase(.iframe)
        XCTAssertEqual(r.guarded, 0)
    }

    /// リンクのクリックは届かず、断ったことがビューアの中の知らせになる（3 秒の文）
    func testLinkClickIsBlockedAndNoticed() async throws {
        let r = try await runCase(.linkClick)
        XCTAssertEqual(r.guarded, 0)
        XCTAssertEqual(r.notice, "安全表示のため外部リンクは開きません")
    }

    /// フォームの送信は、CSP（form-action 'none'）が移動の判定の前に止める。だから、断ったという知らせは出ない（設計 6.7 と食い違う。報告に書く）。ここでは届かないことだけを見る
    func testFormSubmitIsBlocked() async throws {
        let r = try await runCase(.formSubmit)
        XCTAssertEqual(r.guarded, 0)
    }

    /// window.open は、利用者の操作なしでは、ポップアップの制限で窓が作られない（createWebViewWith に来ない）。届かないことだけを見る。
    func testWindowOpenIsBlocked() async throws {
        let r = try await runCase(.windowOpen)
        XCTAssertEqual(r.guarded, 0)
    }

    func testLocationHrefIsBlockedAndNoticed() async throws {
        let r = try await runCase(.locationHref)
        XCTAssertEqual(r.guarded, 0)
        XCTAssertEqual(r.notice, "安全表示のため外部リンクは開きません")
    }

    func testMetaRefreshIsBlockedAndNoticed() async throws {
        let r = try await runCase(.metaRefresh)
        XCTAssertEqual(r.guarded, 0)
        XCTAssertEqual(r.notice, "安全表示のため外部リンクは開きません")
    }

    func testWebSocketIsBlocked() async throws {
        let r = try await runCase(.webSocket)
        XCTAssertEqual(r.guarded, 0)
    }

    func testBeaconIsBlocked() async throws {
        let r = try await runCase(.beacon)
        XCTAssertEqual(r.guarded, 0)
    }

    func testDownloadLinkIsBlockedAndNoticed() async throws {
        let r = try await runCase(.download)
        XCTAssertEqual(r.guarded, 0)
        XCTAssertEqual(r.notice, "安全表示のため外部リンクは開きません")
    }

    /// 配る URL のファイルが無いときは、応答も本文も出さず、答えを失敗にする（空の本文で終えない）
    func testMissingFileFailsTheSchemeTask() {
        let handler = LocalSchemeHandler(file: folder.appendingPathComponent("missing.html"))
        let task = FakeSchemeTask(url: LocalContentPolicy.entryURL)
        handler.webView(WKWebView(frame: .zero), start: task)
        XCTAssertNotNil(task.failure)
        XCTAssertFalse(task.finished)
        XCTAssertNil(task.response)
    }

    /// 配る URL のファイルがあるときは、応答と本文を出して終える（上の試験と対になる）
    func testPresentFileFinishesTheSchemeTask() throws {
        let file = folder.appendingPathComponent("index.html")
        try "<p>本文</p>".write(to: file, atomically: true, encoding: .utf8)
        let handler = LocalSchemeHandler(file: file)
        let task = FakeSchemeTask(url: LocalContentPolicy.entryURL)
        handler.webView(WKWebView(frame: .zero), start: task)
        XCTAssertNil(task.failure)
        XCTAssertTrue(task.finished)
        XCTAssertEqual(task.body, Data("<p>本文</p>".utf8))
    }

    /// 配る URL の中身が読めない（ファイルが無い）ときは、空の本文で通さず、読み込みを失敗にする
    func testMissingFileFailsTheLoad() async throws {
        let web = Self.webView(file: folder.appendingPathComponent("missing.html"), configuration: WKWebViewConfiguration())
        let waiter = LoadWaiter()
        web.navigationDelegate = waiter
        await waiter.load(LocalContentPolicy.entryURL, in: web)
        XCTAssertTrue(waiter.failed)
    }

    /// 規則だけで（CSP の無い応答に対して）通信が止まる。対照（規則の無い同じ構成）では届く。規則は HtmlViewer.load を通して入れる
    func testRulesAloneStopFetchWithoutCSP() async throws {
        let r = try await runMode(.fetch, mode: .rulesOnly)
        XCTAssertEqual(r.guarded, 0, "規則が fetch を止める")
        XCTAssertGreaterThan(r.control, 0, "対照（規則の無い同じ構成）では届く")
    }

    /// CSP だけで（規則を入れずに）fetch が止まる。作りは本物（HtmlViewer.makeWebView）で、対照（守りの無い構成）では届く（設計 7.2 の 4）
    func testCSPAloneStopsFetch() async throws {
        let r = try await runMode(.fetch, mode: .cspOnly)
        XCTAssertEqual(r.guarded, 0, "CSP が fetch を止める")
        XCTAssertGreaterThan(r.control, 0, "対照（守りの無い構成）では届く")
    }

    /// 同じページの中の # のリンクは、知らせを出さず、ページの中の位置（location.hash）を変える。守りつきの読み込みで試す
    func testInPageAnchorMovesWithoutNotice() async throws {
        let file = folder.appendingPathComponent(UUID().uuidString + ".html")
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body><p id="mark">before</p>
        <a id="go" href="#there">go</a><div style="height:3000px"></div><h2 id="there">there</h2>
        <script>
        document.addEventListener('DOMContentLoaded', function () {
          document.getElementById('mark').textContent = 'ran';
          document.getElementById('go').click();
        });
        </script></body></html>
        """
        try html.write(to: file, atomically: true, encoding: .utf8)
        let viewer = ViewerModel(app: Self.makeApp(folder: folder), probe: NeverProbe())
        let (web, navigation) = HtmlViewer.makeWebView(file: file, viewer: viewer)
        let compiled = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
        HtmlViewer.load(try XCTUnwrap(compiled, "規則が入る"), into: web)
        let mark = await Self.waitForMark(web)
        XCTAssertEqual(mark, "ran")
        var hash: String?
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            hash = try? await web.evaluateJavaScript("location.hash") as? String
            if hash == "#there" { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(hash, "#there", "ページの中の位置が変わる")
        XCTAssertNil(viewer.notice, "ページの中の移動では、外部リンクの知らせを出さない")
        web.stopLoading()
        withExtendedLifetime(navigation) {}
    }

    /// 2つ目のビューアで、1つ目の HTML が localStorage と cookie に書いた値が読めない（保存領域は、ビューアごとに新しい）
    func testSecondViewerCannotReadFirstViewersStorage() async throws {
        let app = Self.makeApp(folder: folder)
        let viewer = ViewerModel(app: app, probe: NeverProbe())
        let writeFile = folder.appendingPathComponent("write.html")
        try Self.storagePage(write: true).write(to: writeFile, atomically: true, encoding: .utf8)
        let (first, firstNav) = HtmlViewer.makeWebView(file: writeFile, viewer: viewer)
        let compiled1 = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
        let rules1 = try XCTUnwrap(compiled1)
        HtmlViewer.load(rules1, into: first)
        let firstMark = await Self.waitForMark(first)
        XCTAssertEqual(firstMark, "written")
        first.stopLoading()
        withExtendedLifetime(firstNav) {}

        let readFile = folder.appendingPathComponent("read.html")
        try Self.storagePage(write: false).write(to: readFile, atomically: true, encoding: .utf8)
        let (second, secondNav) = HtmlViewer.makeWebView(file: readFile, viewer: viewer)
        let compiled2 = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
        let rules2 = try XCTUnwrap(compiled2)
        HtmlViewer.load(rules2, into: second)
        let secondMark = await Self.waitForMark(second)
        XCTAssertEqual(secondMark, "ran")
        let stored = try await second.evaluateJavaScript("document.getElementById('mark').dataset.seen || ''") as? String
        XCTAssertFalse(stored?.contains("v1") ?? true, "前のビューアの値が見えない（読めた値: \(stored ?? "nil")）")
        second.stopLoading()
        withExtendedLifetime(secondNav) {}
    }

    // MARK: 全部の通信のしかたの表（最後に出す。確かめ済みが 0 件なら失敗）

    func testzCommunicationSummary() {
        let rows = CommTable.rows
        print("| 通信のしかた | 守りつき（2秒の要求数） | 対照（届いたか） | 判定 |")
        print("|---|---|---|---|")
        for row in rows {
            let verdict = row.guarded == 0 && row.control > 0 ? "確かめ済み" : "未検証"
            print("| \(row.label) | \(row.guarded) | \(row.control) | \(verdict) |")
        }
        let confirmed = rows.filter { $0.guarded == 0 && $0.control > 0 }.count
        XCTAssertGreaterThan(confirmed, 0, "確かめ済みが 0 件")
    }

    // MARK: 準備

    private static func makeApp(folder: URL) -> AppModel {
        AppModel(makeTestDependencies(cover: PrivacyCoverWindow(), secrets: MemorySecrets(),
                                      operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                      machinesFile: folder.appendingPathComponent("machines.json"),
                                      mediaRoot: folder))
    }

    /// 配る URL の答えだけを、このファイルから返す WebView（LocalSchemeHandler を使う。守りは付けない）
    private static func webView(file: URL, configuration: WKWebViewConfiguration) -> WKWebView {
        configuration.setURLSchemeHandler(LocalSchemeHandler(file: file), forURLScheme: "ikesu-local")
        return WKWebView(frame: .zero, configuration: configuration)
    }

    /// 対照の設定: 同じ独自スキームで、同じ HTML を、守りの無い応答（CSP も規則も無し）で返す
    private static func plainConfiguration(html: String) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(PlainPageHandler(html: Data(html.utf8)), forURLScheme: "ikesu-local")
        return config
    }

    /// 試す HTML。本文の印（mark）は、試す処理の直前に ran になる。URL は 127.0.0.1 のサーバーを指す
    private static func page(_ action: String, port: Int) -> String {
        let base = "http://127.0.0.1:\(port)"
        let ws = "ws://127.0.0.1:\(port)"
        let js = action.replacingOccurrences(of: "BASE", with: base).replacingOccurrences(of: "WS", with: ws)
        return """
        <!doctype html><html><head><meta charset="utf-8"></head><body><p id="mark">before</p>
        <script>
        function ran() { document.getElementById('mark').textContent = 'ran'; }
        document.addEventListener('DOMContentLoaded', function () { ran(); \(js) });
        </script></body></html>
        """
    }

    /// localStorage と cookie を書く（write）か、読んで印に書く（読み）HTML
    private static func storagePage(write: Bool) -> String {
        if write {
            return """
            <!doctype html><html><head><meta charset="utf-8"></head><body><p id="mark">before</p>
            <script>
            localStorage.setItem('secret', 'v1'); document.cookie = 'secret=v1';
            document.getElementById('mark').textContent = 'written';
            </script></body></html>
            """
        }
        return """
        <!doctype html><html><head><meta charset="utf-8"></head><body><p id="mark">before</p>
        <script>
        var seen = (localStorage.getItem('secret') || '') + '|' + document.cookie;
        document.getElementById('mark').dataset.seen = seen;
        document.getElementById('mark').textContent = 'ran';
        </script></body></html>
        """
    }

    /// 印が ran か written になるまで待つ（最大 5 秒。状態を見て待つ）
    private static func waitForMark(_ web: WKWebView) async -> String? {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let text = try? await web.evaluateJavaScript("document.getElementById('mark') ? document.getElementById('mark').textContent : ''") as? String,
               text == "ran" || text == "written" {
                return text
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    /// 要求の数が above より増えるまで待つ（最大 within。増えなければ、そのときの増分を返す）
    private static func waitForHits(_ server: LoopbackServer, above: Int, within: Duration) async -> Int {
        let deadline = ContinuousClock.now + within
        while ContinuousClock.now < deadline, server.hitCount == above {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return server.hitCount - above
    }
}

/// 通信のしかた（14 通り）。action は、試す処理（BASE は HTTP の基の URL、WS は WebSocket の基の URL に置き換える）
enum CommCase {
    case image, fetch, xhr, stylesheet, script, iframe, linkClick, formSubmit, windowOpen, locationHref, metaRefresh, webSocket, beacon, download

    var label: String {
        switch self {
        case .image: "img"
        case .fetch: "fetch"
        case .xhr: "XMLHttpRequest"
        case .stylesheet: "link stylesheet"
        case .script: "script src"
        case .iframe: "iframe"
        case .linkClick: "リンクのクリック"
        case .formSubmit: "フォームの送信"
        case .windowOpen: "window.open"
        case .locationHref: "location.href"
        case .metaRefresh: "meta refresh"
        case .webSocket: "WebSocket"
        case .beacon: "navigator.sendBeacon"
        case .download: "download 属性つきリンク"
        }
    }

    var action: String {
        switch self {
        case .image:
            "var i = new Image(); i.src = 'BASE/img.png'; document.body.appendChild(i);"
        case .fetch:
            "fetch('BASE/fetch').catch(function () {});"
        case .xhr:
            "var x = new XMLHttpRequest(); x.open('GET', 'BASE/xhr'); x.onerror = function () {}; x.send();"
        case .stylesheet:
            "var l = document.createElement('link'); l.rel = 'stylesheet'; l.href = 'BASE/a.css'; document.head.appendChild(l);"
        case .script:
            "var s = document.createElement('script'); s.src = 'BASE/a.js'; document.head.appendChild(s);"
        case .iframe:
            "var f = document.createElement('iframe'); f.src = 'BASE/frame.html'; document.body.appendChild(f);"
        case .linkClick:
            "var a = document.createElement('a'); a.href = 'BASE/click'; document.body.appendChild(a); a.click();"
        case .formSubmit:
            "var f = document.createElement('form'); f.action = 'BASE/submit'; f.method = 'get'; document.body.appendChild(f); f.submit();"
        case .windowOpen:
            "window.open('BASE/open');"
        case .locationHref:
            "location.href = 'BASE/loc';"
        case .metaRefresh:
            "var m = document.createElement('meta'); m.httpEquiv = 'refresh'; m.content = '0;url=BASE/meta'; document.head.appendChild(m);"
        case .webSocket:
            "try { new WebSocket('WS/ws'); } catch (e) {}"
        case .beacon:
            "navigator.sendBeacon('BASE/beacon', 'x');"
        case .download:
            "var a = document.createElement('a'); a.href = 'BASE/dl'; a.download = 'x.bin'; document.body.appendChild(a); a.click();"
        }
    }
}

/// 試験の表（通信のしかたごとの、守りつきの要求数と対照で届いた数）
@MainActor enum CommTable {
    struct Row { let label: String; let guarded: Int; let control: Int }
    private(set) static var rows: [Row] = []
    static func record(_ label: String, guarded: Int, control: Int) {
        rows.append(Row(label: label, guarded: guarded, control: control))
    }
}

/// 受けた接続の数。Sendable な箱（Mutex を持つ）で、NW の待ち受けの側と試験の側から読む
final class HitCounter: Sendable {
    private let value = Mutex<Int>(0)
    var count: Int { value.withLock { $0 } }
    func add() { value.withLock { $0 += 1 } }
}

/// 試験用の HTTP サーバー。127.0.0.1 だけで待ち受け、ポートは OS に選ばせる。受けた接続の数を数える。外のサイトへはつながない
@MainActor final class LoopbackServer {
    private let listener: NWListener
    private let counter: HitCounter
    let port: Int

    var hitCount: Int { counter.count }

    private init(listener: NWListener, counter: HitCounter, port: Int) {
        self.listener = listener
        self.counter = counter
        self.port = port
    }

    static func start() async throws -> LoopbackServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let counter = HitCounter()
        let response = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\nok".utf8)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            // 要求が届いたものだけを数える（接続だけで、要求の無い先読みの接続は数えない）
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                guard let data, !data.isEmpty else { return }
                counter.add()
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        let port: Int = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: .global())
        }
        return LoopbackServer(listener: listener, counter: counter, port: port)
    }

    func stop() {
        listener.cancel()
    }
}

/// 対照の配り手。どの要求にも、同じ HTML を守り（CSP・規則）無しで返す
final class PlainPageHandler: NSObject, WKURLSchemeHandler {
    let html: Data
    init(html: Data) {
        self.html = html
        super.init()
    }
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "text/html; charset=utf-8"]) else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        task.didReceive(response)
        task.didReceive(html)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// 読み込みの終わり（成功でも失敗でも）を待つ。試験の中だけで使う
@MainActor final class LoadWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    /// 読み込みが失敗で終わったか
    private(set) var failed = false
    func load(_ url: URL, in web: WKWebView) async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            web.load(URLRequest(url: url))
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(failed: false) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish(failed: true) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish(failed: true) }
    private func finish(failed: Bool) {
        self.failed = failed
        continuation?.resume()
        continuation = nil
    }
}

/// 動画の確かめを使わない試験用（HTML の試験では呼ばれない）
struct NeverProbe: VideoProbing {
    func probe(url: URL) async -> (playable: Bool, seconds: Double) { (false, 0) }
}

/// 答えを受け取る相手の偽物（WKURLSchemeTask）。受けた応答・本文・終わり・失敗を記録する
final class FakeSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private(set) var response: URLResponse?
    private(set) var body = Data()
    private(set) var finished = false
    private(set) var failure: (any Error)?
    init(url: URL) {
        request = URLRequest(url: url)
        super.init()
    }
    func didReceive(_ response: URLResponse) { self.response = response }
    func didReceive(_ data: Data) { body.append(data) }
    func didFinish() { finished = true }
    func didFailWithError(_ error: any Error) { failure = error }
}
