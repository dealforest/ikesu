import XCTest
@testable import IkesuClientCore

final class DecisionDialogStateTests: XCTestCase {
    private func makeDecision(
        id: String,
        title: String = "どう進めますか？",
        body: String? = "本文です",
        options: [DecisionOption] = [
            DecisionOption(id: "1", label: "案A", role: "other"),
            DecisionOption(id: "2", label: "案B", role: "other")
        ],
        allowText: Bool = true,
        multiSelect: Bool = false,
        status: String = "pending"
    ) -> DecisionPayload {
        DecisionPayload(
            decisionID: id,
            kind: "agent_prompt",
            title: title,
            body: body,
            options: options,
            allowText: allowText,
            multiSelect: multiSelect,
            origin: DecisionOrigin(workspaceLabel: "dotfiles", paneID: "p5", agent: "agy"),
            status: status
        )
    }

    func testCreatedUpdatedAndResolvedEvents() {
        var state = DecisionDialogState()
        let d1 = makeDecision(id: "d1", title: "質問1")
        let d2 = makeDecision(id: "d2", title: "質問2")

        state.applyEvent(DecisionWatchEvent(event: "decision_created", decision: d1))
        state.applyEvent(DecisionWatchEvent(event: "created", decision: d2))
        XCTAssertEqual(state.count, 2)
        XCTAssertEqual(state.currentDecision?.decisionID, "d1")

        state.selectNext()
        XCTAssertEqual(state.currentDecision?.decisionID, "d2")

        state.applyEvent(DecisionWatchEvent(event: "decision_resolved", decision: d2))
        XCTAssertEqual(state.count, 1)
        XCTAssertEqual(state.currentDecision?.decisionID, "d1")
    }

    func testSingleChoiceAndWriteInTextAreMutuallyExclusive() {
        var state = DecisionDialogState()
        state.applyEvent(DecisionWatchEvent(event: "created", decision: makeDecision(id: "d1", allowText: true, multiSelect: false)))

        XCTAssertFalse(state.canSubmit)

        // Selecting an option enables submission.
        state.selectOption(id: "1")
        XCTAssertTrue(state.canSubmit)
        XCTAssertEqual(state.submissionPayload(), DecisionSubmissionPayload(decisionID: "d1", optionIDs: ["1"], text: nil))

        // Typing free text clears single-choice option so agy write-in never sends option_id + text together.
        state.updateText("自由記述で回答します")
        XCTAssertTrue(state.selectedOptionIDs.isEmpty)
        XCTAssertTrue(state.canSubmit)
        XCTAssertEqual(state.submissionPayload(), DecisionSubmissionPayload(decisionID: "d1", optionIDs: [], text: "自由記述で回答します"))

        // Re-selecting an option clears free text.
        state.selectOption(id: "2")
        XCTAssertEqual(state.draftText, "")
        XCTAssertEqual(state.submissionPayload(), DecisionSubmissionPayload(decisionID: "d1", optionIDs: ["2"], text: nil))
    }

    func testMultiSelectAllowsOptionsAndTextTogether() {
        var state = DecisionDialogState()
        state.applyEvent(DecisionWatchEvent(event: "created", decision: makeDecision(id: "d1", allowText: true, multiSelect: true)))

        state.selectOption(id: "2")
        state.selectOption(id: "1")
        state.updateText("補足")
        XCTAssertEqual(state.submissionPayload(), DecisionSubmissionPayload(decisionID: "d1", optionIDs: ["1", "2"], text: "補足"))
    }
}
