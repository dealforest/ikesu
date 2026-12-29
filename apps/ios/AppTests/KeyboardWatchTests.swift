import XCTest
import SwiftUI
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
        watch.start(center: center, screenBounds: { self.screen })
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

    /// 画面の大きさの箱（回転の試験で、画面を替える）
    private final class Bounds { var rect: CGRect; init(_ rect: CGRect) { self.rect = rect } }

    /// 横で始めて、縦に回した後の縦の枠は「出ている」（始めの1回の大きさで決めない）
    func testRotationFromLandscapeToPortraitIsSeen() {
        let center = NotificationCenter()
        let bounds = Bounds(CGRect(x: 0, y: 0, width: 874, height: 402))
        let watch = KeyboardWatch()
        watch.start(center: center, screenBounds: { bounds.rect })
        defer { watch.stop() }
        bounds.rect = screen   // 縦に回した
        center.post(name: UIResponder.keyboardWillShowNotification, object: nil,
                    userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 538, width: 402, height: 336)])
        XCTAssertTrue(watch.onScreen, "縦の枠は、縦の画面に重なって出ている")
    }

    /// 縦で始めて、横に回した後の横の枠は「出ている」
    func testRotationFromPortraitToLandscapeIsSeen() {
        let center = NotificationCenter()
        let bounds = Bounds(screen)
        let watch = KeyboardWatch()
        watch.start(center: center, screenBounds: { bounds.rect })
        defer { watch.stop() }
        bounds.rect = CGRect(x: 0, y: 0, width: 874, height: 402)   // 横に回した
        center.post(name: UIResponder.keyboardWillShowNotification, object: nil,
                    userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 402 - 270, width: 874, height: 270)])
        XCTAssertTrue(watch.onScreen, "横の枠は、横の画面に重なって出ている")
    }

    /// 別のアプリ（分割表示の隣など）のキーボードは、この窓の入力ではない: 画面に重なって出ていても、出ていない
    func testOtherAppsKeyboardIsNotThisWindowsInput() {
        let center = NotificationCenter()
        let watch = KeyboardWatch()
        let fullScreen = screen
        watch.start(center: center, screenBounds: { fullScreen })
        defer { watch.stop() }
        center.post(name: UIResponder.keyboardWillShowNotification, object: nil,
                    userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 538, width: 402, height: 336),
                               UIResponder.keyboardIsLocalUserInfoKey: false])
        XCTAssertFalse(watch.onScreen, "別のアプリのキーボードは、この窓の「出ている」にしない")
    }

    /// この窓のキーボードは、今までどおり「出ている」（local が true・値が無い時の両方）
    func testLocalKeyboardIsShownWithOrWithoutTheFlag() {
        let center = NotificationCenter()
        let watch = KeyboardWatch()
        let fullScreen = screen
        watch.start(center: center, screenBounds: { fullScreen })
        defer { watch.stop() }
        center.post(name: UIResponder.keyboardWillShowNotification, object: nil,
                    userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 538, width: 402, height: 336),
                               UIResponder.keyboardIsLocalUserInfoKey: true])
        XCTAssertTrue(watch.onScreen)
        center.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        center.post(name: UIResponder.keyboardWillShowNotification, object: nil,
                    userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 538, width: 402, height: 336)])
        XCTAssertTrue(watch.onScreen, "値が無い知らせは、今までどおりこの窓の物とみなす")
    }

    /// 止めた後は、値を残さない（消えた画面の「出ている」を、次に出た時に持ち越さない）
    func testStopClearsTheValue() {
        let center = NotificationCenter()
        let watch = KeyboardWatch()
        watch.start(center: center, screenBounds: { self.screen })
        center.post(name: UIResponder.keyboardWillShowNotification, object: nil,
                    userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 538, width: 402, height: 336)])
        XCTAssertTrue(watch.onScreen)
        watch.stop()
        XCTAssertFalse(watch.onScreen, "止めたら、値は出ていない")
    }

    /// 送る画面のスクロールの決まり: 出ている時は即座に閉じ、出ていない時は今まで（指に合わせる）
    func testScrollModeFollowsTheKeyboard() {
        XCTAssertEqual(ScrollKeyboardDismissal.mode(shown: true), .immediately)
        XCTAssertEqual(ScrollKeyboardDismissal.mode(shown: false), .interactively)
    }

    /// 実際の UIScrollView の閉じ方: 出ている時は送った時に閉じる（onDrag）、出ていない時は指に合わせる（interactive）
    func testRealScrollViewFollowsTheEnvironmentValue() async throws {
        // SwiftUI は .immediately を onDragWithAccessory、.interactively を interactiveWithAccessory に写す（確かめた値）
        for (shown, expected) in [(true, UIScrollView.KeyboardDismissMode.onDragWithAccessory), (false, .interactiveWithAccessory)] {
            let window = try mountForTest(ScrollView { Color.clear.frame(height: 2000) }
                .dismissesKeyboardOnScroll()
                .environment(\.keyboardOnScreen, shown)
                .frame(width: 300, height: 300))
            defer { window.isHidden = true }
            let found = await settle { self.scrollView(in: window) != nil }
            XCTAssertTrue(found, "スクロールの部品が出る")
            XCTAssertEqual(scrollView(in: window)?.keyboardDismissMode, expected, "出ている=\(shown)")
        }
    }

    private func scrollView(in window: UIWindow) -> UIScrollView? {
        var stack: [UIView] = [window]
        while let v = stack.popLast() {
            if let s = v as? UIScrollView { return s }
            stack.append(contentsOf: v.subviews)
        }
        return nil
    }
}
