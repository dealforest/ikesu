// usage: check <work dir> <video.mp4> [screenshot.png]
// The shared window: a key the decision took stops there (Space plays the
// video once, even after a click on the video), and the list of decisions
// folds away from the icon at the left end of the title bar or with ⌘B.
import AppKit
import AVKit
import Foundation

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.finishLaunching()
app.appearance = NSAppearance(named: .darkAqua)
let root = CommandLine.arguments[1], video = CommandLine.arguments[2]
let shot = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : nil
func pump(_ seconds: TimeInterval) { RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds)) }
func check(_ ok: Bool, _ message: String) { if !ok { fputs("FAIL: \(message)\n", stderr); exit(1) } }
func spec(_ fields: [String: Any]) -> DialogSpec {
  var input: [String: Any] = ["window_title": "一覧の試験", "title": "動画を見てください", "multi_select": false, "allow_text": true,
    "options": [["id": "ok", "label": "これでよい"]]]
  input.merge(fields) { _, new in new }
  return try! JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: input))
}

let inbox = DecisionInboxWindow()
let panel = inbox.panel
// Keys reach the window the way the app delivers them.
NSEvent.addLocalMonitorForEvents(matching: .keyDown) { $0.window === panel ? inbox.handleKey($0) : $0 }
func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
  NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: panel.windowNumber, context: nil,
    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
}
func add(_ name: String, _ fields: [String: Any]) -> DialogController {
  let controller = DialogController(spec: spec(fields), specPath: root + "/" + name)
  controller.embeddedInHost = true
  controller.build()
  inbox.add(key: name, controller: controller, selectIfEmpty: true, bringToFront: true)
  controller.show()
  return controller
}
let first = add("video.json", ["body": "動画: " + video, "media_sources": [video]])
first.respond(["status": "rich_video", "source": video, "path": video])
let second = add("text.json", ["title": "文章だけ", "body": "本文"])
inbox.select(key: "video.json")
pump(1.0)
let content = panel.contentView!
content.layoutSubtreeIfNeeded()
check(inbox.count == 2 && inbox.selectedController === first && first.players.count == 1, "two decisions, the video one shown")
let player = first.players[0], view = first.videoViews[0]

// Space, with the keyboard on the body text and then on the video's own controls.
check(inbox.handleKey(key(" ", 49)) == nil, "a key the decision took is not passed on")
pump(0.6)
check(player.timeControlStatus != .paused, "Space starts the video")
player.pause(); pump(0.3)
check(panel.makeFirstResponder(view), "the video takes the keyboard, as after a click on it")
app.sendEvent(key(" ", 49)); pump(0.8)
check(player.timeControlStatus != .paused, "Space starts the video once, not twice: \(player.timeControlStatus.rawValue)")
app.sendEvent(key(" ", 49)); pump(0.8)
check(player.timeControlStatus == .paused, "Space stops it again: \(player.timeControlStatus.rawValue)")
check(inbox.handleKey(key("x", 7)) != nil, "a key nobody took goes on")

