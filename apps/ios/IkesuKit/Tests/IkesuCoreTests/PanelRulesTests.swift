import IkesuCore
import XCTest

// Kotlin の KeySwipeTest.kt（PanelCloseTest・RenderDeferTest）と VolumeNavTest.kt（backTargets）の移し替え。
// BackNav の引数は Kotlin の showList の逆: showingDetail = !showList。
final class PanelRulesTests: XCTestCase {
    func testBackTargets() {
        // Kotlin: target(settingsVisible: true, showList: false) = CLOSE_SETTINGS
        XCTAssertEqual(BackNav.target(showingSettings: true, showingDetail: true), .closeSettings)
        // Kotlin: target(true, true) = CLOSE_SETTINGS
        XCTAssertEqual(BackNav.target(showingSettings: true, showingDetail: false), .closeSettings)
        // Kotlin: target(false, false) = TO_LIST（詳細が出ている）
        XCTAssertEqual(BackNav.target(showingSettings: false, showingDetail: true), .toList)
        // Kotlin: target(false, true) = NOTHING（一覧が出ている）
        XCTAssertEqual(BackNav.target(showingSettings: false, showingDetail: false), .nothing)
    }

    func testPanelClosesWhenTheLastAnswerLeavesNothing() {
        XCTAssertTrue(PanelClose.afterAnswer(answeredHere: true, remaining: 0, sending: 0, settingsVisible: false))
    }

    func testPanelStaysOpenOtherwise() {
        // 開いただけで0件、まだ残っている、送信中、設定を開いている、のどれでも閉じない。
        XCTAssertFalse(PanelClose.afterAnswer(answeredHere: false, remaining: 0, sending: 0, settingsVisible: false))
        XCTAssertFalse(PanelClose.afterAnswer(answeredHere: true, remaining: 1, sending: 0, settingsVisible: false))
        XCTAssertFalse(PanelClose.afterAnswer(answeredHere: true, remaining: 0, sending: 1, settingsVisible: false))
        XCTAssertFalse(PanelClose.afterAnswer(answeredHere: true, remaining: 0, sending: 0, settingsVisible: true))
    }

    func testRenderDefersWhileTypingInSameUnlockedDecisionComment() {
        XCTAssertTrue(RenderDefer.whileEditingComment(settingsVisible: false, showList: false, commentFocused: true,
                                                      renderedDecisionId: "pc1:dec-1", currentDecisionId: "pc1:dec-1",
                                                      locked: false, submitting: false, allowText: true))
    }

    func testRendersImmediatelyWhenDecisionChangesOrNotEditing() {
        // Not focused on comment -> render normally.
        XCTAssertFalse(RenderDefer.whileEditingComment(settingsVisible: false, showList: false, commentFocused: false,
                                                       renderedDecisionId: "pc1:dec-1", currentDecisionId: "pc1:dec-1",
                                                       locked: false, submitting: false, allowText: true))
        // Decision was removed or switched -> render immediately.
        XCTAssertFalse(RenderDefer.whileEditingComment(settingsVisible: false, showList: false, commentFocused: true,
                                                       renderedDecisionId: "pc1:dec-1", currentDecisionId: nil,
                                                       locked: false, submitting: false, allowText: true))
        XCTAssertFalse(RenderDefer.whileEditingComment(settingsVisible: false, showList: false, commentFocused: true,
                                                       renderedDecisionId: "pc1:dec-1", currentDecisionId: "pc1:dec-2",
                                                       locked: false, submitting: false, allowText: true))
        // Nothing rendered yet -> render immediately.
        XCTAssertFalse(RenderDefer.whileEditingComment(settingsVisible: false, showList: false, commentFocused: true,
                                                       renderedDecisionId: nil, currentDecisionId: "pc1:dec-1",
                                                       locked: false, submitting: false, allowText: true))
        // Decision became locked -> render lock screen immediately.
        XCTAssertFalse(RenderDefer.whileEditingComment(settingsVisible: false, showList: false, commentFocused: true,
                                                       renderedDecisionId: "pc1:dec-1", currentDecisionId: "pc1:dec-1",
                                                       locked: true, submitting: false, allowText: true))
        // Submission started -> render sending state immediately.
        XCTAssertFalse(RenderDefer.whileEditingComment(settingsVisible: false, showList: false, commentFocused: true,
                                                       renderedDecisionId: "pc1:dec-1", currentDecisionId: "pc1:dec-1",
                                                       locked: false, submitting: true, allowText: true))
        // Text input no longer allowed -> render immediately.
        XCTAssertFalse(RenderDefer.whileEditingComment(settingsVisible: false, showList: false, commentFocused: true,
                                                       renderedDecisionId: "pc1:dec-1", currentDecisionId: "pc1:dec-1",
                                                       locked: false, submitting: false, allowText: false))
        // On list or settings -> render handled separately.
        XCTAssertFalse(RenderDefer.whileEditingComment(settingsVisible: false, showList: true, commentFocused: true,
                                                       renderedDecisionId: "pc1:dec-1", currentDecisionId: "pc1:dec-1",
                                                       locked: false, submitting: false, allowText: true))
        XCTAssertFalse(RenderDefer.whileEditingComment(settingsVisible: true, showList: false, commentFocused: true,
                                                       renderedDecisionId: "pc1:dec-1", currentDecisionId: "pc1:dec-1",
                                                       locked: false, submitting: false, allowText: true))
    }
}
