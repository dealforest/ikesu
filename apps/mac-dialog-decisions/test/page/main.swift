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
check(texts(content).contains { $0.hasPrefix("回答と一緒に送る内容：") && $0.contains("・案：案B 暗い夜") }, "the panel shows what will be sent")
_ = script(web, "getSelection().removeAllRanges();ikesuDecision.set(['サムネイルは3枚目','題は案2'])")
settle()
controller.textView!.string = "夜はもう少し暗く"
check(controller.answerText() == "夜はもう少し暗く\n\n【ページで選んだ内容】\n・サムネイルは3枚目\n・題は案2", "page's own words follow the comment: \(controller.answerText())")
_ = script(web, "ikesuDecision.clear()")
settle()
check(controller.answerText().contains("・案：案B 暗い夜") && !controller.answerText().contains("題は案2"), "clear goes back to reading the page")
controller.textView!.string = ""
if let shot {
  let capture = Process()
  capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
  capture.arguments = ["-x", "-l", String(panel.windowNumber), shot]
  try capture.run(); capture.waitUntilExit()
  check(capture.terminationStatus == 0, "window capture")
}
print("PAGE_PANEL_PASS window=\(content.bounds.width)x\(content.bounds.height) page=\(web.frame.width)x\(web.frame.height) layout=\(layout) screen=\(screen.width)x\(screen.height)")
controller.close()
exit(0)
