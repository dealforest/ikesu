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

    @MainActor
    func testDecisionInboxWindowConsolidatesMultipleDecisionsAndAutoAdvances() throws {
        func makeController(id: String, title: String) throws -> DialogController {
            let specJSON = """
            {
              "kind": "ask",
              "window_title": "判断待ち — \(title)",
              "source": "🤖 claude",
              "location": "ikesu › boss › p1",
              "title": "\(title)",
              "body": "本文 \(id)",
              "options": [
                {"id": "yes", "label": "はい"},
                {"id": "no", "label": "いいえ"}
              ],
              "multi_select": false,
              "allow_text": true
            }
            """
            let spec = try JSONDecoder().decode(DialogSpec.self, from: Data(specJSON.utf8))
            let c = DialogController(spec: spec, specPath: "/tmp/ikesu-inbox-\(id).json")
            c.onEmit = { _ in }
            c.embeddedInHost = true
            c.build()
            return c
        }

        let inbox = DecisionInboxWindow()
        let c1 = try makeController(id: "d1", title: "質問1")
        let c2 = try makeController(id: "d2", title: "質問2")

        inbox.add(key: "d1", controller: c1, selectIfEmpty: true, bringToFront: false)
        inbox.add(key: "d2", controller: c2, selectIfEmpty: true, bringToFront: false)

        // Single window holds both items; adding d2 does not steal selection from d1.
        XCTAssertEqual(inbox.count, 2)
        XCTAssertEqual(inbox.selectedKey, "d1")
        XCTAssertEqual(inbox.panel.title, "判断待ち (2) — 判断待ち — 質問1")
        XCTAssertTrue(c1.hostWindow === inbox.panel)
        XCTAssertTrue(c2.hostWindow === inbox.panel)

        // Draft selection on d1 is preserved when switching to d2 and back.
        c1.cardClicked(c1.cards[0])
        XCTAssertEqual(c1.checkedIds(), ["yes"])

        inbox.selectRelative(1)
        XCTAssertEqual(inbox.selectedKey, "d2")
        XCTAssertEqual(inbox.panel.title, "判断待ち (2) — 判断待ち — 質問2")

        inbox.selectRelative(-1)
        XCTAssertEqual(inbox.selectedKey, "d1")
        XCTAssertEqual(c1.checkedIds(), ["yes"])

        // Removing d1 auto-advances selection to d2.
        inbox.remove(key: "d1")
        XCTAssertEqual(inbox.count, 1)
        XCTAssertEqual(inbox.selectedKey, "d2")
        XCTAssertEqual(inbox.panel.title, "判断待ち — 質問2")

        // Removing the last item empties and hides the inbox window.
        inbox.remove(key: "d2")
        XCTAssertTrue(inbox.isEmpty)
        XCTAssertNil(inbox.selectedKey)
        XCTAssertFalse(inbox.panel.isVisible)

        c1.close()
        c2.close()
    }

    @MainActor
    func testVideoSceneExtractorAndTimelineStepNavigation() {
        let stderr = """
        [Parsed_showinfo_1 @ 0x1] n:   0 pts:  15360 pts_time:1.25  pos: 123
        [Parsed_showinfo_1 @ 0x1] n:   1 pts: 102400 pts_time:8.5   pos: 456
        [Parsed_showinfo_1 @ 0x1] n:   2 pts: 614400 pts_time:514.2 pos: 789
        """
        XCTAssertEqual(VideoSceneExtractor.parseShowinfoTimestamps(stderr), [1.25, 8.5, 514.2])
        XCTAssertEqual(VideoSceneExtractor.formatTimestamp(0), "0:00")
        XCTAssertEqual(VideoSceneExtractor.formatTimestamp(514.2), "8:34")
        XCTAssertEqual(VideoSceneExtractor.formatTimestamp(3665), "1:01:05")

        // Burst stabilization keeps t=0 and the last (stabilized) frame in a rapid burst.
        let stabilized = VideoSceneExtractor.stabilize([
            (0.0, "a"), (0.1, "jitter"), (2.0, "b1"), (2.2, "b2"), (5.0, "c")
        ], minGap: 0.4, maxCount: 60)
        XCTAssertEqual(stabilized.map(\.value), ["a", "b2", "c"])

        // Timeline step navigation moves selection and emits seek timestamps.
        let timeline = VideoSceneTimelineView()
        let dummy = NSImage(size: NSSize(width: 16, height: 9))
        var sought: [Double] = []
        timeline.onSelectTime = { sought.append($0) }
        timeline.setScenes([
            VideoSceneItem(time: 0.0, image: dummy),
            VideoSceneItem(time: 12.5, image: dummy),
            VideoSceneItem(time: 42.0, image: dummy),
        ])
        XCTAssertEqual(timeline.selectedIndex, 0)
        XCTAssertTrue(timeline.step(1))
        XCTAssertEqual(timeline.selectedIndex, 1)
        XCTAssertTrue(timeline.step(1))
        XCTAssertEqual(timeline.selectedIndex, 2)
        XCTAssertTrue(timeline.step(1)) // clamped at end
        XCTAssertEqual(timeline.selectedIndex, 2)
        XCTAssertTrue(timeline.step(-1))
        XCTAssertEqual(timeline.selectedIndex, 1)
        XCTAssertEqual(sought, [12.5, 42.0, 42.0, 12.5])
    }

    @MainActor
    func testEmbeddedPageFigmaCommentsCoexistWithMorimotoPageChoicesAndQuoteToInput() throws {
        let specJSON = """
        {
          "kind": "ask",
          "window_title": "HTML レビュー",
          "title": "内容を確認してください",
          "options": [{"id": "ok", "label": "確認した"}],
          "multi_select": false,
          "allow_text": true
        }
        """
        let spec = try JSONDecoder().decode(DialogSpec.self, from: Data(specJSON.utf8))
        let controller = DialogController(spec: spec, specPath: "/tmp/ikesu-page-comments-test.json")
        var emitted: [[String: Any]] = []
        controller.onEmit = { emitted.append($0) }
        controller.build()

        let src = "/tmp/listen.html"
        controller.pageOrder.append(src)

        // 1. Quote-to-input appends markdown blockquote directly to free-text box.
        controller.receivePageCommentMessage(src, ["event": "quote", "text": "ここが気になる行"])
        XCTAssertEqual(controller.currentText(), "> ここが気になる行")

        // 2. Multiple Figma-style pinned comments accumulate across review.
        controller.receivePageCommentMessage(src, [
            "event": "comments",
            "items": [
                ["id": "c1", "quote": "見出しA", "heading": "概要", "selector": "h2", "pageX": 120.0, "pageY": 80.0, "comment": "文言を短くして"],
                ["id": "c2", "quote": "", "heading": "比較表", "selector": "table", "pageX": 300.0, "pageY": 420.0, "comment": "数値を右揃えに"]
            ]
        ])

        // 3. Morimoto-san's existing pageSelectionScript choices coexist cleanly.
        controller.receivePageChoices(src, ["テンポ：ちょうどよい"])

        controller.submit()
        let answerEvent = try XCTUnwrap(emitted.first { ($0["result"] as? String) == "answer" })
        let sentText = try XCTUnwrap(answerEvent["text"] as? String)
        XCTAssertTrue(sentText.contains("> ここが気になる行"))
        XCTAssertTrue(sentText.contains("[ブラウザレビューコメント (2件)]"))
        XCTAssertTrue(sentText.contains("対象ページ: listen.html"))
        XCTAssertTrue(sentText.contains("文言を短くして"))
        XCTAssertTrue(sentText.contains("数値を右揃えに"))
        XCTAssertTrue(sentText.contains("【ページで選んだ内容】"))
        XCTAssertTrue(sentText.contains("・テンポ：ちょうどよい"))

        // 4. Storyboard video scene thumbnail comments format cleanly and submit together.
        let timeline = VideoSceneTimelineView(videoName: "long.mp4")
        let dummy = NSImage(size: NSSize(width: 16, height: 9))
        var capturedVideoComments: [VideoSceneComment] = []
        timeline.onCommentsChanged = { capturedVideoComments = $0 }
        timeline.setScenes([
            VideoSceneItem(time: 14.0, image: dummy),
            VideoSceneItem(time: 514.0, image: dummy),
        ])
        timeline.setComment("タイトルを少し大きく", for: 0)
        timeline.setComment("前の図が0.6秒薄く出ているのを消す", for: 1)
        let formattedVideo = VideoSceneCommentFormatter.format(comments: capturedVideoComments)
        XCTAssertTrue(formattedVideo.contains("[動画タイムラインコメント (2件)]"))
        XCTAssertTrue(formattedVideo.contains("対象動画: long.mp4"))
        XCTAssertTrue(formattedVideo.contains("- 0:14: タイトルを少し大きく"))
        XCTAssertTrue(formattedVideo.contains("- 8:34: 前の図が0.6秒薄く出ているのを消す"))

        controller.close()
    }

    @MainActor
    func testHydrateLocalRichMediaPopulatesVideoAndHTMLInIkesuApp() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-hydrate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let videoFile = tmpDir.appendingPathComponent("clip.mp4")
        let htmlFile = tmpDir.appendingPathComponent("review.html")
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: videoFile)
        try Data("<html><body><h1>Test</h1></body></html>".utf8).write(to: htmlFile)

        let specObj: [String: Any] = [
            "kind": "ask",
            "window_title": "Rich Media Test",
            "title": "動画とHTMLの確認",
            "media_sources": [videoFile.path, htmlFile.path],
            "options": [["id": "ok", "label": "OK"]],
            "multi_select": false,
            "allow_text": true,
        ]
        let specData = try JSONSerialization.data(withJSONObject: specObj)
        let spec = try JSONDecoder().decode(DialogSpec.self, from: specData)
        let controller = DialogController(spec: spec, specPath: tmpDir.appendingPathComponent("spec.json").path)
        controller.onEmit = { _ in }
        controller.embeddedInHost = true
        controller.build()

        DecisionDialogWindowController.hydrateLocalRichMedia(controller: controller, isLocalMachine: true)
        XCTAssertEqual(controller.videoViews.count, 1)
        XCTAssertEqual(controller.videoTimelines.count, 1)
        XCTAssertEqual(controller.pageViews.count, 1)

        controller.close()
    }
}
