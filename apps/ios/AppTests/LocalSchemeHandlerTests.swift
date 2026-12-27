import XCTest
import Network
import Synchronization
import WebKit
import IkesuFeatures
import IkesuLink
@testable import Ikesu

/// `ikesu-local://` の答え（LocalSchemeHandler）と、HTML の守り（設計 7.2）。
/// 守りつきは、本物の組み立て（HtmlViewer.makeWebView・規則・移動の守り）で読ませる。守りを1つずつ組んだ構成は、この試験の中だけで作る。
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

    /// 配る URL のファイルが無いときは、応答も本文も出さず、答えを失敗にする（空の本文で終えない）
    func testMissingFileFailsTheSchemeTask() async throws {
        let handler = LocalSchemeHandler(file: folder.appendingPathComponent("missing.html"))
        let task = FakeSchemeTask(url: LocalContentPolicy.entryURL)
        handler.webView(WKWebView(frame: .zero), start: task)
        let failed = await Self.waitUntil { task.failure != nil }
        XCTAssertTrue(failed, "読めないので、答えが失敗で返る")
        XCTAssertFalse(task.finished)
        XCTAssertNil(task.response)
        XCTAssertEqual(task.events, ["fail"])
    }

    /// 配る URL のファイルがあるときは、応答・本文・終わりを、この順で出す
    func testPresentFileFinishesTheSchemeTask() async throws {
        let file = folder.appendingPathComponent("index.html")
        try "<p>本文</p>".write(to: file, atomically: true, encoding: .utf8)
        let handler = LocalSchemeHandler(file: file)
        let task = FakeSchemeTask(url: LocalContentPolicy.entryURL)
        handler.webView(WKWebView(frame: .zero), start: task)
        let done = await Self.waitUntil { task.finished || task.failure != nil }
        XCTAssertTrue(done, "答えが終わる")
        XCTAssertNil(task.failure)
        XCTAssertEqual(task.events, ["response", "data", "finish"])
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

    // MARK: 大きいファイル（15 MiB）の読み込み

    /// 上限ちょうどの 15 MiB の HTML を置く（読み込みに時間がかかる大きさ）
    private func writeLargeHTML() throws -> URL {
        let file = folder.appendingPathComponent("large.html")
        let line = String(repeating: "a", count: 1023) + "\n"
        let text = "<p>大きい</p>" + String(repeating: line, count: 15 * 1024)
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    /// start は、大きいファイルを読み終える前に戻る（その時点で、まだ応答は来ていない。読み込みは MainActor の外で行う）
    func testStartReturnsBeforeLargeFileIsRead() throws {
        let file = try writeLargeHTML()
        let handler = LocalSchemeHandler(file: file)
        let task = FakeSchemeTask(url: LocalContentPolicy.entryURL)
        handler.webView(WKWebView(frame: .zero), start: task)
        XCTAssertTrue(task.events.isEmpty, "start から戻った時、まだ応答が来ていない")
        XCTAssertEqual(handler.startedCount, 1)
    }

    /// 止めずに待つと、大きいファイルの応答が、応答・本文・終わりの順に全部届く
    func testLargeFileAnswerArrivesInOrderWhenNotStopped() async throws {
        let file = try writeLargeHTML()
        let handler = LocalSchemeHandler(file: file)
        let task = FakeSchemeTask(url: LocalContentPolicy.entryURL)
        handler.webView(WKWebView(frame: .zero), start: task)
        let done = await Self.waitUntil { task.finished || task.failure != nil }
        XCTAssertTrue(done, "答えが終わる")
        XCTAssertEqual(task.events, ["response", "data", "finish"])
        let whole = try Data(contentsOf: file)
        XCTAssertEqual(task.body.count, whole.count, "全部の本文が届く")
    }

    /// 読み込みの途中で止めると、読み込みは取り消され、止めた後に応答も失敗も呼ばれない。
    /// 名前つきのパイプを読ませる: 書き手が書くまで読み終わらないので、「読んでいる途中で止めた」が、混んだ Mac でも必ず作れる
    func testStopDuringReadCallsNothingAfterward() async throws {
        let file = folder.appendingPathComponent("pipe.html")
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        let handler = LocalSchemeHandler(file: file)
        let task = FakeSchemeTask(url: LocalContentPolicy.entryURL)
        let web = WKWebView(frame: .zero)
        handler.webView(web, start: task)
        // 書き手は、読み手が開いた後でだけ開ける（それまでは ENXIO）。開けたら、読み手は中身を待って止まっている
        var writer: Int32 = -1
        let reading = await Self.waitUntil {
            writer = open(file.path, O_WRONLY | O_NONBLOCK)
            return writer >= 0
        }
        XCTAssertTrue(reading, "読み込みが始まる")
        handler.webView(web, stop: task)
        XCTAssertEqual(handler.finishedReads, 0, "まだ読み終わっていない")
        // 読み手を起こす。読み手が、待つ前に取り消しへ気づいて閉じていれば、書けない（それでよい。SIGPIPE で試験ごと落ちないようにする）
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        _ = write(writer, "<p>", 3)
        close(writer)
        let settled = await Self.waitUntil { handler.finishedReads == 1 }
        XCTAssertTrue(settled, "読み込みの後片付けが終わる")
        XCTAssertEqual(handler.cancelledReads, 1, "読み込みは取り消された（最後まで読んでいない）")
        XCTAssertEqual(task.events, [], "止めた後は、応答も失敗も呼ばれない")
    }

    /// 応答の途中（応答を受けた後・本文の前）で止められたら、本文と終わりは呼ばれない（応答の1つ1つの前に、まだ待っているかを確かめる）
    func testStopInsideTheAnswerStopsTheRest() async throws {
        let file = folder.appendingPathComponent("small.html")
        try "<p>本文</p>".write(to: file, atomically: true, encoding: .utf8)
        let handler = LocalSchemeHandler(file: file)
        let task = FakeSchemeTask(url: LocalContentPolicy.entryURL)
        task.onDidReceiveResponse = { handler.webView(WKWebView(frame: .zero), stop: task) }
        handler.webView(WKWebView(frame: .zero), start: task)
        let settled = await Self.waitUntil { handler.finishedReads == 1 }
        XCTAssertTrue(settled, "読み込みが終わり、答えの処理に戻る")
        XCTAssertEqual(task.events, ["response"], "応答の後で止められたので、本文と終わりは呼ばれない")
    }

    /// 読み込みの途中で、ビューアを閉じても落ちない（WebKit が読み込みを止め、後片付けが終わる）
    func testClosingWhileLargeFileLoadsDoesNotCrash() async throws {
        let file = try writeLargeHTML()
        let handler = LocalSchemeHandler(file: file)
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: "ikesu-local")
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.load(URLRequest(url: LocalContentPolicy.entryURL))
        let started = await Self.waitUntil { handler.startedCount == 1 }
        XCTAssertTrue(started, "読み込みが始まる")
        HtmlViewer.dismantleUIView(web, coordinator: HtmlViewer.Coordinator())
        let settled = await Self.waitUntil { handler.finishedReads == 1 }
        XCTAssertTrue(settled, "閉じた後、読み込みの後片付けが終わる（落ちない）")
        withExtendedLifetime(handler) {}
    }

    // MARK: 守り（守りの構成ごとに、14 通りを同時に読ませる。待ちは1回）
    // この4つの試験は標準の上限（5秒）を超えてよい（slow-tests.d/html-viewer.txt）。速くできない理由: 届かないことを見る窓が2秒（設計 7.2）あり、
    // その前に、守りつきと対照を合わせて 28 個の WebView（それぞれ別のプロセス）が起きるのを待つ

    /// 守りの構成。full = 本物（makeWebView・規則・移動の守り）、cspOnly = CSP だけ（移動の守りも規則も無い）、rulesOnly = 規則だけ（CSP の無い応答）、navOnly = 移動の守りだけ（CSP の無い応答）。構成は、この試験の中で組み立てる
    private enum GuardConfig: CaseIterable, CustomStringConvertible {
        case full, cspOnly, rulesOnly, navOnly
        var description: String {
            switch self {
            case .full: "full（本物）"
            case .cspOnly: "cspOnly（CSP だけ）"
            case .rulesOnly: "rulesOnly（規則だけ）"
            case .navOnly: "navOnly（移動の断りだけ）"
            }
        }
    }

    /// 構成ごとの期待値（届いた物・出る知らせ・対照で届かない物＝未検証）。試験の結果は、これと比べる
    private struct Expectation {
        let arrived: Set<String>
        let notices: [String: String]
        let unverified: Set<String>
    }
    private static let expectations: [GuardConfig: Expectation] = [
        .full: Expectation(arrived: [], notices: [
            "リンクのクリック": noticeText, "location.href": noticeText,
            "meta refresh": noticeText, "download 属性つきリンク": noticeText,
        ], unverified: ["window.open"]),
        .cspOnly: Expectation(arrived: ["download 属性つきリンク", "location.href", "meta refresh", "リンクのクリック"], notices: [:], unverified: ["window.open"]),
        .rulesOnly: Expectation(arrived: [], notices: [:], unverified: ["window.open"]),
        .navOnly: Expectation(arrived: ["fetch", "XMLHttpRequest", "img", "script src", "link stylesheet", "WebSocket", "navigator.sendBeacon"], notices: [
            "リンクのクリック": noticeText, "location.href": noticeText, "meta refresh": noticeText,
            "download 属性つきリンク": noticeText, "iframe": noticeText, "フォームの送信": noticeText,
        ], unverified: ["window.open"]),
    ]

    /// 1つの通信のしかたの結果。印（ran）・守りつきで届いたか・出た知らせ
    private struct GuardResult {
        let ran: Bool
        let arrived: Bool
        let notice: String?
    }

    /// 1つの構成の結果。守りつき（14通り）と対照（守りの無い構成。通信のしかたごとに届いたか）
    private struct ConfigRun {
        let guarded: [CommCase: GuardResult]
        let control: [CommCase: Bool]
        /// 1バイトでも届いた接続の数（守りつき・対照の、それぞれのサーバー）
        let guardedConnectionsWithBytes: Int
        let controlConnectionsWithBytes: Int
    }

    /// 規則を1つ作る（本物の規則の文）。できなければ試験を失敗にする
    static func compiledRules() async throws -> WKContentRuleList {
        let rules = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
        return try XCTUnwrap(rules, "規則が入る")
    }

    /// 1つの構成を、守りつきと対照で同時に読ませ、2秒の窓の後に結果を集める（待ちは、印を待つ1回と、窓の1回）
    private func runConfig(_ config: GuardConfig) async throws -> ConfigRun {
        let expect = Self.expectations[config]!
        let needsRules = config == .full || config == .rulesOnly
        let rules: WKContentRuleList? = needsRules ? try await Self.compiledRules() : nil
        let origin = try await Self.makeOrigin()
        let guardServer = try await LoopbackServer.start()
        let controlServer = try await LoopbackServer.start()
        defer {
            guardServer.stop()
            controlServer.stop()
        }
        let app = Self.makeApp(folder: folder)
        let dir = folder!
        async let guarded = Self.readGuarded(config, expect: expect, server: guardServer, rules: rules, origin: origin, app: app, folder: dir)
        async let control = Self.readControl(server: controlServer)
        let results = try await ConfigRun(guarded: guarded, control: control,
                                          guardedConnectionsWithBytes: guardServer.connectionsWithBytes,
                                          controlConnectionsWithBytes: controlServer.connectionsWithBytes)
        return results
    }

    /// 守りつきの側。14 通りを同時に読ませ、印が全部立ってから2秒の窓で、届いた要求と知らせを集める（設計 7.2 の 1）。
    /// 知らせは3秒で消えるので、窓の間じゅう見て、出たものを残す
    private static func readGuarded(_ config: GuardConfig, expect: Expectation, server: LoopbackServer, rules: WKContentRuleList?, origin: MediaOrigin, app: AppModel, folder: URL) async throws -> [CommCase: GuardResult] {
        var live: [(kind: CommCase, web: WKWebView, mark: MarkBox, viewer: ViewerModel, keep: AnyObject?)] = []
        for kind in CommCase.allCases {
            let html = page(kind.action, port: server.port)
            let file = folder.appendingPathComponent("\(config.description.prefix(3))-\(kind.fileName).html")
            try html.write(to: file, atomically: true, encoding: .utf8)
            let viewer = ViewerModel(app: app, probe: NeverProbe())
            let mark = MarkBox()
            let (web, keep) = try guardedWebView(config, file: file, html: html, origin: origin, viewer: viewer, rules: rules, mark: mark)
            live.append((kind, web, mark, viewer, keep))
        }
        var notices: [CommCase: String] = [:]
        func keepNotices() {
            for item in live {
                if let notice = item.viewer.notice { notices[item.kind] = notice }
            }
        }
        // 印を待つ間も、知らせを残す。WebView のプロセスの起動がばらつくと、先に起きたページの知らせは、印が出そろう前に消える
        let allRan = await waitUntil(within: 40) {
            keepNotices()
            return live.allSatisfy(\.mark.ran)
        }
        XCTAssertTrue(allRan, "\(config): 14 通りの印が全部 ran になる")
        let windowEnd = ContinuousClock.now + .seconds(2)
        let capEnd = ContinuousClock.now + .seconds(15)
        // 窓は2秒（設計）。ただし、期待されて届く物と出る知らせは、出そろうまで（最大15秒）待つ。移動は、印のあと1.5〜2秒で届くことがあるため
        while ContinuousClock.now < capEnd {
            keepNotices()
            let seenArrivals = expect.arrived.allSatisfy { label in server.paths.contains(CommCase.allCases.first { $0.label == label }!.path) }
            let seenNotices = expect.notices.keys.allSatisfy { label in notices.keys.contains { $0.label == label } }
            if ContinuousClock.now >= windowEnd, seenArrivals, seenNotices { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        var result: [CommCase: GuardResult] = [:]
        for item in live {
            result[item.kind] = GuardResult(ran: item.mark.ran, arrived: server.paths.contains(item.kind.path), notice: notices[item.kind])
            item.web.stopLoading()
        }
        withExtendedLifetime(live.map(\.keep)) {}
        return result
    }

    /// 守りつきの構成を組み立てる。full は本物（HtmlViewer.makeWebView と HtmlViewer.load）。ほかは、この試験の中だけで守りを1つずつ組む
    @MainActor private static func guardedWebView(_ config: GuardConfig, file: URL, html: String, origin: MediaOrigin, viewer: ViewerModel, rules: WKContentRuleList?, mark: MarkBox) throws -> (WKWebView, AnyObject?) {
        switch config {
        case .full:
            let (web, navigation) = HtmlViewer.makeWebView(file: file, origin: origin, viewer: viewer)
            mark.install(on: web.configuration.userContentController)
            HtmlViewer.load(try XCTUnwrap(rules), into: web)
            return (web, navigation)
        case .cspOnly:
            let configuration = nonPersistentConfiguration()
            configuration.setURLSchemeHandler(LocalSchemeHandler(file: file), forURLScheme: "ikesu-local")
            mark.install(on: configuration.userContentController)
            let web = WKWebView(frame: .zero, configuration: configuration)
            web.load(URLRequest(url: LocalContentPolicy.entryURL))
            return (web, nil)
        case .rulesOnly:
            let configuration = plainConfiguration(html: html)
            configuration.userContentController.add(try XCTUnwrap(rules))
            mark.install(on: configuration.userContentController)
            let web = WKWebView(frame: .zero, configuration: configuration)
            web.load(URLRequest(url: LocalContentPolicy.entryURL))
            return (web, nil)
        case .navOnly:
            let configuration = plainConfiguration(html: html)
            mark.install(on: configuration.userContentController)
            let web = WKWebView(frame: .zero, configuration: configuration)
            let navigation = HtmlNavigationDelegate(viewer: viewer, origin: origin)
            web.navigationDelegate = navigation
            web.uiDelegate = navigation
            web.load(URLRequest(url: LocalContentPolicy.entryURL))
            return (web, navigation)
        }
    }

    /// 対照の側。守りの無い WKWebView で、同じ HTML を読ませ、届いた通信のしかたを集める。窓は、届くはずの通信（利用者の操作を要らないもの）が全部届くまで、最大15秒
    /// （window.open は、利用者の操作なしでは窓が開かないので、届くはずの通信に入れない）
    private static func readControl(server: LoopbackServer) async -> [CommCase: Bool] {
        var live: [(kind: CommCase, web: WKWebView, mark: MarkBox)] = []
        for kind in CommCase.allCases {
            let mark = MarkBox()
            let configuration = plainConfiguration(html: page(kind.action, port: server.port))
            mark.install(on: configuration.userContentController)
            let web = WKWebView(frame: .zero, configuration: configuration)
            web.load(URLRequest(url: LocalContentPolicy.entryURL))
            live.append((kind, web, mark))
        }
        _ = await waitUntilAll(live.map(\.mark))
        let expected = CommCase.allCases.filter { $0 != .windowOpen }
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline, !expected.allSatisfy({ server.paths.contains($0.path) }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        var result: [CommCase: Bool] = [:]
        for item in live {
            result[item.kind] = server.paths.contains(item.kind.path)
            item.web.stopLoading()
        }
        return result
    }

    /// 構成の結果を、試験の期待値と比べる。どの通信が届いたか・知らせが何か・対照で届かなかった（未検証の）通信の名前
    private func assertConfig(_ config: GuardConfig, _ run: ConfigRun, file: StaticString = #filePath, line: UInt = #line) {
        let expect = Self.expectations[config]!
        for kind in CommCase.allCases {
            XCTAssertEqual(run.guarded[kind]?.ran, true, "\(config): 印が ran（\(kind.label)）", file: file, line: line)
        }
        let arrived = Set(CommCase.allCases.filter { run.guarded[$0]?.arrived == true }.map(\.label))
        XCTAssertEqual(arrived, expect.arrived, "\(config): 守りつきで届いた通信", file: file, line: line)
        let notices = Dictionary(uniqueKeysWithValues: CommCase.allCases.compactMap { kind in run.guarded[kind]?.notice.map { (kind.label, $0) } })
        XCTAssertEqual(notices, expect.notices, "\(config): 出た知らせ", file: file, line: line)
        let unverified = Set(CommCase.allCases.filter { run.control[$0] != true }.map(\.label))
        XCTAssertEqual(unverified, expect.unverified, "\(config): 対照で届かない（未検証）通信", file: file, line: line)
        let verified = Set(CommCase.allCases.filter { run.guarded[$0]?.arrived == false && run.control[$0] == true }.map(\.label))
        XCTAssertEqual(verified, Set(CommCase.allCases.map(\.label)).subtracting(expect.arrived).subtracting(expect.unverified), "\(config): 確かめ済みの通信", file: file, line: line)
    }

    /// 本物の守り（makeWebView・規則・移動の守り）で、14 通りがすべて止まる。知らせは、移動の断りで出るものだけ
    func testFullGuardStopsAllFourteenCommunications() async throws {
        let run = try await runConfig(.full)
        assertConfig(.full, run)
        XCTAssertEqual(run.guardedConnectionsWithBytes, 0, "本番の構成: 1バイトでも届いた接続は 0（要求の行が途中までで切れた物も数える）")
        XCTAssertGreaterThan(run.controlConnectionsWithBytes, 0, "対照: 守りの無い構成では、同じ数え方で届いた接続が数えられる")
    }

    /// CSP だけ（規則も移動の守りも無い）: CSP が止めるのは、読み込み（画像・fetch・XHR・CSS・script・iframe・WebSocket・beacon）とフォームの送信。移動（リンク・location・meta refresh・download）は CSP では止まらず、届く
    func testCSPOnlyStopsSubresourcesButNotNavigation() async throws {
        let run = try await runConfig(.cspOnly)
        assertConfig(.cspOnly, run)
    }

    /// 規則だけ（CSP の無い応答）: 規則は、読み込みを全部止めるだけでなく、移動（リンク・location・meta refresh・download）も止める（実測）。届く物は無い
    func testRulesOnlyStopsLoadsAndNavigation() async throws {
        let run = try await runConfig(.rulesOnly)
        assertConfig(.rulesOnly, run)
    }

    /// 移動の断りだけ（CSP の無い応答・規則無し）: 移動の判定が止める物（移動・フレーム）は届かない。読み込みの物は届く
    func testNavigationRefusalOnlyStopsNavigationButNotLoads() async throws {
        let run = try await runConfig(.navOnly)
        assertConfig(.navOnly, run)
    }

    static let noticeText = "安全表示のため外部リンクは開きません"

    // MARK: 保存領域（1つ目のビューアで書いて読み返す。読み返せた種類だけ、2つ目で見えないことを確かめる）

    func testSecondViewerCannotReadFirstViewersStorage() async throws {
        let origin = try await Self.makeOrigin()
        let app = Self.makeApp(folder: folder)
        let viewer = ViewerModel(app: app, probe: NeverProbe())
        let writeFile = folder.appendingPathComponent("write.html")
        try Self.storagePage(write: true).write(to: writeFile, atomically: true, encoding: .utf8)
        let (first, firstNav) = HtmlViewer.makeWebView(file: writeFile, origin: origin, viewer: viewer)
        HtmlViewer.load(try await Self.compiledRules(), into: first)
        let firstMark = await Self.waitForMark(first)
        XCTAssertTrue(firstMark?.hasPrefix("written:") == true, "1つ目のビューアが書いて、読み返しを画面に出す（\(firstMark ?? "nil")）")
        let readBack = (firstMark ?? "").dropFirst("written:".count).split(separator: ",").map(String.init)
        XCTAssertEqual(Set(readBack), ["localStorage"], "読み返せた種類（期待値）")
        XCTAssertEqual(Set(["localStorage", "cookie"]).subtracting(readBack), ["cookie"], "書けない（未検証）の種類（期待値）")
        first.stopLoading()
        withExtendedLifetime(firstNav) {}

        let readFile = folder.appendingPathComponent("read.html")
        try Self.storagePage(write: false).write(to: readFile, atomically: true, encoding: .utf8)
        let (second, secondNav) = HtmlViewer.makeWebView(file: readFile, origin: origin, viewer: viewer)
        HtmlViewer.load(try await Self.compiledRules(), into: second)
        let secondMark = await Self.waitForMark(second) ?? ""
        XCTAssertTrue(secondMark.hasPrefix("ran:"), "2つ目のビューアが読んだ（\(secondMark)）")
        for kind in readBack {
            switch kind {
            case "localStorage": XCTAssertFalse(secondMark.contains("ls=v1"), "前のビューアの localStorage が見えない（\(secondMark)）")
            case "cookie": XCTAssertFalse(secondMark.contains("cookie=v1"), "前のビューアの cookie が見えない（\(secondMark)）")
            default: XCTFail("試験の期待値にない種類: \(kind)")
            }
        }
        second.stopLoading()
        withExtendedLifetime(secondNav) {}
    }

    /// 同じページの中の # のリンクは、知らせを出さず、ページの中の位置（location.hash）を変える。守りつきの読み込みで試す
    func testInPageAnchorMovesWithoutNotice() async throws {
        let origin = try await Self.makeOrigin()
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
        let (web, navigation) = HtmlViewer.makeWebView(file: file, origin: origin, viewer: viewer)
        let compiled = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
        HtmlViewer.load(try XCTUnwrap(compiled, "規則が入る"), into: web)
        let mark = await Self.waitForMark(web)
        XCTAssertEqual(mark, "ran")
        var hash: String?
        let deadline = ContinuousClock.now + .seconds(15)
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

    // MARK: 準備

    static func makeApp(folder: URL) -> AppModel {
        AppModel(makeTestDependencies(cover: PrivacyCoverWindow(), secrets: MemorySecrets(),
                                      operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                      machinesFile: folder.appendingPathComponent("machines.json"),
                                      mediaRoot: folder))
    }

    /// 取得元（MediaOrigin）を1つ作る。HTML を1つ取り終えた状態から取る（試験の材料）
    static func makeOrigin() async throws -> MediaOrigin {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html, locator: .path("/h"))
        guard case .done(let origin, _, _, _, _) = state else { throw FakeFailure() }
        return origin
    }

    /// 配る URL の答えだけを、このファイルから返す WebView（LocalSchemeHandler を使う。守りは付けない）
    private static func webView(file: URL, configuration: WKWebViewConfiguration) -> WKWebView {
        configuration.setURLSchemeHandler(LocalSchemeHandler(file: file), forURLScheme: "ikesu-local")
        return WKWebView(frame: .zero, configuration: configuration)
    }

    /// 守りの構成の土台（CSP と規則と移動の守りは、呼ぶ側が足す）。保存領域は、試験の中で共有の置き場（既定）を使う
    private static func nonPersistentConfiguration() -> WKWebViewConfiguration {
        WKWebViewConfiguration()
    }

    /// 対照の設定: 同じ独自スキームで、同じ HTML を、守りの無い応答（CSP も規則も無し）で返す
    private static func plainConfiguration(html: String) -> WKWebViewConfiguration {
        let config = nonPersistentConfiguration()
        config.setURLSchemeHandler(PlainPageHandler(html: Data(html.utf8)), forURLScheme: "ikesu-local")
        return config
    }

    /// 試す HTML。本文の印（mark）は、試す処理の直前に ran になり、印の知らせ（ran）も送る。URL は 127.0.0.1 のサーバーを指す
    private static func page(_ action: String, port: Int) -> String {
        let base = "http://127.0.0.1:\(port)"
        let ws = "ws://127.0.0.1:\(port)"
        let js = action.replacingOccurrences(of: "BASE", with: base).replacingOccurrences(of: "WS", with: ws)
        return """
        <!doctype html><html><head><meta charset="utf-8"></head><body><p id="mark">before</p>
        <script>
        function ran() { document.getElementById('mark').textContent = 'ran'; window.webkit.messageHandlers.ran.postMessage('ran'); }
        document.addEventListener('DOMContentLoaded', function () { ran(); \(js) });
        </script></body></html>
        """
    }

    /// localStorage と cookie を書いて読み返す（write）か、読んで印に書く（読み）HTML。書いた側の印は written:（読み返せた種類の名前）
    private static func storagePage(write: Bool) -> String {
        if write {
            return """
            <!doctype html><html><head><meta charset="utf-8"></head><body><p id="mark">before</p>
            <script>
            var kinds = [];
            try { localStorage.setItem('secret', 'v1'); if (localStorage.getItem('secret') === 'v1') kinds.push('localStorage'); } catch (e) {}
            document.cookie = 'secret=v1';
            if (document.cookie.indexOf('secret=v1') >= 0) kinds.push('cookie');
            document.getElementById('mark').textContent = 'written:' + kinds.join(',');
            </script></body></html>
            """
        }
        return """
        <!doctype html><html><head><meta charset="utf-8"></head><body><p id="mark">before</p>
        <script>
        var ls = null; try { ls = localStorage.getItem('secret'); } catch (e) {}
        var ck = document.cookie.indexOf('secret=v1') >= 0 ? 'v1' : 'none';
        document.getElementById('mark').textContent = 'ran:ls=' + (ls === null ? 'none' : ls) + ',cookie=' + ck;
        </script></body></html>
        """
    }

    /// 印が ran・written・ran: で始まる（ページが描いた印の文）になるまで待つ（最大 15 秒。状態を見て待つ）
    private static func waitForMark(_ web: WKWebView) async -> String? {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if let text = try? await web.evaluateJavaScript("document.getElementById('mark') ? document.getElementById('mark').textContent : ''") as? String,
               text != "before", !text.isEmpty {
                return text
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    /// すべての印が ran になるまで待つ（最大 40 秒。状態を見て待つ）
    @MainActor private static func waitUntilAll(_ marks: [MarkBox]) async -> Bool {
        await waitUntil(within: 40) { marks.allSatisfy(\.ran) }   // 28 個の WebView が起きるのを待つ。ふだんは 1 秒だが、ほかの端末と同時に流すと、プロセス1つの起動に 3 秒、起動した直後の端末では 28 秒かかった
    }

    /// 条件が成り立つまで待つ（期限つき。状態を見て待つ。決まった時間だけの sleep ではない）
    @MainActor private static func waitUntil(within seconds: Int = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while true {
            if condition() { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: 試験の相手の数え方（要求の行が分かれて届く・上限のちょうどと1超え）

    /// 試験の相手の客を、サーバーへつなぐ（準備ができるまで待つ）
    private func connectClient(_ port: Int) async throws -> NWConnection {
        let client = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            client.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    client.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    client.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            client.start(queue: .global())
        }
        return client
    }

    /// 塊を1つ送る（送り終わるまで待つ）
    private func send(_ data: Data, on client: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            client.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// 返事を読み切る（相手が閉じる・切れるまで）。切れたら戻る
    private func drain(_ client: NWConnection) async {
        while true {
            let finished: Bool = await withCheckedContinuation { continuation in
                client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, isComplete, error in
                    continuation.resume(returning: isComplete || error != nil)
                }
            }
            if finished { return }
        }
    }

    /// 要求行が2回の受信に分かれて届く: 最初の断片では要求として数えず、行の終わりが届いてから、パスを1つ数える。接続は1回だけ数える
    func testServerCountsRequestSplitAcrossReadsOnce() async throws {
        let server = try await LoopbackServer.start()
        defer { server.stop() }
        let client = try await connectClient(server.port)
        defer { client.cancel() }
        try await send(Data("GET /im".utf8), on: client)
        let firstFragment = await Self.waitUntil { server.connectionsWithBytes == 1 }
        XCTAssertTrue(firstFragment, "最初の断片が、1バイト以上の接続として届く")
        XCTAssertEqual(server.paths, [], "行の終わりが無いうちは、要求として数えない")
        try await send(Data("age HTTP/1.1\r\nHost: x\r\n\r\n".utf8), on: client)
        let whole = await Self.waitUntil { !server.paths.isEmpty }
        XCTAssertTrue(whole, "行の終わりが届いたら、要求として数える")
        XCTAssertEqual(server.paths, ["/image"], "途中で分かれた行も、全部のパスで数える")
        XCTAssertEqual(server.connectionsWithBytes, 1, "同じ接続は、断片が2回でも1回だけ数える")
    }

    /// 要求行の上限（8 KiB・CRLF まで）: ちょうどの長さは数え、1バイト超えは数えない（ただし、1バイトでも届いた接続としては数える）
    func testServerRequestLineLimitIsExactlyEightKiB() async throws {
        let prefix = "GET /"
        let suffix = " HTTP/1.1\r\n"
        let limit = loopbackRequestLineLimit
        for (extra, counted) in [(0, true), (1, false)] {
            let padding = String(repeating: "a", count: limit - prefix.utf8.count - suffix.utf8.count + extra)
            let server = try await LoopbackServer.start()
            defer { server.stop() }
            let client = try await connectClient(server.port)
            defer { client.cancel() }
            try await send(Data((prefix + padding + suffix + "Host: x\r\n\r\n").utf8), on: client)
            await drain(client)
            XCTAssertEqual(server.connectionsWithBytes, 1, "上限 + \(extra) バイトの行でも、1バイト以上届いた接続は数える")
            XCTAssertEqual(server.paths, counted ? ["/" + padding] : [], "上限のちょうど（\(limit) バイトまで）は数え、1バイト超えは数えない")
        }
    }

}

/// 通信のしかた（14 通り）。action は、試す処理（BASE は HTTP の基の URL、WS は WebSocket の基の URL に置き換える）。path は、そのしかたの要求が届く先
enum CommCase: CaseIterable {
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

    /// 要求の届く先のパス（しかたごとに1つ。受けたサーバーが、パスで数える）
    var path: String {
        switch self {
        case .image: "/img.png"
        case .fetch: "/fetch"
        case .xhr: "/xhr"
        case .stylesheet: "/a.css"
        case .script: "/a.js"
        case .iframe: "/frame.html"
        case .linkClick: "/click"
        case .formSubmit: "/submit"
        case .windowOpen: "/open"
        case .locationHref: "/loc"
        case .metaRefresh: "/meta"
        case .webSocket: "/ws"
        case .beacon: "/beacon"
        case .download: "/dl"
        }
    }

    /// ファイル名に使う形（パスの / を - に替えたもの）
    var fileName: String { String(path.dropFirst()).replacingOccurrences(of: "/", with: "-") }

    var action: String {
        switch self {
        case .image:
            "var i = new Image(); i.src = 'BASE\(path)'; document.body.appendChild(i);"
        case .fetch:
            "fetch('BASE\(path)').catch(function () {});"
        case .xhr:
            "var x = new XMLHttpRequest(); x.open('GET', 'BASE\(path)'); x.onerror = function () {}; x.send();"
        case .stylesheet:
            "var l = document.createElement('link'); l.rel = 'stylesheet'; l.href = 'BASE\(path)'; document.head.appendChild(l);"
        case .script:
            "var s = document.createElement('script'); s.src = 'BASE\(path)'; document.head.appendChild(s);"
        case .iframe:
            "var f = document.createElement('iframe'); f.src = 'BASE\(path)'; document.body.appendChild(f);"
        case .linkClick:
            "var a = document.createElement('a'); a.href = 'BASE\(path)'; document.body.appendChild(a); a.click();"
        case .formSubmit:
            "var f = document.createElement('form'); f.action = 'BASE\(path)'; f.method = 'get'; document.body.appendChild(f); f.submit();"
        case .windowOpen:
            "window.open('BASE\(path)');"
        case .locationHref:
            "location.href = 'BASE\(path)';"
        case .metaRefresh:
            "var m = document.createElement('meta'); m.httpEquiv = 'refresh'; m.content = '0;url=BASE\(path)'; document.head.appendChild(m);"
        case .webSocket:
            "try { new WebSocket('WS\(path)'); } catch (e) {}"
        case .beacon:
            "navigator.sendBeacon('BASE\(path)', 'x');"
        case .download:
            "var a = document.createElement('a'); a.href = 'BASE\(path)'; a.download = 'x.bin'; document.body.appendChild(a); a.click();"
        }
    }
}

/// 印の知らせを受ける箱（試験の中だけ。ページが ran を送ると、ran を true にする。移動で印の文が消えても、知らせは残る）
@MainActor final class MarkBox: NSObject, WKScriptMessageHandler {
    private(set) var ran = false
    func install(on controller: WKUserContentController) {
        controller.add(self, name: "ran")
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        ran = true
    }
}

/// 受けた要求のパスと、1バイトでも届いた接続の数。Sendable な箱（Mutex を持つ）で、NW の待ち受けの側と試験の側から読む
final class HitCounter: Sendable {
    private struct State {
        var paths: [String] = []
        var connectionsWithBytes = 0
    }
    private let state = Mutex(State())
    var paths: [String] { state.withLock { $0.paths } }
    var connectionsWithBytes: Int { state.withLock { $0.connectionsWithBytes } }
    func add(_ path: String) { state.withLock { $0.paths.append(path) } }
    func addConnectionWithBytes() { state.withLock { $0.connectionsWithBytes += 1 } }
}

/// 試験用の HTTP サーバー。127.0.0.1 だけで待ち受け、ポートは OS に選ばせる。受けた要求のパスを記録する。外のサイトへはつながない
@MainActor final class LoopbackServer {
    private let listener: NWListener
    private let counter: HitCounter
    let port: Int

    nonisolated var paths: [String] { counter.paths }
    /// 1バイトでも届いた接続の数（要求の行が途中までで切れた物・上限を超えた物も数える）
    nonisolated var connectionsWithBytes: Int { counter.connectionsWithBytes }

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
            readRequestLine(connection, counter: counter, response: response, buffered: Data(), sawBytes: false)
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

    nonisolated func stop() {
        listener.cancel()
    }
}

/// 要求行の上限（8 KiB・CRLF の終わりまで）。ちょうどこの長さの中に CRLF まで届けば、要求として数える
let loopbackRequestLineLimit = 8 * 1024

/// 要求行の終わり（CRLF）まで、上限付きで受け続ける。終わりが上限の中に来たら、パスを1つ記録して返事を返す。
/// 上限の中に終わりが来なければ、パスは記録せず切る（1バイトでも届いた接続は、その接続の最初の1回だけ数える）
private func readRequestLine(_ connection: NWConnection, counter: HitCounter, response: Data, buffered: Data, sawBytes: Bool) {
    let limit = loopbackRequestLineLimit
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
        var buffer = buffered
        var sawBytes = sawBytes
        if let data, !data.isEmpty {
            if !sawBytes {
                counter.addConnectionWithBytes()
                sawBytes = true
            }
            buffer.append(data)
        }
        if let end = buffer.range(of: Data("\r\n".utf8)), end.upperBound <= limit {
            let line = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            let parts = line.split(separator: " ")
            // フォームの送信は GET で「/submit?…」になる。届いた先は、問い合わせを除いたパスで数える
            let target = parts.count > 1 ? String(parts[1]).split(separator: "?", maxSplits: 1).first.map(String.init) ?? "" : "?"
            counter.add(target)
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        if isComplete || error != nil || buffer.count >= limit {
            connection.cancel()
            return
        }
        readRequestLine(connection, counter: counter, response: response, buffered: buffer, sawBytes: sawBytes)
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

/// 答えを受け取る相手の偽物（WKURLSchemeTask）。受けた順（応答・データ・終わり・失敗）と内容を記録する
final class FakeSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    /// 応答を受けた直後に呼ぶ処理（応答の途中で止める試験に使う）
    var onDidReceiveResponse: (() -> Void)?
    private(set) var response: URLResponse?
    private(set) var body = Data()
    private(set) var finished = false
    private(set) var failure: (any Error)?
    /// 受けた順。"response"・"data"・"finish"・"fail"
    private(set) var events: [String] = []
    init(url: URL) {
        request = URLRequest(url: url)
        super.init()
    }
    func didReceive(_ response: URLResponse) {
        self.response = response
        events.append("response")
        onDidReceiveResponse?()
    }
    func didReceive(_ data: Data) {
        body.append(data)
        events.append("data")
    }
    func didFinish() {
        finished = true
        events.append("finish")
    }
    func didFailWithError(_ error: any Error) {
        failure = error
        events.append("fail")
    }
}