// Typing ends on a click elsewhere or on Esc; the window and the text stay.
func click(at point: NSPoint) {
  let now = ProcessInfo.processInfo.systemUptime
  let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: now, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
  let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: now, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
  // Queue leftMouseUp before dispatching leftMouseDown so NSTextView's modal
  // drag-tracking loop consumes it instead of waiting forever for hardware input.
  app.postEvent(up, atStart: false)
  panel.sendEvent(down)
}
let typing = first.textView!
typing.string = "直す所"
check(panel.makeFirstResponder(typing) && panel.firstResponder === typing, "the text field takes the keyboard")
click(at: typing.convert(NSPoint(x: typing.bounds.midX, y: typing.bounds.midY), to: nil))
check(panel.firstResponder === typing, "a click in the text keeps the typing")
let body = first.bodyScroll!
click(at: body.convert(NSPoint(x: body.bounds.midX, y: body.bounds.midY), to: nil))
pump(0.2)
check(panel.firstResponder !== typing && typing.string == "直す所", "a click elsewhere ends the typing and keeps the text: \(String(describing: panel.firstResponder))")
check(inbox.handleKey(key(" ", 49)) == nil, "Space goes to the video again"); pump(0.5)
first.pauseVideos(); pump(0.3)
check(panel.makeFirstResponder(typing), "typing again")
typing.setMarkedText("へんかん", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
check(typing.hasMarkedText() && inbox.handleKey(key("\u{1b}", 53)) != nil, "Esc during a conversion is left to the input method")
typing.unmarkText()
typing.string = "直す所"
check(inbox.handleKey(key("\u{1b}", 53)) == nil && panel.firstResponder !== typing, "Esc ends the typing")
check(inbox.count == 2 && !first.closed && panel.isVisible && typing.string == "直す所", "the decision stays open with its text")
typing.string = ""

// The list folds away; the window keeps its frame and the decision widens.
let toggle = inbox.listToggle
let at = toggle.convert(toggle.bounds, to: nil)
check(toggle.window === panel && !toggle.isDescendant(of: content) && at.minY >= panel.contentLayoutRect.maxY - 1 && at.maxX < 160, "fold icon is at the left end of the title bar: \(at)")
check(toggle.image != nil && toggle.title.isEmpty && toggle.contentTintColor == .controlAccentColor && toggle.refusesFirstResponder, "icon is lit while the list is shown and takes no focus")
check(toggle.accessibilityLabel() == "判断待ちの一覧を隠す" && (toggle.toolTip ?? "").contains("⌘B"), "icon says what it does: \(toggle.toolTip ?? "")")
func texts(_ view: NSView) -> [String] {
  let own = (view as? NSTextField)?.stringValue
  return (view.isHidden ? [] : (own.map { [$0] } ?? []) + view.subviews.flatMap(texts))
}
let detail = first.rootView!
let before = detail.frame.width, frame = panel.frame, videoBefore = view.frame.width
check(texts(content).contains("文章だけ") && abs(content.bounds.width - before - DecisionInboxWindow.sidebarWidth - 1) < 1, "list is shown beside the decision: \(before) of \(content.bounds.width)")
toggle.performClick(nil)
pump(0.5)
content.layoutSubtreeIfNeeded()
check(inbox.listHidden && abs(detail.frame.width - content.bounds.width) < 1 && detail.frame.minX < 1, "decision takes the whole window: \(detail.frame)")
check(!texts(content).contains("文章だけ"), "the list is out of sight")
check(panel.frame == frame, "window keeps its frame: \(frame) -> \(panel.frame)")
check(view.frame.width >= videoBefore - 1 && abs(view.frame.height - view.frame.width * 9 / 16) < 1, "video keeps its shape: \(view.frame)")
check(toggle.contentTintColor == .secondaryLabelColor && toggle.accessibilityLabel() == "判断待ちの一覧を表示", "icon is plain while the list is folded")
let titleBar = toggle.superview!
check(texts(titleBar) == ["2"], "the number waiting stands beside the icon: \(texts(titleBar))")
if let shot {
  let capture = Process()
  capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
  capture.arguments = ["-x", "-l", String(panel.windowNumber), shot]
  try capture.run(); capture.waitUntilExit()
}
// Folded, the decisions still switch from the keyboard.
check(inbox.handleKey(key("]", 30, [.command])) == nil && inbox.selectedController === second, "⌘] still switches")
check(abs(second.rootView.frame.width - content.bounds.width) < 1, "the other decision is wide too")
check(inbox.handleKey(key("[", 33, [.command])) == nil && inbox.selectedController === first, "⌘[ goes back")
// ⌘B brings the list back as it was.
check(inbox.handleKey(key("b", 11, [.command])) == nil, "⌘B is taken")
pump(0.5)
content.layoutSubtreeIfNeeded()
check(!inbox.listHidden && abs(detail.frame.width - before) < 1 && texts(content).contains("文章だけ"), "list is back: \(detail.frame.width) of \(before)")
check(texts(titleBar).isEmpty && toggle.contentTintColor == .controlAccentColor, "icon is lit again, no number beside it")
print("INBOX_PANEL_PASS window=\(content.bounds.width)x\(content.bounds.height) detail=\(before) folded=\(content.bounds.width)")
first.close(); second.close()
exit(0)
