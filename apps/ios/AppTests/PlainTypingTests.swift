import XCTest
import UIKit
@testable import Ikesu

/// 打った文字を iOS に書き換えさせない（設計 6.3）。窓に載せた欄を、編集の開始で試す
@MainActor final class PlainTypingTests: XCTestCase {
    private var window: UIWindow?

    override func setUp() async throws {
        PlainTyping.shared.start()
        // 2回目の start は何もしない（知らせを受ける口は1組だけ）
        PlainTyping.shared.start()
        let scene = try testWindowScene()
        window = UIWindow(windowScene: scene)
        window?.isHidden = false
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    /// 欄が編集を始めると、3つの設定が .no になる（UITextField）
    func testTextFieldBecomesPlainWhenEditingStarts() async throws {
        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
        window?.addSubview(field)
        XCTAssertTrue(field.becomeFirstResponder())
        let plain = await eventually { field.smartDashesType == .no }
        XCTAssertTrue(plain, "smartDashesType が .no になる")
        XCTAssertEqual(field.smartQuotesType, .no)
        XCTAssertEqual(field.smartInsertDeleteType, .no)
        field.resignFirstResponder()
    }

    /// UITextView も同じ
    func testTextViewBecomesPlainWhenEditingStarts() async throws {
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 200, height: 80))
        window?.addSubview(view)
        XCTAssertTrue(view.becomeFirstResponder())
        let plain = await eventually { view.smartDashesType == .no }
        XCTAssertTrue(plain)
        XCTAssertEqual(view.smartQuotesType, .no)
        XCTAssertEqual(view.smartInsertDeleteType, .no)
        view.resignFirstResponder()
    }

    /// 一部だけ済んでいる欄（ダッシュだけ .no）も、残りを .no にする
    func testPartlyPlainFieldsBecomeFullyPlain() async throws {
        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
        field.smartDashesType = .no
        window?.addSubview(field)
        XCTAssertTrue(field.becomeFirstResponder())
        let plainField = await eventually { field.smartQuotesType == .no && field.smartInsertDeleteType == .no }
        XCTAssertTrue(plainField)
        field.resignFirstResponder()
        let view = UITextView(frame: CGRect(x: 0, y: 50, width: 200, height: 80))
        view.smartDashesType = .no
        view.smartQuotesType = .no
        window?.addSubview(view)
        XCTAssertTrue(view.becomeFirstResponder())
        let plainView = await eventually { view.smartInsertDeleteType == .no }
        XCTAssertTrue(plainView)
        view.resignFirstResponder()
    }

    /// 状態を見て待つ（上限1秒。決まった時間の sleep ではない）
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while !condition() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}
