import XCTest
@testable import IkesuClientCore

final class AttentionBadgeStateTests: XCTestCase {
    func testBellLifecycleAndClearOnFocus() {
        var state = AttentionBadgeState()
        XCTAssertFalse(state.isHighlighted)
        XCTAssertNil(state.dockBadgeLabel)

        state.ringBell()
        XCTAssertTrue(state.isHighlighted)
        XCTAssertEqual(state.dockBadgeLabel, "•")
        XCTAssertEqual(state.pendingCount, 0)

        state.clearBellOnFocus()
        XCTAssertFalse(state.isHighlighted)
        XCTAssertNil(state.dockBadgeLabel)
    }

    func testDecisionCreatedAndResolvedKeepPendingCountAcrossFocusClear() {
        var state = AttentionBadgeState()
        let created = DecisionWatchEvent(
            event: "created",
            decision: DecisionPayload(
                decisionID: "dec-1",
                title: "確認",
                options: [DecisionOption(id: "1", label: "Yes", role: "accept")],
                status: "pending"
            )
        )
        XCTAssertTrue(state.applyDecisionEvent(created))
        XCTAssertFalse(state.applyDecisionEvent(created))
        XCTAssertEqual(state.pendingCount, 1)
        XCTAssertTrue(state.isHighlighted)
        XCTAssertEqual(state.dockBadgeLabel, "1")

        // Focusing clears bellActive only; pending decisions stay highlighted.
        state.ringBell()
        state.clearBellOnFocus()
        XCTAssertEqual(state.pendingCount, 1)
        XCTAssertTrue(state.isHighlighted)
        XCTAssertEqual(state.dockBadgeLabel, "1")

        let second = DecisionWatchEvent(
            event: "decision_created",
            decision: DecisionPayload(
                decisionID: "dec-2",
                title: "確認2",
                options: [DecisionOption(id: "1", label: "OK", role: "accept")],
                status: "pending"
            )
        )
        XCTAssertTrue(state.applyDecisionEvent(second))
        XCTAssertEqual(state.dockBadgeLabel, "2")

        let resolved = DecisionWatchEvent(
            event: "resolved",
            decision: DecisionPayload(
                decisionID: "dec-1",
                title: "確認",
                options: [],
                status: "answered"
            )
        )
        XCTAssertFalse(state.applyDecisionEvent(resolved))
        XCTAssertEqual(state.dockBadgeLabel, "1")

        let clearedAll = DecisionWatchEvent(event: "machine_down")
        XCTAssertFalse(state.applyDecisionEvent(clearedAll))
        XCTAssertFalse(state.isHighlighted)
        XCTAssertNil(state.dockBadgeLabel)
    }
}
