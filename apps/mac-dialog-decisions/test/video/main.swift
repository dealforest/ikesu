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

// The button beside the file name hands the original file to its own app and stops the panel's player.
func openButton(_ view: NSView) -> SourceOpenButton? { (view as? SourceOpenButton) ?? view.subviews.lazy.compactMap(openButton).first }
var opened: [URL] = []
controller.openLink = { opened.append($0); return true }
guard let openBtn = openButton(content) else { fputs("FAIL: no open button on the video card\n", stderr); exit(1) }
check(openBtn.title == "別のアプリで開く" && inside(openBtn, controller.richScroll.contentView), "open button is visible above the video")
_ = controller.handleKey(space())
pump(0.6)
check(player.timeControlStatus != .paused, "playing before the button")
openBtn.press()
pump(0.3)
check(opened == [URL(fileURLWithPath: video)], "button opens the original file: \(opened)")
check(player.timeControlStatus == .paused, "the panel's player stops when the file opens elsewhere")

// With two videos Space goes to the one clicked last.
controller.respond(["status": "rich_video", "source": video + "#2", "path": video])
pump(0.5)
content.layoutSubtreeIfNeeded()
check(controller.videoViews.count == 2, "second player")
let second = controller.videoViews[1]
controller.noteVideo(at: second.convert(NSPoint(x: second.bounds.midX, y: second.bounds.midY), to: nil))
check(controller.lastVideo === second, "a click marks the video")
_ = controller.handleKey(space())
pump(0.6)
check(controller.players[1].timeControlStatus != .paused && controller.players[0].timeControlStatus == .paused, "Space plays the clicked video: \(controller.players.map { $0.timeControlStatus.rawValue }) first=\(String(describing: panel.firstResponder))")
print("VIDEO_PANEL_PASS window=\(content.bounds.width)x\(content.bounds.height) video=\(view.frame.width)x\(view.frame.height) screen=\(screen.width)x\(screen.height)")
controller.close()
exit(0)
