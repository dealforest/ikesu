import AppKit
import AVKit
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
          "window_title": "判断待ち — sample-sites.test",
          "source": "🤖 claude",
          "location": "sample-sites.test › boss › p5",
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
        XCTAssertEqual(controller.panel.title, "判断待ち — sample-sites.test")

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

    func testSubmitWhileConfirmingDoesNotBypassConfirmationSheet() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-confirm-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let page1 = tmpDir.appendingPathComponent("p1.html").path
        let page2 = tmpDir.appendingPathComponent("p2.html").path
        let specObj: [String: Any] = [
            "kind": "ask",
            "window_title": "Confirm Guard Test",
            "title": "未確認タブの確認中に二重送信しない",
            "media_sources": [page1, page2],
            "options": [["id": "ok", "label": "OK"]],
            "multi_select": false,
            "allow_text": true,
        ]
        let specData = try JSONSerialization.data(withJSONObject: specObj)
        let spec = try JSONDecoder().decode(DialogSpec.self, from: specData)
        let controller = DialogController(spec: spec, specPath: tmpDir.appendingPathComponent("spec.json").path)
        var emittedAnswers = 0
        controller.onEmit = { ev in
            if ev["result"] as? String == "answer" { emittedAnswers += 1 }
        }
        var pendingReply: ((Bool) -> Void)?
        var confirmCalls = 0
        controller.confirmUnanswered = { _, reply in
            confirmCalls += 1
            pendingReply = reply
        }
        controller.embeddedInHost = true
        controller.build()

        controller.cardClicked(controller.cards[0])
        controller.submit()
        XCTAssertEqual(confirmCalls, 1)
        XCTAssertTrue(controller.confirming)
        XCTAssertEqual(emittedAnswers, 0)

        // Calling submit() again while confirmation is open must NOT bypass the sheet.
        controller.submit()
        XCTAssertEqual(confirmCalls, 1)
        XCTAssertFalse(controller.answerPending)
        XCTAssertEqual(emittedAnswers, 0)

        // Cancelling confirmation returns to the unanswered tab without sending.
        pendingReply?(false)
        XCTAssertFalse(controller.confirming)
        XCTAssertEqual(emittedAnswers, 0)
        XCTAssertEqual(controller.currentTab, page2)

        controller.close()
    }

    func testDecisionInboxCountBadgesCenterLabelInsideCircle() throws {
        let inbox = DecisionInboxWindow()
        for i in 1...3 {
            let specObj: [String: Any] = [
                "kind": "ask",
                "window_title": "Badge \(i)",
                "title": "判断待ち \(i)",
                "options": [["id": "ok", "label": "OK"]],
                "multi_select": false,
                "allow_text": true,
            ]
            let spec = try JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: specObj))
            let c = DialogController(spec: spec, specPath: "/tmp/ikesu-badge-\(i).json")
            c.onEmit = { _ in }
            c.embeddedInHost = true
            c.build()
            inbox.add(key: "b\(i)", controller: c, selectIfEmpty: true, bringToFront: false)
        }
        inbox.panel.contentView?.layoutSubtreeIfNeeded()
        let badge = inbox.countBadge
        XCTAssertEqual(badge.text, "3")
        XCTAssertEqual(badge.bounds.width, 18, accuracy: 1.0)
        XCTAssertEqual(badge.bounds.height, 18, accuracy: 0.5)
        XCTAssertEqual(badge.label.frame.midX, badge.bounds.midX, accuracy: 0.5)
        XCTAssertEqual(badge.label.frame.midY, badge.bounds.midY, accuracy: 0.5)

        inbox.toggleList()
        inbox.foldedCountBadge.superview?.layoutSubtreeIfNeeded()
        let folded = inbox.foldedCountBadge
        XCTAssertFalse(folded.isHidden)
        XCTAssertEqual(folded.text, "3")
        XCTAssertEqual(folded.bounds.width, 18, accuracy: 1.0)
        XCTAssertEqual(folded.bounds.height, 18, accuracy: 0.5)
        XCTAssertEqual(folded.label.frame.midX, folded.bounds.midX, accuracy: 0.5)
        XCTAssertEqual(folded.label.frame.midY, folded.bounds.midY, accuracy: 0.5)

        for key in inbox.orderedKeys {
            inbox.remove(key: key)
        }
    }

    func testShortcutsCmdJKAndCtrlTabAndActiveTabExpansion() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-tabs-shortcuts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let video = tmpDir.appendingPathComponent("場面デモ動画.mp4").path
        let pageA = tmpDir.appendingPathComponent("案A_タブとバッジ確認.html").path
        let pageB = tmpDir.appendingPathComponent("案B_未確認チェック用.html").path
        let link = "https://github.com/kazuph/ikesu/pull/327"

        let inbox = DecisionInboxWindow()
        func makeController(title: String, media: [String]) throws -> DialogController {
            let specObj: [String: Any] = [
                "kind": "ask",
                "window_title": title,
                "title": title,
                "media_sources": media,
                "options": [["id": "ok", "label": "OK"]],
                "multi_select": false,
                "allow_text": true,
            ]
            let spec = try JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: specObj))
            let c = DialogController(spec: spec, specPath: tmpDir.appendingPathComponent("\(title).json").path)
            c.onEmit = { _ in }
            c.embeddedInHost = true
            c.build()
            return c
        }

        let c1 = try makeController(title: "1件目", media: [video, pageA, pageB, link])
        let c2 = try makeController(title: "2件目", media: [])
        let c3 = try makeController(title: "3件目", media: [])
        inbox.add(key: "d1", controller: c1, selectIfEmpty: true, bringToFront: false)
        inbox.add(key: "d2", controller: c2, selectIfEmpty: true, bringToFront: false)
        inbox.add(key: "d3", controller: c3, selectIfEmpty: true, bringToFront: false)
        inbox.panel.contentView?.layoutSubtreeIfNeeded()

        func keyEvent(_ ch: String, code: UInt16, mods: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: 0,
                windowNumber: inbox.panel.windowNumber,
                context: nil,
                characters: ch,
                charactersIgnoringModifiers: ch,
                isARepeat: false,
                keyCode: code
            )!
        }

        // ⌘J moves down, ⌘K moves up in the decision list.
        XCTAssertEqual(inbox.selectedKey, "d1")
        XCTAssertNil(inbox.handleKey(keyEvent("j", code: 38, mods: [.command])))
        XCTAssertEqual(inbox.selectedKey, "d2")
        XCTAssertNil(inbox.handleKey(keyEvent("j", code: 38, mods: [.command])))
        XCTAssertEqual(inbox.selectedKey, "d3")
        XCTAssertNil(inbox.handleKey(keyEvent("k", code: 40, mods: [.command])))
        XCTAssertEqual(inbox.selectedKey, "d2")
        XCTAssertNil(inbox.handleKey(keyEvent("k", code: 40, mods: [.command])))
        XCTAssertEqual(inbox.selectedKey, "d1")

        // Ctrl+Tab advances right-column content tabs; Ctrl+Shift+Tab goes back.
        XCTAssertEqual(c1.currentTab, video)
        XCTAssertNil(inbox.handleKey(keyEvent("\t", code: 48, mods: [.control])))
        XCTAssertEqual(c1.currentTab, pageA)
        XCTAssertNil(inbox.handleKey(keyEvent("\t", code: 48, mods: [.control])))
        XCTAssertEqual(c1.currentTab, pageB)

        // When tab 3 (案B_未確認チェック用.html) is selected, it must expand to fit its full title
        // rather than getting crushed to "3 案….html", and no sibling tab may collapse to "...".
        inbox.panel.contentView?.layoutSubtreeIfNeeded()
        let items = c1.tabBar.items
        XCTAssertEqual(items.count, 3)   // the video and two pages; links get no tab
        let activeItem = items[2]
        XCTAssertTrue(activeItem.selected)
        let activeFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let fullTextWidth = ceil((activeItem.titleLabel.stringValue as NSString).size(withAttributes: [.font: activeFont]).width)
        XCTAssertGreaterThanOrEqual(activeItem.titleLabel.frame.width, fullTextWidth - 1)
        for item in items {
            XCTAssertGreaterThanOrEqual(item.frame.width, 80, "tab \(item.titleLabel.stringValue) collapsed too narrow: \(item.frame.width)")
        }

        // Ctrl+Shift+Tab goes back to pageA.
        XCTAssertNil(inbox.handleKey(keyEvent("\u{19}", code: 48, mods: [.control, .shift])))
        XCTAssertEqual(c1.currentTab, pageA)

        for key in inbox.orderedKeys {
            inbox.remove(key: key)
        }
    }

    @MainActor
    func testRemoteVideoURLDoesNotCreateEmptyTabAndPromotesOnlyWhenLoaded() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-remote-mp4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let localVideo = tmpDir.appendingPathComponent("fantasy-x01-comic.mp4")
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: localVideo)
        let missingLocal = tmpDir.appendingPathComponent("missing.mp4").path
        let remoteVideo = "https://mac-3.tail00000.ts.net:8891/fantasy-x01/fantasy-x01-comic.mp4"
        let checkURL = "https://mac-3.tail00000.ts.net:8891/fantasy-x01/kokai_check.html"

        let specObj: [String: Any] = [
            "kind": "agent_prompt",
            "window_title": "Remote + Local Video Test",
            "title": "Question 1/1",
            "body": "動画直リンク: \(remoteVideo)\n確認ページ: \(checkURL)\nローカル: \(localVideo.path)",
            "media_sources": [remoteVideo, checkURL, localVideo.path, missingLocal],
            "options": [["id": "1", "label": "公開する"]],
            "multi_select": false,
            "allow_text": true,
        ]
        let spec = try JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: specObj))
        let controller = DialogController(spec: spec, specPath: tmpDir.appendingPathComponent("spec.json").path)
        controller.onEmit = { _ in }
        controller.embeddedInHost = true
        controller.build()

        // Before hydration: remoteVideo must stay in otherSources (never an empty tab 1).
        XCTAssertEqual(controller.fillSources, [localVideo.path, missingLocal])
        XCTAssertEqual(controller.currentTab, localVideo.path)
        XCTAssertTrue(controller.otherSources.contains(remoteVideo))
        XCTAssertTrue(controller.otherSources.contains(checkURL))

        // Hydrating removes missingLocal cleanly and leaves only the playable local video (links get no tab).
        DecisionDialogWindowController.hydrateLocalRichMedia(controller: controller, isLocalMachine: true)
        XCTAssertEqual(controller.fillSources, [localVideo.path])
        XCTAssertEqual(controller.tabKeys, [localVideo.path])
        XCTAssertEqual(controller.currentTab, localVideo.path)
        XCTAssertEqual(controller.videoViews.count, 1)

        // A rich_error for the skipped Tailscale URL must not create an empty tab or clobber statusLabel.
        controller.respond([
            "status": "rich_error",
            "source": remoteVideo,
            "message": "動画を表示できません: 公開ネットワーク以外のアドレスには接続しません",
        ])
        XCTAssertEqual(controller.fillSources, [localVideo.path])
        XCTAssertEqual(controller.statusLabel.stringValue, "")

        // If a remote HTTP video actually succeeds (public URL in standalone mac-dialog), it promotes cleanly.
        controller.respond([
            "status": "rich_video",
            "source": remoteVideo,
            "path": localVideo.path,
        ])
        XCTAssertEqual(controller.fillSources, [localVideo.path, remoteVideo])
        XCTAssertFalse(controller.otherSources.contains(remoteVideo))
        XCTAssertEqual(controller.videoViews.count, 2)

        controller.close()
    }

    @MainActor
    func testRemoteMachineDecisionDemotesUnreadableLocalTabsInIkesuApp() throws {
        let specObj: [String: Any] = [
            "kind": "agent_prompt",
            "window_title": "Remote Machine Test",
            "title": "mini 側の動画確認",
            "media_sources": ["/Users/sample/remote-only/demo.mp4", "https://example.com/ref"],
            "options": [["id": "1", "label": "OK"]],
            "multi_select": false,
            "allow_text": true,
        ]
        let spec = try JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: specObj))
        let controller = DialogController(spec: spec, specPath: "/tmp/ikesu-remote-machine-spec.json")
        controller.onEmit = { _ in }
        controller.embeddedInHost = true
        controller.build()

        DecisionDialogWindowController.hydrateLocalRichMedia(controller: controller, isLocalMachine: false)
        XCTAssertTrue(controller.fillSources.isEmpty)
        XCTAssertTrue(controller.tabKeys.isEmpty)
        XCTAssertTrue(controller.tabBar.isHidden)
        XCTAssertTrue(controller.otherSources.contains("/Users/sample/remote-only/demo.mp4"))

        controller.close()
    }

    @MainActor
    func testVideoFullscreenButtonOpensAndRestoresPlayerCleanly() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-fs-video-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let localVideo = tmpDir.appendingPathComponent("short.mp4")
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: localVideo)

        let specObj: [String: Any] = [
            "kind": "agent_prompt",
            "window_title": "Fullscreen Video Test",
            "title": "全画面テスト",
            "media_sources": [localVideo.path],
            "options": [["id": "1", "label": "OK"]],
            "multi_select": false,
            "allow_text": true,
        ]
        let spec = try JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: specObj))
        let controller = DialogController(spec: spec, specPath: tmpDir.appendingPathComponent("spec.json").path)
        controller.onEmit = { _ in }
        controller.embeddedInHost = true
        controller.build()

        let fsButton = try XCTUnwrap(controller.videoFullscreenButtons[localVideo.path])
        XCTAssertEqual(fsButton.title, "", "an icon over the video's corner, without text")
        XCTAssertEqual(fsButton.accessibilityLabel(), "全画面")
        XCTAssertFalse(fsButton.isEnabled, "fullscreen button stays disabled until rich_video loads")

        DecisionDialogWindowController.hydrateLocalRichMedia(controller: controller, isLocalMachine: true)
        XCTAssertTrue(fsButton.isEnabled)
        let inlineAV = try XCTUnwrap(controller.videoViewsBySource[localVideo.path] as? AVPlayerView)
        let originalPlayer = try XCTUnwrap(inlineAV.player)

        // Open fullscreen: transfers live AVPlayer to fullscreen window without duplicating player.
        controller.toggleVideoFullscreen(fsButton)
        let session = try XCTUnwrap(controller.fullscreenVideoSession)
        XCTAssertEqual(session.source, localVideo.path)
        XCTAssertTrue(session.fsPlayerView?.player === originalPlayer)
        XCTAssertNil(inlineAV.player)
        XCTAssertGreaterThan(session.window.level.rawValue, NSWindow.Level.mainMenu.rawValue)

        // Pressing Esc exits fullscreen and restores AVPlayer back to inline player view.
        let esc = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: session.window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        )!
        XCTAssertEqual(session.window.onKeyDown?(esc), true)
        XCTAssertNil(controller.fullscreenVideoSession)
        XCTAssertTrue(inlineAV.player === originalPlayer)

        // Opening fullscreen and closing controller cleans up fullscreen session automatically.
        controller.openVideoFullscreen(source: localVideo.path)
        XCTAssertNotNil(controller.fullscreenVideoSession)
        controller.close()
        XCTAssertNil(controller.fullscreenVideoSession)
    }

    /// The guard's space grants (1・3・6・12・24時間, one group) are one card: 任せる with
    /// an hours pulldown defaulting to 1時間, so the row holds 承認・任せる・却下
    /// instead of wrapping. The card answers with the chosen hours' option id.
    @MainActor
    func testGroupedOptionsAreOneCardWithHoursPulldown() throws {
        let button = "任せる（このスペースの http-write）"
        let hours = ["1", "3", "6", "12", "24"]
        let grouped = hours.map { h in
            "{\"id\": \"space_\(h)h\", \"label\": \"\(h)時間\(button)\", \"group\": \"space\", \"group_label\": \"\(button)\", \"choice_label\": \"\(h)時間\"}"
        }.joined(separator: ",")
        func make(draft: String = "") throws -> DialogController {
            let specJSON = """
            {
              "kind": "command_guard",
              "window_title": "判断待ち",
              "title": "実行確認: curl",
              "options": [{"id": "approve", "label": "承認"}, \(grouped), {"id": "reject", "label": "却下"}],
              "multi_select": false,
              "allow_text": true\(draft)
            }
            """
            let spec = try JSONDecoder().decode(DialogSpec.self, from: Data(specJSON.utf8))
            let controller = DialogController(spec: spec, specPath: "/tmp/ikesu-group-test.json")
            controller.build()
            return controller
        }
        let controller = try make()
        var emitted: [[String: Any]] = []
        controller.onEmit = { emitted.append($0) }
        XCTAssertEqual(controller.cards.map(\.option.id), ["approve", "space_1h", "reject"])
        let card = controller.cards[1]
        let popup = try XCTUnwrap(card.choicePopup)
        XCTAssertEqual(popup.itemTitles, hours.map { "\($0)時間" })
        XCTAssertEqual(popup.indexOfSelectedItem, 0)
        XCTAssertNil(controller.cards[0].choicePopup)
        XCTAssertNil(controller.cards[2].choicePopup)

        // ⌘2 picks the grouped card at its default; picking 12時間 keeps it selected.
        controller.cardClicked(card)
        XCTAssertEqual(controller.checkedIds(), ["space_1h"])
        popup.selectItem(at: 3)
        controller.cardChoiceChanged(card)
        XCTAssertEqual(controller.checkedIds(), ["space_12h"])
        controller.submit()
        let answer = emitted.first { ($0["result"] as? String) == "answer" }
        XCTAssertEqual(answer?["option_ids"] as? [String], ["space_12h"])
        controller.close()

        // Choosing hours on an unselected card selects it; a saved draft restores the hours.
        let other = try make()
        other.onEmit = { _ in }
        other.cardClicked(other.cards[0])
        other.cards[1].choicePopup?.selectItem(at: 4)
        other.cardChoiceChanged(other.cards[1])
        XCTAssertEqual(other.checkedIds(), ["space_24h"])
        other.close()
        let restored = try make(draft: ", \"draft\": {\"option_ids\": [\"space_6h\"], \"text\": \"\"}")
        restored.onEmit = { _ in }
        XCTAssertEqual(restored.checkedIds(), ["space_6h"])
        XCTAssertEqual(restored.cards[1].choicePopup?.titleOfSelectedItem, "6時間")
        restored.close()
    }

    @MainActor
    func testDialogKeepsMediaPathsAsWrappedCopyableLinksAndIgnoresLegacyDisplayBody() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ikesu-media-path-links-\(UUID().uuidString)")
        let deepDir = root.appendingPathComponent("src/github.com/example/video-projects/2026-12-29_chibi_talk/out")
        try fm.createDirectory(at: deepDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let videoPath = deepDir.appendingPathComponent("x_post.mp4").path
        let imagePath = deepDir.appendingPathComponent("frame.png").path
        let audioPath = deepDir.appendingPathComponent("voice.m4a").path
        let htmlPath = deepDir.appendingPathComponent("report.html").path
        let quotedVideoPath = deepDir.appendingPathComponent("clip_quoted.mp4").path
        for path in [videoPath, imagePath, audioPath, htmlPath, quotedVideoPath] {
            XCTAssertTrue(fm.createFile(atPath: path, contents: Data("x".utf8)))
        }

        let body = [
            "動画ファイル（15.0秒・1080x1920）",
            videoPath,
            "動画: \(quotedVideoPath)",
            "画像: `\(imagePath)`",
            "音声: \"\(audioPath)\"",
            "資料: [確認資料](\(htmlPath))",
        ].joined(separator: "\n")

        // Even if a legacy bridge still sends display_body with paths stripped,
        // the updated panel ignores display_body and renders spec.body verbatim.
        let payload: [String: Any] = [
            "kind": "agent_prompt",
            "window_title": "動画確認",
            "title": "この動画で進めてよいですか",
            "body": body,
            "display_body": "動画ファイル（15.0秒・1080x1920）",
            "media_sources": [videoPath, quotedVideoPath, imagePath, audioPath, htmlPath],
            "options": [["id": "ok", "label": "よい"], ["id": "fix", "label": "直す"]],
            "multi_select": false,
            "allow_text": true,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let spec = try JSONDecoder().decode(DialogSpec.self, from: data)
        let controller = DialogController(spec: spec, specPath: root.appendingPathComponent("spec.json").path)
        var opened: [URL] = []
        controller.onEmit = { _ in }
        controller.openLink = { url in
            opened.append(url)
            return true
        }
        controller.build()
        defer { controller.close() }

        // Force layout in the left body column so the long deep path wraps across visual lines.
        controller.panel.contentView?.layoutSubtreeIfNeeded()

        // Wait for connectFileLinks background check to finish applying .link attributes.
        let deadline = Date().addingTimeInterval(5)
        while controller.pendingFileLinks > 0 && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(controller.pendingFileLinks, 0)

        func richLabels(in view: NSView) -> [RichTextLabel] {
            view.subviews.flatMap { ($0 as? RichTextLabel).map { [$0] } ?? richLabels(in: $0) }
        }
        let bodyLabel = try XCTUnwrap(richLabels(in: controller.panel.contentView!).first { $0.string == body })
        XCTAssertTrue(bodyLabel.isSelectable)

        // Every path form (bare, labeled, backtick, quoted, markdown) remains verbatim in the body.
        let nsBody = bodyLabel.string as NSString
        for path in [videoPath, quotedVideoPath, imagePath, audioPath, htmlPath] {
            let range = nsBody.range(of: path)
            XCTAssertNotEqual(range.location, NSNotFound, "missing path in body: \(path)")
            XCTAssertEqual(nsBody.substring(with: range), path)
            XCTAssertFalse(nsBody.substring(with: range).contains("\n"))

            var eff = NSRange(location: 0, length: 0)
            let link = bodyLabel.textStorage?.attribute(.link, at: range.location, effectiveRange: &eff) as? String
            XCTAssertEqual(link, path, "expected link attribute for \(path)")
            XCTAssertEqual(eff, range, "entire path must be a single contiguous link range for \(path)")
        }

        // Verify the long deep video path actually soft-wraps across multiple visual lines in the narrow column,
        // while staying one contiguous link and copying without inserted newlines.
        let videoRange = nsBody.range(of: videoPath)
        bodyLabel.setFrameSize(NSSize(width: 240, height: 600))
        let lm = try XCTUnwrap(bodyLabel.layoutManager)
        let tc = try XCTUnwrap(bodyLabel.textContainer)
        tc.containerSize = NSSize(width: 240, height: CGFloat.greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        let glyphRange = lm.glyphRange(forCharacterRange: videoRange, actualCharacterRange: nil)
        var lineCount = 0
        lm.enumerateLineFragments(forGlyphRange: glyphRange) { _, _, _, _, _ in lineCount += 1 }
        XCTAssertGreaterThanOrEqual(lineCount, 2, "expected long path to soft-wrap across multiple lines")

        // Copy simulation: selecting the path range yields the exact unbroken path with no newline.
        bodyLabel.setSelectedRange(videoRange)
        XCTAssertEqual(nsBody.substring(with: bodyLabel.selectedRange()), videoPath)

        // Clicking the link opens the path exactly once via openLink (no real app launched).
        let midLink = try XCTUnwrap(bodyLabel.textStorage?.attribute(.link, at: videoRange.location + videoRange.length - 2, effectiveRange: nil))
        XCTAssertTrue(controller.textView(bodyLabel, clickedOnLink: midLink, at: videoRange.location + videoRange.length - 2))
        XCTAssertEqual(opened, [URL(fileURLWithPath: videoPath)])
    }

    @MainActor
    func testApprovalTargetRangeWithJapaneseEmojiAndOutOfBoundsDefenses() throws {
        func richLabels(in view: NSView) -> [RichTextLabel] {
            view.subviews.flatMap { ($0 as? RichTextLabel).map { [$0] } ?? richLabels(in: $0) }
        }
        func redUTF16Indices(in label: RichTextLabel) -> [Int] {
            let attr = label.attributedString()
            return (0..<(label.string as NSString).length).filter { index in
                (attr.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor) == .systemRed
            }
        }
        func buildController(kind: String, command: String, start: Int, length: Int) throws -> DialogController {
            let payload: [String: Any] = [
                "kind": kind,
                "window_title": "判断待ち",
                "title": "実行確認",
                "approval_command": command,
                "approval_target_range": ["start": start, "length": length],
                "options": [["id": "approve", "label": "承認"], ["id": "reject", "label": "却下"]],
                "multi_select": false,
                "allow_text": true,
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let spec = try JSONDecoder().decode(DialogSpec.self, from: data)
            let controller = DialogController(spec: spec, specPath: "/tmp/ikesu-unicode-range-test.json")
            controller.onEmit = { _ in }
            controller.build()
            return controller
        }

        // 1. Japanese whole command (UTF-8 = 20 bytes, UTF-16 = 10 code units).
        do {
            let cmd = "echo こんにちは"
            let c = try buildController(kind: "command_guard", command: cmd, start: 0, length: (cmd as NSString).length)
            defer { c.close() }
            let label = try XCTUnwrap(richLabels(in: c.panel.contentView!).first { $0.string == cmd })
            XCTAssertEqual(redUTF16Indices(in: label), Array(0..<10))
        }

        // 2. Japanese + emoji prefix (surrogate pair U+1F389 takes 2 UTF-16 code units).
        do {
            let target = "rm /outside/日本語🎉.md"
            let cmd = target + " && echo 確認"
            let targetUTF16 = (target as NSString).length
            XCTAssertEqual(targetUTF16, 20)
            let c = try buildController(kind: "command_guard", command: cmd, start: 0, length: targetUTF16)
            defer { c.close() }
            let label = try XCTUnwrap(richLabels(in: c.panel.contentView!).first { $0.string == cmd })
            XCTAssertEqual(redUTF16Indices(in: label), Array(0..<targetUTF16))
        }

        // 3. Claude tool_permission with Japanese and emoji.
        do {
            let cmd = "echo こんにちは 🎉"
            let c = try buildController(kind: "tool_permission", command: cmd, start: 0, length: (cmd as NSString).length)
            defer { c.close() }
            let label = try XCTUnwrap(richLabels(in: c.panel.contentView!).first { $0.string == cmd })
            XCTAssertEqual(redUTF16Indices(in: label), Array(0..<13))
        }

        // 4. Legacy daemon sending UTF-8 byte length (20 for 10-unit UTF-16 string) must not crash.
        do {
            let cmd = "echo こんにちは"
            let c = try buildController(kind: "command_guard", command: cmd, start: 0, length: cmd.utf8.count)
            defer { c.close() }
            let label = try XCTUnwrap(richLabels(in: c.panel.contentView!).first { $0.string == cmd })
            XCTAssertEqual(redUTF16Indices(in: label), Array(0..<10))
        }

        // 5. Out-of-bounds, negative, zero, huge lengths, and mid-surrogate boundaries must never crash.
        XCTAssertNil(clampedUTF16Range(location: -1, length: 5, in: "echo こんにちは"))
        XCTAssertNil(clampedUTF16Range(location: 0, length: 0, in: "echo こんにちは"))
        XCTAssertNil(clampedUTF16Range(location: 0, length: -3, in: "echo こんにちは"))
        XCTAssertNil(clampedUTF16Range(location: 100, length: 5, in: "echo こんにちは"))
        XCTAssertEqual(clampedUTF16Range(location: 0, length: Int.max, in: "echo こんにちは"), NSRange(location: 0, length: 10))
        // "a🎉b" has UTF-16 layout: [0]='a', [1]=lead, [2]=trail, [3]='b'.
        XCTAssertEqual(clampedUTF16Range(location: 0, length: 2, in: "a🎉b"), NSRange(location: 0, length: 3))
        XCTAssertEqual(clampedUTF16Range(location: 2, length: 2, in: "a🎉b"), NSRange(location: 1, length: 3))

        // Direct richLabel call with invalid ranges must not throw NSRangeException.
        let safeLabel = richLabel("echo 🎉", size: 13, mono: true, commandRanges: [
            NSRange(location: 0, length: 99),
            NSRange(location: -5, length: 10),
            NSRange(location: 50, length: 5),
        ])
        XCTAssertEqual(redUTF16Indices(in: safeLabel), Array(0..<7))

        // commandBodyRanges with Japanese & emoji must return exact UTF-16 ranges.
        let jpCmd = "echo こんにちは 🎉"
        let body = "ブロック理由：確認\nコマンド: \(jpCmd)\n\n理由文"
        let bodyRanges = commandBodyRanges(body, commands: [jpCmd])
        XCTAssertEqual(bodyRanges.count, 1)
        XCTAssertEqual((body as NSString).substring(with: bodyRanges[0]), jpCmd)
    }

    @MainActor
    func testKeyPanelFocusOrderingAndCoveredInboxPlacement() throws {
        final class SpyKeyPanel: KeyPanel {
            var events: [String] = []
            var fakeVisible = false
            var simulateDelegateOnKey = false
            var simulateDelegateOnMain = false

            override var isVisible: Bool { fakeVisible }

            override func makeKeyAndOrderFront(_ sender: Any?) {
                events.append("makeKeyAndOrderFront")
                if simulateDelegateOnKey {
                    let note = Notification(name: NSWindow.didBecomeKeyNotification, object: self)
                    (delegate as? DecisionInboxWindow)?.windowDidBecomeKey(note)
                    (delegate as? DialogController)?.windowDidBecomeKey(note)
                }
            }

            override func orderFrontRegardless() {
                events.append("orderFrontRegardless")
            }

            override func makeMain() {
                events.append("makeMain")
                if simulateDelegateOnMain {
                    let note = Notification(name: NSWindow.didBecomeMainNotification, object: self)
                    (delegate as? DecisionInboxWindow)?.windowDidBecomeMain(note)
                    (delegate as? DialogController)?.windowDidBecomeMain(note)
                }
            }

            override func makeKey() {
                events.append("makeKey")
            }

            override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
                events.append("orderBelow:\(otherWin)")
            }

            override func orderOut(_ sender: Any?) {
                fakeVisible = false
                events.append("orderOut")
            }
        }

        func makeController(id: String) throws -> DialogController {
            let specJSON = """
            {
              "kind": "ask",
              "window_title": "Focus Test \(id)",
              "title": "フォーカス試験 \(id)",
              "options": [{"id": "ok", "label": "OK"}],
              "multi_select": false,
              "allow_text": false
            }
            """
            let spec = try JSONDecoder().decode(DialogSpec.self, from: Data(specJSON.utf8))
            let c = DialogController(spec: spec, specPath: "/tmp/ikesu-focus-\(id).json")
            c.onEmit = { _ in }
            c.build()
            return c
        }

        func clickEvent(window: NSWindow) -> NSEvent {
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 20, y: 20),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )!
        }

        // Default DecisionInboxWindow starts WITHOUT .nonactivatingPanel and WITH .managed.
        let defaultInbox = DecisionInboxWindow()
        XCTAssertFalse(defaultInbox.panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(defaultInbox.panel.collectionBehavior.contains(.managed))
        XCTAssertTrue(defaultInbox.panel.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertEqual(defaultInbox.panel.level, .normal)

        let spy = SpyKeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: Look.width + DecisionInboxWindow.sidebarWidth, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let inbox = DecisionInboxWindow(panel: spy)

        XCTAssertFalse(spy.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(spy.collectionBehavior.contains(.managed))
        XCTAssertEqual(spy.level, .normal)

        var active = false
        var selfFrontmost = false
        var activateCalls = 0
        spy.isAppActive = { active }
        spy.isSelfFrontmost = { selfFrontmost }
        spy.activateApp = { activateCalls += 1 }
        spy.simulateDelegateOnKey = true
        spy.simulateDelegateOnMain = true

        // 1. Clicking while app is inactive removes .nonactivatingPanel, activates AND raises/focuses (without recursive orderFront).
        spy.styleMask.insert(.nonactivatingPanel)
        spy.events.removeAll()
        spy.sendEvent(clickEvent(window: spy))
        XCTAssertFalse(spy.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(activateCalls, 1)
        XCTAssertEqual(spy.events, ["makeKeyAndOrderFront", "orderFrontRegardless", "makeMain"])

        // 2. Clicking while app is ALREADY active (e.g. behind Ikesu main window) still raises/focuses without re-activating.
        active = true
        selfFrontmost = true
        activateCalls = 0
        spy.events.removeAll()
        spy.sendEvent(clickEvent(window: spy))
        XCTAssertFalse(spy.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(activateCalls, 0)
        XCTAssertEqual(spy.events, ["makeKeyAndOrderFront", "orderFrontRegardless", "makeMain"])

        // 3. windowDidBecomeKey / windowDidBecomeMain raise only when app is active and object matches panel.
        let otherWindow = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        active = false
        spy.events.removeAll()
        inbox.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: spy))
        inbox.windowDidBecomeMain(Notification(name: NSWindow.didBecomeMainNotification, object: spy))
        XCTAssertTrue(spy.events.isEmpty)

        active = true
        inbox.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: otherWindow))
        inbox.windowDidBecomeMain(Notification(name: NSWindow.didBecomeMainNotification, object: otherWindow))
        XCTAssertTrue(spy.events.isEmpty)

        inbox.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: spy))
        inbox.windowDidBecomeMain(Notification(name: NSWindow.didBecomeMainNotification, object: spy))
        XCTAssertEqual(spy.events, ["orderFrontRegardless", "orderFrontRegardless"])

        // windowDidResignKey immediately removes .nonactivatingPanel (ignores unrelated windows).
        spy.styleMask.insert(.nonactivatingPanel)
        inbox.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: otherWindow))
        XCTAssertTrue(spy.styleMask.contains(.nonactivatingPanel))
        inbox.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: spy))
        XCTAssertFalse(spy.styleMask.contains(.nonactivatingPanel))

        // 4. DialogController starts WITHOUT .nonactivatingPanel and WITH .managed, and obeys active-only ordering + resign key cleanup.
        let standalone = try makeController(id: "standalone")
        XCTAssertFalse(standalone.panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(standalone.panel.collectionBehavior.contains(.managed))
        XCTAssertEqual(standalone.panel.level, .normal)
        let standaloneSpy = SpyKeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        var standaloneActive = false
        standaloneSpy.isAppActive = { standaloneActive }
        standalone.panel = standaloneSpy
        standaloneSpy.delegate = standalone
        standalone.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: standaloneSpy))
        standalone.windowDidBecomeMain(Notification(name: NSWindow.didBecomeMainNotification, object: standaloneSpy))
        XCTAssertTrue(standaloneSpy.events.isEmpty)

        // takeInput() while inactive temporarily inserts .nonactivatingPanel, orders front, and makes key.
        standalone.takeInput()
        XCTAssertTrue(standaloneSpy.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(standaloneSpy.events, ["orderFrontRegardless", "makeKey"])

        // Resigning key clears .nonactivatingPanel immediately.
        standalone.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: standaloneSpy))
        XCTAssertFalse(standaloneSpy.styleMask.contains(.nonactivatingPanel))

        standaloneSpy.events.removeAll()
        standaloneActive = true
        standalone.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: standaloneSpy))
        standalone.windowDidBecomeMain(Notification(name: NSWindow.didBecomeMainNotification, object: standaloneSpy))
        XCTAssertEqual(standaloneSpy.events, ["orderFrontRegardless", "orderFrontRegardless"])
        standalone.close()

        // 5. Already-open visible inbox placement rules.
        active = false
        selfFrontmost = false
        activateCalls = 0
        let c1 = try makeController(id: "1")
        let c2 = try makeController(id: "2")
        let c3 = try makeController(id: "3")
        let c4 = try makeController(id: "4")

        // Auto-open in front while inactive temporarily inserts .nonactivatingPanel, orders front, and makes key without activating NSApp.
        spy.events.removeAll()
        inbox.add(key: "1", controller: c1, selectIfEmpty: true, bringToFront: false, placement: nil)
        spy.fakeVisible = true
        XCTAssertEqual(activateCalls, 0)
        XCTAssertTrue(spy.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(spy.events, ["orderFrontRegardless", "makeKey"])

        // Resign key clears .nonactivatingPanel so Mission Control / All Applications treats the window as activating.
        inbox.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: spy))
        XCTAssertFalse(spy.styleMask.contains(.nonactivatingPanel))

        // Covered inbox (`placement.behind == nil`) while already visible does NOT raise, steal key focus, or activate NSApp.
        spy.events.removeAll()
        inbox.add(
            key: "2",
            controller: c2,
            selectIfEmpty: true,
            bringToFront: false,
            placement: PanelPlacement(behind: nil, reason: "all_panels_covered", openPanels: 1, coveredPanels: 1)
        )
        XCTAssertEqual(activateCalls, 0)
        XCTAssertFalse(spy.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(spy.events.isEmpty)

        // Background placement (`placement.behind != nil`) on already-visible inbox does NOT raise or steal key focus.
        spy.events.removeAll()
        inbox.add(
            key: "3",
            controller: c3,
            selectIfEmpty: true,
            bringToFront: false,
            placement: PanelPlacement(behind: 99, reason: "panel_in_front", openPanels: 1, coveredPanels: 0)
        )
        XCTAssertFalse(spy.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(spy.events.isEmpty)

        // Active presentInFrontWithoutActivating() clears .nonactivatingPanel and only orders front + makes key (never makeMain).
        active = true
        spy.styleMask.insert(.nonactivatingPanel)
        spy.events.removeAll()
        spy.presentInFrontWithoutActivating()
        XCTAssertFalse(spy.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(spy.events, ["orderFrontRegardless", "makeKey"])
        active = false

        // Initial background placement (`placement.behind != nil`) does NOT leave .nonactivatingPanel set.
        let bgSpy = SpyKeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: Look.width + DecisionInboxWindow.sidebarWidth, height: 600),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        bgSpy.isAppActive = { false }
        let bgInbox = DecisionInboxWindow(panel: bgSpy)
        let bgC = try makeController(id: "bg")
        bgInbox.add(
            key: "bg",
            controller: bgC,
            selectIfEmpty: true,
            bringToFront: false,
            placement: PanelPlacement(behind: 77, reason: "panel_in_front", openPanels: 1, coveredPanels: 0)
        )
        XCTAssertFalse(bgSpy.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(bgSpy.events, ["orderBelow:77"])
        bgInbox.remove(key: "bg")
        bgC.close()

        // No placement passed on already-visible inbox does NOT raise or steal key focus.
        spy.events.removeAll()
        inbox.add(key: "4", controller: c4, selectIfEmpty: true, bringToFront: false, placement: nil)
        XCTAssertTrue(spy.events.isEmpty)

        // bringToFront removes .nonactivatingPanel and uses raiseAndFocus() (makeKeyAndOrderFront + orderFrontRegardless + makeMain).
        spy.styleMask.insert(.nonactivatingPanel)
        active = true
        spy.events.removeAll()
        inbox.bringToFront(selecting: "2")
        XCTAssertFalse(spy.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(inbox.selectedKey, "2")
        XCTAssertEqual(spy.events, ["makeKeyAndOrderFront", "orderFrontRegardless", "makeMain"])

        for key in inbox.orderedKeys {
            inbox.remove(key: key)
        }
        c1.close()
        c2.close()
        c3.close()
        c4.close()
    }
}
