import Foundation
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

final class MacDialogUnificationTests: XCTestCase {
    @MainActor
    func testCanonicalDialogControllerBuildsFromSpecAndEmitsAnswerThroughHook() throws {
        let specJSON = """
        {
          "kind": "command_guard",
          "window_title": "判断待ち — microhappiness.jp",
          "source": "🤖 claude",
          "location": "microhappiness.jp › boss › p5",
          "title": "実行確認: rm — 削除操作は確認が必要です (規則: rm-paths)",
          "body": "会話記録フォルダを削除するため",
          "approval_command": "rm -rf /tmp/old-chat",
          "options": [
            {"id": "approve", "label": "承認"},
            {"id": "deny", "label": "却下"}
          ],
          "multi_select": false,
          "allow_text": true,
          "queue_remaining": 1,
          "later_label": "あとで"
        }
        """
        let spec = try JSONDecoder().decode(DialogSpec.self, from: Data(specJSON.utf8))
        let controller = DialogController(spec: spec, specPath: "/tmp/ikesu-unification-test.json")

        var emitted: [[String: Any]] = []
        controller.onEmit = { event in
            emitted.append(event)
        }
        controller.build()
        XCTAssertEqual(controller.cards.count, 2)
        XCTAssertEqual(controller.panel.title, "判断待ち — microhappiness.jp")

        // Selecting a card alone must NOT submit (matches canonical mac-dialog contract).
        controller.cardClicked(controller.cards[0])
        XCTAssertFalse(emitted.contains { ($0["result"] as? String) == "answer" })

        // Explicit submit emits answer through onEmit hook.
        controller.submit()
        let answerEvent = emitted.first { ($0["result"] as? String) == "answer" }
        XCTAssertNotNil(answerEvent)
        XCTAssertEqual(answerEvent?["option_ids"] as? [String], ["approve"])

        controller.close()
        XCTAssertTrue(controller.closed)
    }
}
