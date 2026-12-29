import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 声で足した全文の見せ方。欄に入り切るかの値（表）と、画面の重ね（長い・短い・録音に替わる）
@MainActor final class SpokenLineViewTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        _ = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        world = nil
        app = nil
    }

    // MARK: 値（表）

    /// 欄の文字の幅（SpokenLineFit と同じ段階で測る）
    private func width(_ text: String, _ category: UIContentSizeCategory) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        return (text as NSString).size(withAttributes: [.font: font]).width
    }

    /// 短い・ちょうど入る・1文字だけ多い、を、標準と accessibility1 の両方で
    func testFitTableAtStandardAndAccessibility1() {
        let short = "短い"
        let exact = "ちょうど入る文字"
        for category in [UIContentSizeCategory.large, .accessibilityMedium] {
            let note = "\(category)"
            XCTAssertTrue(SpokenLineFit.fits(short, fieldWidth: 300, category: category), "\(note): 短い文は入る")
            let exactField = width(exact, category) + SpokenLineFit.fieldInset
            XCTAssertTrue(SpokenLineFit.fits(exact, fieldWidth: exactField, category: category), "\(note): ちょうど入る")
            XCTAssertFalse(SpokenLineFit.fits(exact + "あ", fieldWidth: exactField, category: category), "\(note): 1文字多いと入らない")
        }
    }

    /// 文字の大きさの段階は、SwiftUI の段階と1対1で対応する（accessibility5 まで）
    func testCategoryMapsEveryDynamicTypeSize() {
        XCTAssertEqual(SpokenLineFit.category(.large), .large)
        XCTAssertEqual(SpokenLineFit.category(.accessibility1), .accessibilityMedium)
        XCTAssertEqual(SpokenLineFit.category(.accessibility5), .accessibilityExtraExtraExtraLarge)
    }

    // MARK: 画面

    private func mount(size: DynamicTypeSize = .large, width: CGFloat = 390, height: CGFloat = 700, compact: Bool = false) async throws {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        window = try mountForTest(VStack(spacing: 0) {
            screen
                .frame(width: width, height: height)
                .environment(\.dynamicTypeSize, size)
                .environment(\.verticalSizeClass, compact ? .compact : .regular)
        }.ignoresSafeArea())
        let found = await testMarkAppears("mark.screen.lower", in: window)
        _ = try XCTUnwrap(found, "前提: 下の重ねが出ている")
    }

    /// 長い書きかけに、長い声の文を足す → 全文の目印が出る。目印の文字は、足した全文そのもの
    func testLongSpokenTextShowsWhenTheFieldCannotHoldIt() async throws {
        let long = String(repeating: "長い声の文", count: 12)
        models.input.text = String(repeating: "書きかけ", count: 10)
        models.input.restore(long)
        try await mount()
        let shown = await testMarkAppears("mark.screen.voice.spoken", in: window)
        XCTAssertEqual(shown?.accessibilityLabel, long, "前提: 足した全文が、目印の文字として出ている")
    }

    /// 短い声の文は、欄に全部見えているので、出さない。長い全文が出た事を見てから、短い文へ変えて消えるのを見る
    func testShortSpokenTextIsNotShownWhileTheFieldHoldsIt() async throws {
        models.input.restore(String(repeating: "長い声の文", count: 12))
        try await mount()
        let long = await testMarkAppears("mark.screen.voice.spoken", in: window)
        _ = try XCTUnwrap(long, "前提: 長い全文が出ている（見えてから短い文へ変える）")
        models.input.text = ""
        models.input.restore("短い")
        XCTAssertEqual(models.input.lastSpoken, "短い", "前提: 短い声に変わった")
        let absent = await testMarkDisappears("mark.screen.voice.spoken", in: window)
        XCTAssertTrue(absent, "欄に入る短い文は、重ねに出さない")
    }

    /// 欄の文字全部で測る: 書きかけが長い所へ短い声を足すと、足した文は欄の外に隠れるので、重ねに出す（足した文だけで決めると、どこにも見えない）
    func testShortSpeechIsShownWhenTheTypedTextFillsTheField() async throws {
        models.input.text = String(repeating: "書きかけ", count: 5)
        models.input.restore("はい")
        try await mount()
        let shown = await testMarkAppears("mark.screen.voice.spoken", in: window)
        XCTAssertEqual(shown?.accessibilityLabel, "はい", "欄の文字全部が入らないので、足した「はい」を出す")
    }

    /// 書きかけが短く、欄に全部見えているなら、短い声も出さない。同じ画面で、長い全文が出ている事を見てから、短い声へ変えて消えるのを見る（固定の待ちはしない）
    func testShortSpeechIsNotShownWhenTheWholeLineFits() async throws {
        models.input.text = String(repeating: "書きかけ", count: 5)
        models.input.restore(String(repeating: "長い声の文", count: 12))
        try await mount()
        let long = await testMarkAppears("mark.screen.voice.spoken", in: window)
        XCTAssertNotNil(long, "前提: 長い全文が出ている（見えてから変える）")
        models.input.text = ""
        models.input.restore("はい")
        XCTAssertEqual(models.input.lastSpoken, "はい", "前提: 短い声に変わった")
        let absent = await testMarkDisappears("mark.screen.voice.spoken", in: window)
        XCTAssertTrue(absent, "欄の文字全部が入るなら、重ねに出さない")
    }

    /// 余白 16 は、実際の欄（UITextField）の文字の位置と合う（標準と accessibility1）。違えば、数を直さず報告する
    func testFieldInsetMatchesTheRealTextField() async throws {
        for size in [DynamicTypeSize.large, .accessibility1] {
            window?.isHidden = true
            try await mount(size: size)
            let field = try XCTUnwrap(findField(window), "前提: 実際の入力欄がある")
            let inset = field.bounds.width - field.textRect(forBounds: field.bounds).width
            // 余白は「実測以上・実測+4以下」で縛る（小さすぎると文が切れて重ねが出ない。大きすぎるのは要らない重ねだけ）
            XCTAssertGreaterThanOrEqual(SpokenLineFit.fieldInset, inset, "\(size): 実測より小さい余白は、切れた文に重ねを出さない")
            XCTAssertLessThanOrEqual(SpokenLineFit.fieldInset, inset + 4, "\(size): 余白が大きすぎる（実測+4を超える）")
        }
    }

    private func findField(_ view: UIView?) -> UITextField? {
        guard let view else { return nil }
        if let field = view as? UITextField { return field }
        return view.subviews.lazy.compactMap { self.findField($0) }.first
    }

    /// 低い横向き（高さ 178）では、全文の重ねが2行を超えない（1行へ下がるのも可）。端末の下の行を大きく隠さない
    func testSpokenOverlayStaysWithinTwoLinesOnLowLandscape() async throws {
        models.input.restore(String(repeating: "長い声の文", count: 30))
        let line = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).lineHeight   // 端末の文字の設定に左右されない
        for height in [178.0, 260, 340] {
            window?.isHidden = true
            try await mount(size: .large, width: 750, height: height, compact: true)
            let shown = await testMarkAppears("mark.screen.voice.spoken", in: window)
            let view = try XCTUnwrap(shown, "前提: 全文が出ている（高さ \(height)）")
            XCTAssertLessThanOrEqual(view.bounds.height, line * 2.5 + 8, "高さ \(height): 重ねは2行まで（2行と3行の間に境目を置く。上下の余白 8 を含む）")
            XCTAssertGreaterThanOrEqual(view.bounds.height, line, "高さ \(height): 重ねが実際に描かれている（高さ0で通さない）")
        }
    }

    /// 次の録音を始めたら、途中の文字がまだ来ない間は、前に足した全文を出さない
    func testPreviousSpokenTextIsHiddenAsSoonAsRecordingStarts() async throws {
        models.input.restore(String(repeating: "長い声の文", count: 12))
        try await mount()
        let shown1 = await testMarkAppears("mark.screen.voice.spoken", in: window)
        _ = try XCTUnwrap(shown1, "前提: 目印が出ている")
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { models.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        let gone = await testMarkDisappears("mark.screen.voice.spoken", in: window)
        XCTAssertTrue(gone, "途中の文字が来る前に、前の全文を出さない")
        models.voice.cancel()
    }

    /// 途中の文字が空に戻った時も、前の全文は出さない（録音の中）
    func testPreviousSpokenTextStaysHiddenWhenPartialGoesBackToEmpty() async throws {
        models.input.restore(String(repeating: "長い声の文", count: 12))
        try await mount()
        let shown2 = await testMarkAppears("mark.screen.voice.spoken", in: window)
        _ = try XCTUnwrap(shown2, "前提: 目印が出ている")
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { models.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        world.speech.partial("途中")
        let shown3 = await testMarkAppears("mark.screen.voice.partial", in: window)
        _ = try XCTUnwrap(shown3, "前提: 目印が出ている")
        world.speech.partial("")
        let partialGone = await testMarkDisappears("mark.screen.voice.partial", in: window)
        XCTAssertTrue(partialGone, "前提: 途中の文字が空に戻った")
        let gone = await testMarkDisappears("mark.screen.voice.spoken", in: window)
        XCTAssertTrue(gone, "録音の中は、空に戻っても前の全文を出さない")
        models.voice.cancel()
    }

    /// 録音を始めて途中の文字が出ると、全文の目印は替わる（途中の文字が先）
    func testRecordingShowsThePartialTextInPlaceOfTheSpokenText() async throws {
        models.input.restore(String(repeating: "長い声の文", count: 12))
        try await mount()
        let found = await testMarkAppears("mark.screen.voice.spoken", in: window)
        _ = try XCTUnwrap(found, "前提: 全文が出ている")
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { models.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        world.speech.partial("途中の文")
        let partial = await testMarkAppears("mark.screen.voice.partial", in: window)
        _ = try XCTUnwrap(partial, "途中の文字が出る")
        let gone = await testMarkDisappears("mark.screen.voice.spoken", in: window)
        XCTAssertTrue(gone, "途中の文字がある間は、全文は出さない")
        models.voice.cancel()
    }
}
