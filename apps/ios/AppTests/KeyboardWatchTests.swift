import XCTest
import UIKit
@testable import Ikesu

/// 画面のキーボードが出ているかの判定（1か所）と、中身を送る画面のスクロールの決まり
@MainActor final class KeyboardWatchTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 402, height: 874)

    func testFullKeyboardAtTheBottomIsShown() {
        XCTAssertTrue(KeyboardWatch.isShown(frame: CGRect(x: 0, y: 874 - 336, width: 402, height: 336), in: screen))
    }

    func testHiddenKeyboardBelowTheScreenIsNotShown() {
        XCTAssertFalse(KeyboardWatch.isShown(frame: CGRect(x: 0, y: 874, width: 402, height: 336), in: screen))
    }

    /// 外付けキーボードを使う時に下に出る細い帯は「出ていない」（書いている途中の欄から、フォーカスを外さない）
    func testThinExternalKeyboardBarIsNotShown() {
        XCTAssertFalse(KeyboardWatch.isShown(frame: CGRect(x: 0, y: 874 - 60, width: 402, height: 60), in: screen))
        XCTAssertFalse(KeyboardWatch.isShown(frame: CGRect(x: 0, y: 874 - 120, width: 402, height: 120), in: screen), "境の高さ（120）は出ていない扱い")
    }

    /// iPad の浮いたキーボード（画面の中ほどに、小さく出る）は、画面に入っている高さで「出ている」
    func testFloatingIPadKeyboardInTheMiddleIsShown() {
        let ipad = CGRect(x: 0, y: 0, width: 1024, height: 1366)
        XCTAssertTrue(KeyboardWatch.isShown(frame: CGRect(x: 300, y: 600, width: 500, height: 300), in: ipad))
    }

    /// 回転した後（横の画面）も、枠が画面に入る高さで決まる
    func testRotatedScreenUsesTheNewBounds() {
        let landscape = CGRect(x: 0, y: 0, width: 874, height: 402)
        XCTAssertTrue(KeyboardWatch.isShown(frame: CGRect(x: 0, y: 402 - 270, width: 874, height: 270), in: landscape))
        XCTAssertFalse(KeyboardWatch.isShown(frame: CGRect(x: 0, y: 402, width: 874, height: 270), in: landscape))
    }

    /// 知らせを受けると、判定が替わる（出た・隠れた）
    func testNotificationsUpdateTheValue() {
        let center = NotificationCenter()
        let watch = KeyboardWatch()
        watch.start(center: center, screen: screen)
        defer { watch.stop() }
        XCTAssertFalse(watch.onScreen, "最初は出ていない")
        center.post(name: UIResponder.keyboardWillShowNotification, object: nil,
                    userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 538, width: 402, height: 336)])
        XCTAssertTrue(watch.onScreen)
        center.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
                    userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 830, width: 402, height: 44)])
        XCTAssertFalse(watch.onScreen, "細い帯に変わったら出ていない")
        center.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
                    userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 538, width: 402, height: 336)])
        XCTAssertTrue(watch.onScreen)
        center.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        XCTAssertFalse(watch.onScreen, "隠れた")
    }

    /// 送る画面のスクロールの決まり: 出ている時は即座に閉じ、出ていない時は今まで（指に合わせる）
    func testScrollModeFollowsTheKeyboard() {
        XCTAssertEqual(ScrollKeyboardDismissal.mode(shown: true), .immediately)
        XCTAssertEqual(ScrollKeyboardDismissal.mode(shown: false), .interactively)
    }
}
