// usage: check <work dir> <video.mp4> [screenshot.png]
// A decision with a video: wide window, sound on, stopped, Space plays and
// pauses, and the local path is not in the body text.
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
func texts(_ view: NSView) -> [String] {
  let own = (view as? NSTextView)?.string ?? (view as? NSTextField)?.stringValue
  return (own.map { [$0] } ?? []) + view.subviews.flatMap(texts)
}
func inside(_ view: NSView, _ container: NSView) -> Bool {
  container.bounds.insetBy(dx: -0.5, dy: -0.5).contains(view.convert(view.bounds, to: container))
}

// Widths: the target on a wide screen, less beside the text column on a
// narrow one, and less again when the room above the bottom bar is short.
check(videoWidth(screen: NSSize(width: 1512, height: 944)) == 900, "wide screen shows 900pt")
check(videoWidth(screen: NSSize(width: 1280, height: 800)) == 760, "narrow screen fits beside the text")
check(videoWidth(screen: NSSize(width: 1512, height: 944), regionHeight: 512) == 800, "short region narrows the video")
check(videoWidth(screen: NSSize(width: 800, height: 600), regionHeight: 100) == VideoLook.floor, "never below the floor")
check(videoWindowWidth(video: 900) == 1380 && videoWindowWidth(video: 320) == Look.width, "window follows the video")
check(isVideoSource("/tmp/a b.MP4") && isVideoSource("https://example.com/x.webm?t=1") && !isVideoSource("/tmp/a.png"), "video sources")
let page = webVideoDocument(URL(fileURLWithPath: "/tmp/a.webm"))
check(!page.contains("muted") && !page.contains("autoplay") && page.contains("controls"), "WebKit video has sound and does not autoplay")

func spec(_ fields: [String: Any]) -> DialogSpec {
  var input: [String: Any] = ["window_title": "動画の試験", "title": "この動画でよいですか", "multi_select": false, "allow_text": true,
    "options": [["id": "ok", "label": "これでよい", "description": "このまま進めます"], ["id": "fix", "label": "直す", "description": "コメントに書いた点を直します"]]]
  input.merge(fields) { _, new in new }
  return try! JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: input))
}

// Without a video nothing changes: 1080pt window, 32% media column.
let plain = DialogController(spec: spec(["body": "本文だけの判断待ちです。", "media_sources": ["https://example.com/a"]]), specPath: root + "/plain.json")
plain.build()
let plainRoot = plain.panel.contentView!
plainRoot.layoutSubtreeIfNeeded()
check(plainRoot.bounds.width == Look.width, "no video keeps the window width: \(plainRoot.bounds.width)")
check(abs(plain.richScroll.frame.width - Look.width * 0.32) < 1, "no video keeps the media column: \(plain.richScroll.frame.width)")
plain.panel.orderOut(nil)

