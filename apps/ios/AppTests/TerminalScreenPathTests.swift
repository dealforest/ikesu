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

    /// 鯉の絵の形（`internal/render/koi_encode.go:177-184`。元の大きさのまま、マスの途中から、文字の後ろに置く）が、本番の道を通って画面に出る
    func testNaturalSizeImageReachesTheScreen() async throws {
        let (app, w) = startedApp()
        let host = TerminalHostView(feedBudget: .seconds(60))
        window?.addSubview(host)
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        host.layoutIfNeeded()
        func isRed(_ col: Double, _ row: Double) throws -> Bool {
            let p = try XCTUnwrap(terminalPixel(host, cols: col, rows: row))
            return p.r > 200 && p.g < 60 && p.b < 60
        }
        let cell = host.cellPixels
        let width = cell.width * 3, height = cell.height * 2
        let red = Data([UInt8](repeating: 0, count: width * height * 3).enumerated().map { $0.offset % 3 == 0 ? 255 : 0 }).base64EncodedString()
        var sent = "\u{1B}[2;3H", rest = Substring(red), first = true
        while !rest.isEmpty {
            let piece = rest.prefix(4_096)
            rest = rest.dropFirst(4_096)
            sent += "\u{1B}_G" + (first ? "a=t,t=d,f=24,s=\(width),v=\(height),i=7,q=2," : "") + "m=\(rest.isEmpty ? 0 : 1);\(piece)\u{1B}\\"
            first = false
        }
        sent += "\u{1B}_Ga=p,i=7,p=1,c=0,r=0,z=-101,C=1,q=2;\u{1B}\\\u{1B}[8;1Hok"
        let link = try await addOperableWithScreen(app, w, "A", terminal: host)
        // 前の絵を描き終えて、画面が落ち着いた所へ届いた時に、自分で描き直すことまで見る（落ち着く前に届くと、1回目の絵にまとまってしまう）
        XCTAssertFalse(try isRed(2.5, 1.5))
        try await Task.sleep(for: .milliseconds(60))
        link.emit(.message(jmsg("screen_data", ["screen": .int(1), "data": .string(Data(sent.utf8).base64EncodedString())])))
        try await waitFor { host.cellRows()[7].joined().hasPrefix("ok") }

        // 端末は、受けた物を次の画面の更新（約 17 ミリ秒後）にまとめて描く。文字が入ったすぐ後は、まだ前の絵
        let deadline = ContinuousClock.now + .seconds(3)
        while try !isRed(2.5, 1.5), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(try isRed(2.5, 1.5), "左上のマス")
        XCTAssertTrue(try isRed(4.5, 2.5), "右下のマス")
        XCTAssertFalse(try isRed(1.5, 1.5), "左の外")
        XCTAssertFalse(try isRed(5.5, 1.5), "右の外（元の大きさのまま）")
        XCTAssertFalse(try isRed(2.5, 3.5), "下の外")
        withExtendedLifetime(app) {}
    }
}
