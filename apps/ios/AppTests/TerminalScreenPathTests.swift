import XCTest
import UIKit
import IkesuFeatures
@testable import Ikesu

/// 本番の道を通す試験: PC から届いた screen_data は、IkesuLink の ScreenSession（切り出し → 守り）を通り、
/// AppModel が付けた本物の端末（TerminalHostView）に出る。守りが捨てる列は画面に出ず、続けて流した ok だけが出る。
@MainActor final class TerminalScreenPathTests: XCTestCase {
    private var window: UIWindow?

    override func setUp() async throws {
        let scene = try testWindowScene()
        window = UIWindow(windowScene: scene)
        window?.isHidden = false
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    func testScreenDataReachesRealTerminalOnlyThroughFilter() async throws {
        UIPasteboard.general.string = "before-screen-path"
        let (app, w) = startedApp()
        let host = TerminalHostView(feedBudget: .seconds(60))
        window?.addSubview(host)
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        host.layoutIfNeeded()

        // OSC 52（クリップボード）・カーソルの形（点滅へ戻す列）・終わった DCS は、守りが捨てる。続けて ok を流す
        let dropped = "\u{1b}]52;c;aGVsbG8=\u{07}" + "\u{1b}[1 q" + "\u{1b}P q #0~~\u{1b}\\"
        let bytes = Data((dropped + "ok").utf8)
        let link = try await addOperableWithScreen(app, w, "A", terminal: host)
        link.emit(.message(jmsg("screen_data", ["screen": .int(1), "data": .string(bytes.base64EncodedString())])))
        try await waitFor { host.cellRows().map { $0.joined() }.joined().contains("ok") }

        let screen = host.cellRows().map { $0.joined() }.joined(separator: "\n")
        XCTAssertTrue(screen.contains("ok"), "ok が端末に出る")
        XCTAssertFalse(screen.contains("]52"), "OSC 52 は画面に出ない")
        XCTAssertFalse(screen.contains("q#0"), "DCS の中身は画面に出ない")
        XCTAssertFalse(screen.contains("q"), "カーソルの形の列の残りは画面に出ない")
        XCTAssertEqual(UIPasteboard.general.string, "before-screen-path", "クリップボードは変わらない")
        XCTAssertEqual(host.terminalView?.getTerminal().options.cursorStyle, .steadyBlock, "カーソルは点滅へ戻らない")
        withExtendedLifetime(app) {}
    }
}
