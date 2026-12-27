// usage: check <work dir> <cached page.html> <original page.html> [screenshot.png]
// A decision with a local page: the page is drawn inside the panel, scaled
// from a browser-width layout, with its script running, and the window is wide.
import AppKit
import Foundation
import WebKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.finishLaunching()
app.appearance = NSAppearance(named: .darkAqua)
let root = CommandLine.arguments[1], cached = CommandLine.arguments[2], source = CommandLine.arguments[3]
let shot = CommandLine.arguments.count > 4 ? CommandLine.arguments[4] : nil
func pump(_ seconds: TimeInterval) { RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds)) }
func check(_ ok: Bool, _ message: String) { if !ok { fputs("FAIL: \(message)\n", stderr); exit(1) } }
func texts(_ view: NSView) -> [String] {
  let own = (view as? NSTextView)?.string ?? (view as? NSTextField)?.stringValue ?? (view as? NSButton)?.title
  return (own.map { [$0] } ?? []) + view.subviews.flatMap(texts)
}
func inside(_ view: NSView, _ container: NSView) -> Bool {
  container.bounds.insetBy(dx: -0.5, dy: -0.5).contains(view.convert(view.bounds, to: container))
}
func script(_ web: WKWebView, _ code: String) -> Any? {
  var result: Any?, done = false
  web.evaluateJavaScript(code) { value, _ in result = value; done = true }
  let limit = Date(timeIntervalSinceNow: 5)
  while !done && Date() < limit { pump(0.05) }
  return result
}

check(isPageSource("/tmp/a b.HTML") && isPageSource("/tmp/a.htm") && !isPageSource("https://example.com/a.html") && !isPageSource("/tmp/a.png"), "page sources")
check(pageZoom(width: 916) == 916 / PageLook.layout && pageZoom(width: 2000) == 1 && pageZoom(width: 100) == 0.4, "zoom fits a browser-width layout")
check(pageHeight(width: 900, regionHeight: 600) == 600 - VideoLook.caption - PageLook.button, "page fills the region")
check(pageHeight(width: 900, regionHeight: 2000) == 675, "page is no taller than 4:3")
check(pageHeight(width: 900, regionHeight: 100) == PageLook.floor, "never below the floor")

func spec(_ fields: [String: Any]) -> DialogSpec {
  var input: [String: Any] = ["window_title": "ページの試験", "title": "この資料でよいですか", "multi_select": false, "allow_text": true,
    "options": [["id": "ok", "label": "これでよい", "description": "このまま進めます"], ["id": "fix", "label": "直す", "description": "コメントに書いた点を直します"]]]
  input.merge(fields) { _, new in new }
  return try! JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: input))
}

