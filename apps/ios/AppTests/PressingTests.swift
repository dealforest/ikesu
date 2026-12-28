import XCTest
import SwiftUI
@testable import Ikesu

/// 押す道具（Support/Pressing.swift）そのものの試験。作ったばかりの端末でも、押せる部品が見つかり、押せない部品は押せないと分かる事を見る。
@MainActor final class PressingTests: XCTestCase {
    @MainActor @Observable final class Counter { var plain = 0; var row = 0; var off = 0 }

    private struct Screen: View {
        let counter: Counter
        var body: some View {
            VStack {
                Button("押す") { counter.plain += 1 }.accessibilityIdentifier("press.plain")
                Button("押せない") { counter.off += 1 }.disabled(true).accessibilityIdentifier("press.off")
                List { Button("行") { counter.row += 1 }.accessibilityIdentifier("press.row") }
            }
        }
    }

    func testPressReachesTheButtonOnceAndSkipsDisabledOnes() async throws {
        let counter = Counter()
        let window = try mountForTest(Screen(counter: counter))
        defer { window.isHidden = true }
        let plain = await testPress("press.plain", in: window)
        XCTAssertTrue(plain, "普通のボタンを押せる")
        XCTAssertEqual(counter.plain, 1, "動きは1回")
        let row = await testPress("press.row", in: window)
        XCTAssertTrue(row, "一覧の行のボタンを押せる")
        XCTAssertEqual(counter.row, 1, "動きは1回")
        let shown = await testElementAppears("press.off", in: window)
        XCTAssertNotNil(shown, "押せないボタンも、部品としては出ている")
        let off = await testPress("press.off", in: window)
        XCTAssertFalse(off, "押せないボタンは、押せない")
        XCTAssertEqual(counter.off, 0, "押せないボタンの動きは起きない")
    }
}