let body = "5カット目の差し替えです。\n動画: \(video)\n参考 https://example.com/reference\n\n気になる点はコメントに書いてください。"
let shown = "5カット目の差し替えです。\n参考 https://example.com/reference\n\n気になる点はコメントに書いてください。"
let controller = DialogController(spec: spec(["body": body, "display_body": shown, "media_sources": ["https://example.com/reference", video]]), specPath: root + "/video.json")
controller.build()
controller.show()
let panel = controller.panel!, content = panel.contentView!
let screen = (NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
check(content.bounds.width > Look.width || screen.width < 1200, "video widens the window: \(content.bounds.width)")
check(screen.insetBy(dx: -1, dy: -1).contains(panel.frame), "window stays on screen: \(panel.frame) in \(screen)")
print("first responder at open: \(panel.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")

controller.respond(["status": "rich_video", "source": video, "path": video])
pump(1.0)
content.layoutSubtreeIfNeeded()
check(controller.players.count == 1 && controller.videoViews.count == 1, "one native player")
let player = controller.players[0], view = controller.videoViews[0]
check(!player.isMuted && player.volume > 0, "sound is on")
check(player.rate == 0 && player.timeControlStatus == .paused, "opens stopped")
let expected = videoWidth(screen: screen.size, regionHeight: screen.height - VideoLook.margin - (panel.frame.height - panel.contentLayoutRect.height) - (content.bounds.height - controller.richScroll.frame.height))
check(view.frame.width >= expected - 20, "video is \(view.frame.width)pt wide, expected about \(expected)")
check(abs(view.frame.height - view.frame.width * 9 / 16) < 1, "16:9 box")
check(inside(view, controller.richScroll.contentView) && inside(view, content), "video is fully visible without scrolling")
for card in controller.cards { check(inside(card, content), "choice \(card.option.id) inside the window") }
check(inside(controller.submitButton, content) && inside(controller.textView!, content), "comment and submit inside the window")
let all = texts(content)
check(!all.contains { $0.contains(video) }, "local path is not shown")
check(all.contains { $0.contains("https://example.com/reference") } && all.contains(shown), "http link and the rest of the body stay")
check(all.contains((video as NSString).lastPathComponent), "media list names the file")

func space(repeated: Bool = false) -> NSEvent {
  NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: repeated, keyCode: 49)!
}
// Typing in the comment keeps Space as a character.
panel.makeKey(); panel.makeFirstResponder(controller.textView!)
check(controller.handleKey(space()) != nil, "Space in the comment is left to the text view")
pump(0.3)
check(player.timeControlStatus == .paused, "typing Space does not start the video")
// Anywhere else it plays, then pauses.
panel.makeFirstResponder(nil)
check(controller.handleKey(space()) == nil, "Space is taken for the video")
pump(0.6)
check(player.timeControlStatus != .paused, "Space starts the video")
check(controller.handleKey(space(repeated: true)) == nil, "held Space is swallowed")
pump(0.2)
check(player.timeControlStatus != .paused, "held Space does not toggle again")
if let shot {
  pump(1.0)
  let capture = Process()
  capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
  capture.arguments = ["-x", "-l", String(panel.windowNumber), shot]
  try capture.run(); capture.waitUntilExit()
  check(capture.terminationStatus == 0, "window capture")
}
check(controller.handleKey(space()) == nil, "Space is taken again")
pump(0.4)
check(player.timeControlStatus == .paused, "Space pauses the video")