let shown = "【変更した内容】\n・図を1枚にまとめました。\n\n【確認する項目】\n1. 流れは合っていますか。"
let controller = DialogController(spec: spec(["body": shown + "\nHTML: " + source, "display_body": shown, "media_sources": [source]]), specPath: root + "/page.json")
var opened: [URL] = []
controller.openLink = { opened.append($0); return true }
controller.build()
controller.show()
let panel = controller.panel!, content = panel.contentView!
let screen = (NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
check(content.bounds.width > Look.width || screen.width < 1200, "page widens the window: \(content.bounds.width)")
check(screen.insetBy(dx: -1, dy: -1).contains(panel.frame), "window stays on screen: \(panel.frame) in \(screen)")

controller.respond(["status": "rich_page", "source": source, "path": cached])
content.layoutSubtreeIfNeeded()
check(controller.pageViews.count == 1, "one page view")
let web = controller.pageViews[0]
check(web.acceptsFirstMouse(for: nil), "the first click on the page reaches it while the window is not selected")
let limit = Date(timeIntervalSinceNow: 10)
while web.isLoading && Date() < limit { pump(0.1) }
pump(0.5)
content.layoutSubtreeIfNeeded()
check(web.frame.width >= 600 || screen.width < 1200, "page is \(web.frame.width)pt wide")
check(web.frame.height >= PageLook.floor, "page is \(web.frame.height)pt tall")
check(inside(web, controller.richScroll.contentView) && inside(web, content), "page is fully visible without scrolling the column")
for card in controller.cards { check(inside(card, content), "choice \(card.option.id) inside the window") }
check(inside(controller.submitButton, content) && inside(controller.textView!, content), "comment and submit inside the window")
check(script(web, "document.getElementById('mark').textContent") as? String == "script ran", "the page's own script runs")
let layout = (script(web, "window.innerWidth") as? NSNumber)?.doubleValue ?? 0
check(abs(layout - Double(web.frame.width / web.pageZoom)) < 2 && layout >= 1000 || screen.width < 1200, "laid out \(layout) wide for a \(web.frame.width)pt view")
let all = texts(content)
check(!all.contains { $0.contains(source) }, "local path is not shown")
check(all.contains((source as NSString).lastPathComponent), "media list names the original file")
check(all.contains("ブラウザで開く"), "open-in-browser button")
// One page: a single tab names it. The page takes the column down to its
// tools, which stay in a row fixed under the column.
let column = controller.richScroll
check(!controller.tabBar.isHidden && controller.tabBar.items.map(\.titleLabel.stringValue) == [(source as NSString).lastPathComponent] && controller.mediaCaptions[source]!.isHidden, "one page has one tab with its name: \(controller.tabBar.items.map(\.titleLabel.stringValue))")
check(!controller.tabBar.items[0].pending && !controller.mediaFooter.isHidden, "nothing is marked, and the tools row is there")
check(column.documentView!.frame.height <= column.contentView.bounds.height + 1, "the column does not scroll: \(column.documentView!.frame.height) in \(column.contentView.bounds.height)")
check(column.convert(column.bounds, to: content).minY + 14 - web.convert(web.bounds, to: content).minY < 2, "page reaches the bottom of the column: \(web.convert(web.bounds, to: content)) in \(column.convert(column.bounds, to: content))")
let tools = texts(controller.mediaFooter)
check(tools.contains("ブラウザで開く") && tools.contains { $0.contains("コメント") } && inside(controller.mediaFooter, content), "comment and open buttons are in the tools row: \(tools)")

// A link click opens the browser and the panel stays on the page.
_ = script(web, "document.getElementById('out').click()")
pump(0.5)
check(opened.map { $0.absoluteString } == ["https://example.com/next"], "link goes to the browser: \(opened)")
check(web.url?.path == URL(fileURLWithPath: cached).path, "panel stays on the page: \(String(describing: web.url))")
// A script cannot take the panel elsewhere.
_ = script(web, "location.href='https://example.com/away'")
pump(0.5)
check(web.url?.path == URL(fileURLWithPath: cached).path && opened.count == 1, "script navigation is refused")
// The button opens the original file, not the private copy.
func button(_ view: NSView) -> SourceOpenButton? { (view as? SourceOpenButton) ?? view.subviews.lazy.compactMap(button).first }
button(content)!.performClick(nil)
check(opened.last == URL(fileURLWithPath: source), "button opens the original: \(String(describing: opened.last))")

// What is chosen in the page goes out with the answer.
func settle() { pump(0.4) }
settle()
check(controller.answerText() == "" && !controller.submitButton.isEnabled, "nothing chosen yet: \(controller.answerText())")
_ = script(web, "document.getElementById('b').click();document.getElementById('flag').click()")
settle()
check(controller.answerText() == "【ページで選んだ内容】\n・案：案B 暗い夜\n・旗を減らす", "radio and checkbox: \(controller.answerText())")
check(controller.submitButton.isEnabled, "a choice in the page is enough to answer")
_ = script(web, "var c=document.getElementById('color');c.value='茶';c.dispatchEvent(new Event('change',{bubbles:true}));document.getElementById('card').click()")
settle()
check(controller.answerText().hasSuffix("・旗を減らす\n・色＝茶\n・3枚目のサムネイル"), "select and pressed toggle: \(controller.answerText())")
_ = script(web, "var r=document.createRange();r.selectNodeContents(document.getElementById('quote'));var s=getSelection();s.removeAllRanges();s.addRange(r)")
settle()
check(controller.answerText().hasSuffix("・選択した文：「夜の藍色が水に見える」"), "selected text: \(controller.answerText())")
check(texts(controller.mediaFooter).contains { $0.hasPrefix("回答と一緒に送る内容：案：案B 暗い夜 ／ 旗を減らす") }, "the tools row shows what will be sent: \(texts(controller.mediaFooter))")
check(controller.unansweredTabs().isEmpty, "one page leaves nothing to ask about")
_ = script(web, "getSelection().removeAllRanges();ikesuDecision.set(['サムネイルは3枚目','題は案2'])")
settle()
controller.textView!.string = "夜はもう少し暗く"
check(controller.answerText() == "夜はもう少し暗く\n\n【ページで選んだ内容】\n・サムネイルは3枚目\n・題は案2", "page's own words follow the comment: \(controller.answerText())")
_ = script(web, "ikesuDecision.clear()")
settle()
check(controller.answerText().contains("・案：案B 暗い夜") && !controller.answerText().contains("題は案2"), "clear goes back to reading the page")
controller.textView!.string = ""
// The body folds away from the icon at the left end of the tab bar: the page
// takes the whole width, laid out again for it, and the answers stay.
func keyDown(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags, in window: NSWindow) -> NSEvent {
  NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
}
let fold = controller.tabBar.foldButton
check(fold.image != nil && inside(fold, controller.tabBar) && fold.frame.minX < 20 && fold.contentTintColor == .controlAccentColor, "fold icon leads the tab bar, lit while the body is shown: \(fold.frame)")
check(fold.accessibilityLabel() == "本文を隠す" && (fold.toolTip ?? "").contains("⌘⇧B") && fold.refusesFirstResponder, "fold icon says what it does")
let wideBefore = web.frame.size, windowBefore = panel.frame
fold.performClick(nil)
pump(0.5)
content.layoutSubtreeIfNeeded()
check(controller.bodyHidden && controller.bodyScroll!.isHidden, "body is folded")
check(abs(controller.mediaPane.frame.width - content.bounds.width) < 1 && controller.mediaPane.frame.minX < 1, "media column fills the window: \(controller.mediaPane.frame)")
check(web.frame.width > wideBefore.width + 300 || screen.width < 1200, "page is wider: \(wideBefore.width) -> \(web.frame.width)")
check(web.pageZoom == pageZoom(width: column.frame.width - 24), "page zoom follows the column: \(web.pageZoom)")
check(inside(web, column.contentView) && inside(web, content) && panel.frame == windowBefore, "wide page fits, window keeps its frame")
for card in controller.cards { check(inside(card, content), "choice \(card.option.id) stays") }
check(inside(controller.submitButton, content) && inside(controller.textView!, content) && inside(fold, content), "answer controls and the icon stay")
check(fold.contentTintColor == .secondaryLabelColor && fold.accessibilityLabel() == "本文を表示", "icon is plain while the body is folded")
let foldedSize = web.frame.size
if let shot {
  let capture = Process()
  capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
  capture.arguments = ["-x", "-l", String(panel.windowNumber), (shot as NSString).deletingPathExtension + "-folded.png"]
  try capture.run(); capture.waitUntilExit()
}
check(controller.handleKey(keyDown("B", 11, [.command, .shift], in: panel)) == nil, "⌘⇧B is taken")
pump(0.5)
content.layoutSubtreeIfNeeded()
check(!controller.bodyHidden && !controller.bodyScroll!.isHidden && abs(web.frame.width - wideBefore.width) < 1 && abs(web.frame.height - wideBefore.height) < 1, "body is back, page as before: \(web.frame.size)")
check(controller.handleKey(keyDown("b", 11, [.command], in: panel)) != nil, "⌘B is left for the list of decisions")
if let shot {
  let capture = Process()
  capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
  capture.arguments = ["-x", "-l", String(panel.windowNumber), shot]
  try capture.run(); capture.waitUntilExit()
  check(capture.terminationStatus == 0, "window capture")
}
controller.close()

// Two pages are behind tabs: one is shown at a time, and an answer that
// leaves one unseen or unanswered asks first.
let other = root + "/案2.html"
let sheet = DialogController.unansweredAlert(["2 案2.html（まだ開いていません）"])
check(sheet.buttons.count == 2 && sheet.buttons[0].title.contains("このまま回答する") && sheet.buttons[0].keyEquivalent == "\r", "Return sends as it is: \(sheet.buttons.map(\.title))")
check(sheet.buttons[1].title.contains("戻って確認する") && sheet.buttons[1].keyEquivalent == "\u{1b}", "Esc goes back")
check(sheet.informativeText.contains("・2 案2.html"), "the sheet lists what is left")
let pair = DialogController(spec: spec(["body": shown, "display_body": shown, "media_sources": [source, other]]), specPath: root + "/pair.json")
var asked: [[String]] = [], reply = false
pair.confirmUnanswered = { left, answer in asked.append(left); answer(reply) }
pair.build()
pair.show()
pair.respond(["status": "rich_page", "source": source, "path": cached])
pair.respond(["status": "rich_page", "source": other, "path": cached])
let pairContent = pair.panel.contentView!
let loaded = Date(timeIntervalSinceNow: 10)
while pair.pageViews.contains(where: { $0.isLoading }) && Date() < loaded { pump(0.1) }
pump(0.6)
pairContent.layoutSubtreeIfNeeded()
let tabs = pair.tabBar
check(!tabs.isHidden && tabs.items.map(\.titleLabel.stringValue) == ["1  確認 資料.html", "2  案2.html"], "tabs name the pages: \(tabs.items.map(\.titleLabel.stringValue))")
check(tabs.items[0].selected && !tabs.items[1].selected && tabs.items.allSatisfy { $0.pending }, "first shown, both still marked")
check(!(tabs.items[0] as NSView is NSButton) && tabs.items[0].accessibilityRole() == .radioButton, "a tab is not a push button")
let one = pair.pageViews[0], two = pair.pageViews[1]
check(!one.isHiddenOrHasHiddenAncestor && two.isHiddenOrHasHiddenAncestor, "only the first page is shown")
check(inside(tabs, pairContent) && inside(one, pair.richScroll.contentView) && tabs.convert(tabs.bounds, to: pairContent).minY >= one.convert(one.bounds, to: pairContent).maxY, "tab bar sits above the page: \(tabs.frame) \(one.frame)")
check(pair.mediaCaptions[source]!.isHidden && pair.mediaCaptions[other]!.isHidden, "the tab carries the name, so the column does not repeat it")
pair.cardClicked(pair.cards[0])
pair.submit()
check(asked == [["1 確認 資料.html（ページの中で何も選んでいません）", "2 案2.html（まだ開いていません）"]], "answering asks about what is left: \(asked)")
check(!pair.answerPending && pair.currentTab == source, "going back sends nothing")
_ = script(one, "document.getElementById('a').click()")
pump(0.4)
check(!tabs.items[0].pending && tabs.items[1].pending, "an answered page loses its mark")
if let shot {
  let capture = Process()
  capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
  capture.arguments = ["-x", "-l", String(pair.panel.windowNumber), (shot as NSString).deletingPathExtension + "-tabs.png"]
  try capture.run(); capture.waitUntilExit()
}
check(pair.handleKey(keyDown("}", 30, [.command, .shift], in: pair.panel)) == nil, "⌘⇧] is taken")
pump(0.6)
pairContent.layoutSubtreeIfNeeded()
check(pair.currentTab == other && tabs.items[1].selected && one.isHiddenOrHasHiddenAncestor && !two.isHiddenOrHasHiddenAncestor, "⌘⇧] shows the next page")
check(inside(two, pair.richScroll.contentView) && two.frame.height >= PageLook.floor && abs(two.frame.height - one.frame.height) < 1, "the second page has the same room: \(two.frame)")
check(texts(pair.mediaFooter.arrangedSubviews.first { !$0.isHidden }!).contains("ブラウザで開く"), "the tools row follows the tab")
check(pair.handleKey(keyDown("{", 33, [.command, .shift], in: pair.panel)) == nil && pair.currentTab == source, "⌘⇧[ goes back")
pair.stepTab(1)
pump(0.3)
reply = true
pair.submit()
check(asked.count == 2 && asked[1] == ["2 案2.html（ページの中で何も選んでいません）"], "only what is still left is asked about: \(asked)")
check(pair.answerPending, "answering anyway sends")
pair.close()
// A comment pinned on a page answers it as well; with nothing left, the
// answer goes out without asking.
let done = DialogController(spec: spec(["body": shown, "display_body": shown, "media_sources": [source, other]]), specPath: root + "/done.json")
var extra = 0
done.confirmUnanswered = { _, answer in extra += 1; answer(false) }
done.build()
done.show()
done.respond(["status": "rich_page", "source": source, "path": cached])
done.respond(["status": "rich_page", "source": other, "path": cached])
let ready = Date(timeIntervalSinceNow: 10)
while done.pageViews.contains(where: { $0.isLoading }) && Date() < ready { pump(0.1) }
pump(0.6)
_ = script(done.pageViews[0], "document.getElementById('a').click()")
done.stepTab(1)
pump(0.4)
done.receivePageCommentMessage(other, ["event": "comments", "items": [["id": "c1", "comment": "ここを直す", "quote": "夜"]]])
pump(0.2)
check(done.unansweredTabs().isEmpty && !done.tabBar.items.contains { $0.pending }, "a choice in one page and a comment on the other leave nothing: \(done.unansweredTabs())")
done.submit()
check(extra == 0 && done.answerPending, "nothing left: sent without asking (asked \(extra))")
check(done.answerText().contains("【ページで選んだ内容：確認 資料.html】\n・案：案A 明るい夜") && done.answerText().contains("ここを直す"), "the choice and the comment go out: \(done.answerText())")
done.close()
print("PAGE_PANEL_PASS folded=\(foldedSize.width)x\(foldedSize.height) window=\(content.bounds.width)x\(content.bounds.height) page=\(web.frame.width)x\(web.frame.height) layout=\(layout) screen=\(screen.width)x\(screen.height)")
exit(0)
