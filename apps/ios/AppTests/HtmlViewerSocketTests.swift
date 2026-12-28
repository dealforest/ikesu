import XCTest
import WebKit
import IkesuFeatures
@testable import Ikesu

/// HTML のページが、読み込みでも移動でもない道（WebRTC・先回りの接続）で外へつながらないか（設計 7.2・13章 T10）。
/// CSP も止める規則も WebRTC を止めない。相手は、この試験の中で開く手元の待ち受けだけ（外へは送らない）
@MainActor final class HtmlViewerSocketTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// つなぎ方。前の4つは WebRTC（作る口を、本体・中で作った空のフレーム・srcdoc のフレーム・フレームの中のフレームから取る）。
    /// 後の2つは、読み込みの前の先回りの接続（`<link rel="preconnect">` と、リンクを押した時に WebKit が移動の判定より先に始める物。要求は送らないので、接続の数で見る）
    private enum Way: String {
        case page, blankFrame, srcdocFrame, nestedFrame, preconnect, linkPreconnect

        static let webRTC: [Way] = [.page, .blankFrame, .srcdocFrame, .nestedFrame]
        static let early: [Way] = [.preconnect, .linkPreconnect]

        /// TCP の宛先は番地ではなく名前にする（この端末自身の番地と `localhost` あては、中継の設定の対象から外れる。端末の外へは出ない）。
        /// `〜.localhost` は、どの網にいても 127.0.0.1 を指す。https にするのは、http だと ATS が先に止めて、対照も届かないため（暗号の相談が始まる前の、つながった所で数える）
        func script(host: String, udp: UInt16, tcp: UInt16) -> String {
            let name = "ikesu.localhost"
            let connect = """
            function dial(w) {
              const C = w.RTCPeerConnection || w.webkitRTCPeerConnection;
              const pc = new C({iceServers: [{urls: 'stun:\(host):\(udp)'}]});
              pc.createDataChannel('x');
              pc.createOffer().then(o => pc.setLocalDescription(o));
              (window.kept = window.kept || []).push(pc);
            }
            function frame(d, src) {
              const f = d.createElement('iframe');
              if (src) f.srcdoc = src;
              d.body.appendChild(f);
              return f;
            }

            """
            switch self {
            case .page: return connect + "dial(window);"
            case .blankFrame: return connect + "dial(frame(document).contentWindow);"
            case .srcdocFrame: return connect + "const f = frame(document, '<p>x</p>'); f.onload = () => dial(f.contentWindow);"
            case .nestedFrame: return connect + "dial(frame(frame(document).contentDocument).contentWindow);"
            case .preconnect: return "const l = document.createElement('link'); l.rel = 'preconnect'; l.href = 'https://\(name):\(tcp)'; document.head.appendChild(l);"
            case .linkPreconnect: return "const a = document.createElement('a'); a.href = 'https://\(name):\(tcp)/x'; document.body.appendChild(a); a.click();"
            }
        }
    }

    private static func html(_ script: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"></head><body><p id="mark">before</p>
        <script>
        document.addEventListener('DOMContentLoaded', function () { document.getElementById('mark').textContent = 'ran'; \(script) });
        </script></body></html>
        """
    }

    /// WebRTC（4つの取り方）。守りの無い構成では手元に届き、本物のビューアでは1つも届かない。
    /// 対照に、この Mac のネットワークの番地（en* の IPv4）が要る（WebRTC は 127.0.0.1 からは送らない）。無い Mac では、守りの失敗ではなく、下の文で落ちる
    /// 標準の上限（5秒）を超えてよい（slow-tests.d/html-viewer.txt）。速くできない理由: 届かないことを見る窓が2秒（設計 7.2）あり、その前に 8 個の WebView が起きるのを待つ
    func testPageCannotConnectWithWebRTC() async throws {
        let host = try XCTUnwrap(LocalSocket.address(), "この試験の前提が無い: 手元の番地が無い（網につながっていない Mac）。守りの失敗ではない")
        try await expectOnlyThePlainPageConnects(Way.webRTC, host: host)
    }

    /// 読み込みの前の、先回りの接続（2通り）。宛先は 127.0.0.1 なので、網につながっていない Mac でも見られる
    /// 標準の上限（5秒）を超えてよい（slow-tests.d/html-viewer.txt）。速くできない理由: 届かないことを見る窓が2秒（設計 7.2）あり、その前に 4 個の WebView が起きるのを待つ
    func testPageCannotConnectBeforeLoading() async throws {
        try await expectOnlyThePlainPageConnects(Way.early, host: "127.0.0.1")
    }

    private func expectOnlyThePlainPageConnects(_ ways: [Way], host: String) async throws {
        let origin = try await LocalSchemeHandlerTests.makeOrigin()
        let rules = try await LocalSchemeHandlerTests.compiledRules()
        let viewer = ViewerModel(app: LocalSchemeHandlerTests.makeApp(folder: folder), probe: NeverProbe())
        var keep: [AnyObject] = []
        var guarded: [Way: LocalSocket] = [:]
        var control: [Way: LocalSocket] = [:]
        var pages: [WKWebView] = []
        var controls: [WKWebView] = []
        for way in ways {
            let inside = try LocalSocket(host: host), outside = try LocalSocket(host: host)
            guarded[way] = inside
            control[way] = outside
            let file = folder.appendingPathComponent(way.rawValue + ".html")
            try Self.html(way.script(host: host, udp: inside.udpPort, tcp: inside.tcpPort)).write(to: file, atomically: true, encoding: .utf8)
            let (web, navigation) = HtmlViewer.makeWebView(file: file, origin: origin, viewer: viewer)
            HtmlViewer.load(rules, into: web)
            pages.append(web)
            keep.append(navigation)

            let plain = WKWebViewConfiguration()
            plain.setURLSchemeHandler(PlainPageHandler(html: Data(Self.html(way.script(host: host, udp: outside.udpPort, tcp: outside.tcpPort)).utf8)), forURLScheme: "ikesu-local")
            let open = WKWebView(frame: .zero, configuration: plain)
            open.load(URLRequest(url: LocalContentPolicy.entryURL))
            keep.append(open)
            controls.append(open)
        }
        defer {
            for socket in Array(guarded.values) + Array(control.values) { socket.close() }
        }
        // 対照が全部届くまで待ち、守りの側は、全部の印が出てから2秒の窓で見る
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, ways.contains(where: { control[$0]!.hits == 0 }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        for web in pages {
            var ran = false
            for _ in 0..<250 where !ran {
                ran = (try? await web.evaluateJavaScript("document.getElementById('mark')?.textContent") as? String) == "ran"
                if !ran { try? await Task.sleep(for: .milliseconds(20)) }
            }
            XCTAssertTrue(ran, "ページの処理が動いた")
        }
        try await Task.sleep(for: .seconds(2))
        var kinds: [String] = []
        for (way, web) in zip(ways, pages) {
            let kind = (try? await web.evaluateJavaScript("typeof RTCPeerConnection")) as? String ?? "?"
            kinds.append("\(way.rawValue)=\(kind)")
        }
        let leaked = ways.filter { guarded[$0]!.hits > 0 }
        let arrived = leaked.map { "\($0.rawValue): " + guarded[$0]!.arrivals.map(\.description).joined(separator: " / ") }
        XCTAssertEqual(ways.filter { control[$0]!.hits == 0 }.map(\.rawValue), [], "対照: 守りが無ければ、全部届く")
        XCTAssertEqual(leaked.map(\.rawValue), [], "本物のビューア: 1つも届かない。届いた物 \(arrived)。本物の画面 \(kinds)")
        // 送る側を止めてから、待ち受けを閉じる（閉じた番号を次の試験が使っても、前の試験の送り直しが届かないように）
        await stopSenders(controls: controls, pages: pages)
        withExtendedLifetime(keep) {}
    }

    /// 送る側（対照と本物の画面の中の peer）を止める。peer を close するのは両方。空のページへ移すのは対照だけ
    /// （本物の画面は、別の URL へ移るのを断る作りなので、移しても何も起きない）。対照の移り終わりを、最大2秒待つ
    private func stopSenders(controls: [WKWebView], pages: [WKWebView]) async {
        for web in controls + pages {
            _ = try? await web.evaluateJavaScript("(window.kept || []).forEach(p => p.close()); true")
        }
        for web in controls {
            _ = web.load(URLRequest(url: URL(string: "about:blank")!))
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline, controls.contains(where: { $0.isLoading }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// 手元に開く、UDP（この Mac のネットワークの番地）と TCP（127.0.0.1）の待ち受け。届いた通の数と、つながった数を数える（中身が無くても数える）。
/// 届いた物は、1通ずつ覚える（UDP か TCP か・送り元・初めの 20 バイト）。落ちた時に、どこから何が届いたかを文に出すため
private final class LocalSocket {
    struct Arrival: CustomStringConvertible {
        let proto: String
        let from: String
        let head: String
        var description: String { "\(proto) \(from) [\(head)]" }
    }

    private let udp: Int32
    private let tcp: Int32
    private var closed = false
    private(set) var arrivals: [Arrival] = []
    let udpPort: UInt16
    let tcpPort: UInt16

    init(host: String) throws {
        func open(_ type: Int32, _ host: String) throws -> (Int32, UInt16) {
            let fd = socket(AF_INET, type, 0)
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_addr.s_addr = inet_addr(host)
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 }
            }
            guard fd >= 0, bound, type == SOCK_DGRAM || listen(fd, 16) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
            return (fd, UInt16(bigEndian: a.sin_port))
        }
        (udp, udpPort) = try open(SOCK_DGRAM, host)
        (tcp, tcpPort) = try open(SOCK_STREAM, "127.0.0.1")
    }

    /// 今までに届いた数（呼んだ時に、溜まっている分を読んで覚える）
    var hits: Int {
        var buffer = [UInt8](repeating: 0, count: 64)
        while true {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udp, &buffer, buffer.count, 0, $0, &len) }
            }
            if n < 0 { break }
            arrivals.append(Arrival(proto: "UDP", from: Self.text(from), head: Self.hex(buffer.prefix(n))))
        }
        while true {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(tcp, $0, &len) }
            }
            if client < 0 { break }
            _ = fcntl(client, F_SETFL, O_NONBLOCK)
            var head = [UInt8](repeating: 0, count: 20)
            let n = recv(client, &head, head.count, 0)   // 届いていれば初めの 20 バイト。無ければ空（読まずに待たない）
            arrivals.append(Arrival(proto: "TCP", from: Self.text(from), head: Self.hex(head.prefix(max(n, 0)))))
            Darwin.close(client)
        }
        return arrivals.count
    }

    /// 2回目以降は何もしない（後始末で閉じた後に、defer でもう一度呼ばれても、閉じた番号を触らない）
    func close() {
        guard !closed else { return }
        closed = true
        Darwin.close(udp)
        Darwin.close(tcp)
    }

    private static func text(_ a: sockaddr_in) -> String {
        var addr = a.sin_addr
        var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        _ = inet_ntop(AF_INET, &addr, &host, socklen_t(host.count))
        return "\(String(cString: host)):\(UInt16(bigEndian: a.sin_port))"
    }

    private static func hex(_ bytes: some Collection<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// この Mac のネットワークの番地（WebRTC は、127.0.0.1 からは送らない）
    static func address() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let item = next {
            defer { next = item.pointee.ifa_next }
            guard let a = item.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET),
                  String(cString: item.pointee.ifa_name).hasPrefix("en") else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(a, socklen_t(a.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            return String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
        return nil
    }
}