// The video takes the column, and its tools (the scene strip and the button)
// stay in a row fixed under it. The link is listed behind a tab of its own.
check(!controller.tabBar.isHidden && controller.tabBar.items.map(\.titleLabel.stringValue) == ["1  " + (video as NSString).lastPathComponent, "2  画像・リンク"], "video and link tabs: \(controller.tabBar.items.map(\.titleLabel.stringValue))")
check(controller.tabBar.items[0].selected && !controller.tabBar.items.contains { $0.pending } && controller.unansweredTabs().isEmpty, "one video leaves nothing to ask about")
check(plain.tabBar.isHidden && plain.mediaFooter.isHidden, "no video, no tabs and no tools row")
let strip = controller.videoTimelines[ObjectIdentifier(view)]!
check(!controller.mediaFooter.isHidden && inside(strip, controller.mediaFooter) && inside(strip, content), "scene strip is fixed under the column: \(strip.frame)")
let column = controller.richScroll
// The comment button is in the tools row, level with the open button, not
// down beside the scene strip.
func buttons(_ view: NSView) -> [NSButton] { ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
let commentBtn = strip.commentButton
let wait = Date(timeIntervalSinceNow: 20)
while commentBtn.isHidden && Date() < wait { pump(0.2) }
content.layoutSubtreeIfNeeded()
let toolsRow = controller.mediaToolRows[video]!
check(!commentBtn.isHidden && commentBtn.title.contains("コメント") && commentBtn.superview === toolsRow && !commentBtn.isDescendant(of: strip), "comment button sits in the tools row: \(commentBtn.title)")
let openInRow = buttons(toolsRow).first { $0.title == "別のアプリで開く" }!
check(abs(commentBtn.convert(commentBtn.bounds, to: content).midY - openInRow.convert(openInRow.bounds, to: content).midY) < 4 && commentBtn.convert(commentBtn.bounds, to: content).minY > strip.convert(strip.bounds, to: content).maxY - 1, "it is level with the open button, above the scene strip")
check(abs(commentBtn.convert(commentBtn.bounds, to: content).maxX - toolsRow.convert(toolsRow.bounds, to: content).maxX) < 2, "at the right end of the row: \(commentBtn.frame) in \(toolsRow.frame) views=\(toolsRow.arrangedSubviews.map { $0.frame })")
check(column.documentView!.frame.height <= column.contentView.bounds.height + 1, "the column does not scroll: \(column.documentView!.frame.height) in \(column.contentView.bounds.height)")
// The button in the tools row hands the original file to its own app and stops the panel's player.
func openButton(_ view: NSView) -> SourceOpenButton? { (view as? SourceOpenButton) ?? view.subviews.lazy.compactMap(openButton).first }
var opened: [URL] = []
controller.openLink = { opened.append($0); return true }
guard let openBtn = openButton(content) else { fputs("FAIL: no open button on the video card\n", stderr); exit(1) }
check(openBtn.title == "別のアプリで開く" && inside(openBtn, controller.mediaFooter) && inside(openBtn, content), "open button is in the tools row")
_ = controller.handleKey(space())
pump(0.6)
check(player.timeControlStatus != .paused, "playing before the button")
openBtn.press()
pump(0.3)
check(opened == [URL(fileURLWithPath: video)], "button opens the original file: \(opened)")
check(player.timeControlStatus == .paused, "the panel's player stops when the file opens elsewhere")

// A second video makes tabs: one is shown at a time, and Space goes to it.
let other = video + "#2"
controller.respond(["status": "rich_video", "source": other, "path": video])
pump(0.5)
content.layoutSubtreeIfNeeded()
check(controller.videoViews.count == 2, "second player")
let second = controller.videoViews[1]
let tabs = controller.tabBar
check(tabs.items.count == 3 && tabs.items[0].selected && !tabs.items[1].selected && tabs.items[2].key == MediaTabBar.others, "the second video gets a tab before the links, the first stays shown")
check(tabs.items[1].pending && !tabs.items[0].pending && !tabs.items[2].pending, "the video not opened yet is marked")
check(controller.unansweredTabs().map(\.note) == ["2 " + (other as NSString).lastPathComponent + "（まだ開いていません）"], "it is what an answer would ask about: \(controller.unansweredTabs())")
check(!view.isHiddenOrHasHiddenAncestor && second.isHiddenOrHasHiddenAncestor, "only the first video is shown")
check(inside(tabs, content) && inside(view, column.contentView), "tab bar and video fit without scrolling: \(view.frame)")
tabs.items[1].onSelect?(tabs.items[1].key)
pump(0.5)
content.layoutSubtreeIfNeeded()
check(controller.currentTab == other && view.isHiddenOrHasHiddenAncestor && !second.isHiddenOrHasHiddenAncestor, "a click on the tab shows the second video")
check(controller.players[0].timeControlStatus == .paused, "the video left behind stops")
check(controller.lastVideo === second && !tabs.items[1].pending, "the shown video is the one Space acts on")
check(abs(second.frame.height - second.frame.width * 9 / 16) < 1 && inside(second, column.contentView), "second video keeps 16:9 inside the column: \(second.frame)")
let secondStrip = controller.videoTimelines[ObjectIdentifier(second)]!
check(strip.isHiddenOrHasHiddenAncestor && !secondStrip.isHiddenOrHasHiddenAncestor && inside(secondStrip, controller.mediaFooter), "the tools row follows the tab")
_ = controller.handleKey(space())
pump(0.6)
check(controller.players[1].timeControlStatus != .paused && controller.players[0].timeControlStatus == .paused, "Space plays the shown video: \(controller.players.map { $0.timeControlStatus.rawValue })")
print("VIDEO_PANEL_PASS window=\(content.bounds.width)x\(content.bounds.height) video=\(view.frame.width)x\(view.frame.height) screen=\(screen.width)x\(screen.height)")
controller.close()
exit(0)
