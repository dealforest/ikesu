// AppKit controller for one decision window; DialogHost owns process lifetime.
// New windows appear once without taking focus. Selection requires explicit submit.
// Draft, result, shown and closed events carry the window key.

import AppKit
import AVKit
import WebKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - spec

struct DialogOption: Decodable {
  let id: String
  let label: String
  let description: String?
  let preview: String?
  let preview_unavailable: Bool?
}

struct DialogDetail: Decodable {
  let label: String
  let value: String
  let monospace: Bool?
}
struct ApprovalRange: Decodable { let start: Int; let length: Int }
struct ApprovalField: Decodable { let label: String; let value: String }
struct ApprovalUnit: Decodable {
  let op: String
  let text: String
  let label: String
  let verdict: String
  let rule: String?
  let reason: String?
  let target: String?
}

struct DialogSpec: Decodable {
  let present_in_background: Bool?
  let approval_command: String?
  let permission_explanation: String?
  let permission_command_note: String?
  let permission_warning: String?
  let approval_target_range: ApprovalRange?
  let approval_fields: [ApprovalField]?
  let approval_units: [ApprovalUnit]?
  let approval_units_heading: String?
  let media_sources: [String]?
  let kind: String?
  let window_title: String
  let source: String?        // 🤖 claude
  let location: String?      // プロジェクト › タブ › ペイン
  let machine: String?       // shown only for a saved machine
  let question_label: String?
  let title: String
  let body: String?
  let display_body: String?  // body without the lines naming a listed local file
  let details: [DialogDetail]?
  let options: [DialogOption]
  let multi_select: Bool
  let allow_text: Bool
  let deadline: String?
  let queue_remaining: Int?
  let later_label: String?
  let result_path: String?
  let daemon_pid: Int32?
  let daemon_owner: String?
  let daemon_ownership_path: String?
  let draft: DialogDraft?
  let draft_directory: String?
}

struct DialogAttachment: Codable {
  let path: String
  let name: String
  var object: [String: String] { ["path": path, "name": name] }
}
struct DialogDraft: Decodable { let option_ids: [String]; let text: String; let attachments: [DialogAttachment]? }

// MARK: - output

// Where a new panel is ordered (host.swift decides). `behind` is the lowest
// open panel that no other app's window overlaps; nil brings the new panel to
// the front (every open panel is covered, off screen, or unreadable).
struct PanelPlacement {
  let behind: Int?
  let reason: String
  let openPanels: Int
  let coveredPanels: Int
}

func writeOutput(_ object: [String: Any], resultPath: String? = nil) {
  guard let data = try? JSONSerialization.data(withJSONObject: object),
    var line = String(data: data, encoding: .utf8)
  else { return }
  line += "\n"
  FileHandle.standardOutput.write(line.data(using: .utf8)!)
  if let path = resultPath {
    if let handle = FileHandle(forWritingAtPath: path) {
      handle.seekToEndOfFile()
      handle.write(line.data(using: .utf8)!)
      handle.closeFile()
    } else {
      FileManager.default.createFile(atPath: path, contents: line.data(using: .utf8))
    }
  }
}

// MARK: - look

enum Look {
  static let base: CGFloat = 15
  static let small: CGFloat = 13
  static let title: CGFloat = 19
  static let width: CGFloat = 1080
  static let pad: CGFloat = 22
  static let accent = NSColor.controlAccentColor
}

// A decision with a video gets a wider window and media column, so a 16:9
// video is about `target` points wide. Other decisions keep the usual layout.
enum VideoLook {
  static let target: CGFloat = 900
  static let floor: CGFloat = 320
  static let text: CGFloat = 440     // left column: question and body
  static let gutter: CGFloat = 40    // media column padding and scroller
  static let margin: CGFloat = 40    // kept free around the window
  static let caption: CGFloat = 62   // column insets and the file name above the video
  static let tools: CGFloat = 170    // under the video: the tab bar's share, the tools row and the scene strip
}

func isVideoSource(_ source: String) -> Bool {
  let path = source.hasPrefix("/") ? source : URL(string: source)?.path ?? source
  return ["mp4", "mov", "m4v", "webm", "ogv", "ogg"].contains((path as NSString).pathExtension.lowercased())
}

// Video width for the screen: the target, or what fits beside the text column
// and, once the fixed bottom bar is measured, above it.
func videoWidth(screen: NSSize, regionHeight: CGFloat? = nil) -> CGFloat {
  var width = min(VideoLook.target, screen.width - VideoLook.margin - VideoLook.text - VideoLook.gutter)
  if let regionHeight { width = min(width, ((regionHeight - VideoLook.caption) * 16 / 9).rounded(.down)) }
  return max(VideoLook.floor, width)
}

func isPageSource(_ source: String) -> Bool {
  source.hasPrefix("/") && ["html", "htm"].contains((source as NSString).pathExtension.lowercased())
}

// A local page is laid out as if the column were `PageLook.layout` points
// wide and scaled down to fit, so a document made for a browser window keeps
// its shape. Its box is as tall as the room above the bottom bar allows.
enum PageLook {
  static let layout: CGFloat = 1280
  static let floor: CGFloat = 240
  static let button: CGFloat = 96    // under the page: "open in browser" and what was chosen (about four lines)
}

func pageZoom(width: CGFloat) -> CGFloat { min(1, max(0.4, width / PageLook.layout)) }

func pageHeight(width: CGFloat, regionHeight: CGFloat) -> CGFloat {
  max(PageLook.floor, min((width * 3 / 4).rounded(.down), regionHeight - VideoLook.caption - PageLook.button))
}

// Runs in a page shown in the panel and reports what the reader chose there:
// checked boxes and radios, changed selects and fields, pressed toggles,
// elements marked data-ikesu-selected, and the selected text. A page can say
// it in its own words with ikesuDecision.set("…") (a string or a list);
// ikesuDecision.clear() goes back to reading the page.
let pageSelectionScript = #"""
(function(){
  if(window.ikesuDecision) return;
  var manual=null, touched=[], timer=null, last=null;
  function clean(t,n){return String(t==null?'':t).replace(/\s+/g,' ').trim().slice(0,n||200);}
  function name(el){
    var t=el.getAttribute('data-ikesu-label')||'';
    if(!t&&el.labels&&el.labels.length){
      // The label's own words, without the field's options or value inside it.
      var copy=el.labels[0].cloneNode(true);
      copy.querySelectorAll('select,textarea,input,button').forEach(function(n){n.remove();});
      t=copy.textContent;
    }
    if(!t) t=el.getAttribute('aria-label')||el.getAttribute('title')||'';
    return clean(t);
  }
  function group(el){
    var set=el.closest&&el.closest('fieldset,[data-ikesu-group]');
    if(!set) return '';
    var t=set.getAttribute('data-ikesu-group');
    if(!t){var legend=set.querySelector('legend'); t=legend?legend.innerText:'';}
    return clean(t,80);
  }
  function line(el,value){var g=group(el);return (g?g+'：':'')+value;}
  function inCommentLayer(el){return !!(el&&el.closest&&el.closest('#__ikesu-comment-layer'));}
  function read(){
    var out=[];
    if(manual!==null) out=manual.slice();
    else {
      document.querySelectorAll('input[type=checkbox]:checked,input[type=radio]:checked').forEach(function(el){
        if(inCommentLayer(el)) return;
        var v=name(el)||clean(el.value); if(v) out.push(line(el,v));
      });
      touched.forEach(function(el){
        if(!document.contains(el)||inCommentLayer(el)) return;
        var v=el.tagName==='SELECT'?clean(el.selectedOptions.length?el.selectedOptions[0].innerText:el.value):clean(el.value,500);
        if(!v) return;
        var n=name(el); out.push(line(el,(n?n+'＝':'')+v));
      });
      document.querySelectorAll('[aria-pressed="true"],[data-ikesu-selected]').forEach(function(el){
        if(inCommentLayer(el)) return;
        var v=clean(el.getAttribute('data-ikesu-selected'))||name(el)||clean(el.innerText); if(v) out.push(line(el,v));
      });
    }
    var sel=window.getSelection?window.getSelection():null;
    var anchor=sel&&sel.anchorNode?(sel.anchorNode.nodeType===1?sel.anchorNode:sel.anchorNode.parentElement):null;
    var text=inCommentLayer(anchor)?'':clean(sel,500);
    if(text) out.push('選択した文：「'+text+'」');
    return out.slice(0,40);
  }
  // Whether the page has anything to choose in it (a page that is only read has not).
  function choosable(){
    return manual!==null||!!document.querySelector('input:not([type=hidden]),select,textarea,[aria-pressed],[data-ikesu-selected],[data-ikesu-label]');
  }
  function send(){
    timer=null;
    var out=read(), can=choosable(), key=JSON.stringify([out,can]);
    if(key===last) return; last=key;
    try{window.webkit.messageHandlers.ikesuDecision.postMessage({lines:out,choosable:can});}catch(e){}
  }
  function soon(){if(timer===null) timer=setTimeout(send,60);}
  function touch(event){
    var el=event.target;
    if(inCommentLayer(el)) return;
    if(el&&(el.tagName==='SELECT'||el.tagName==='TEXTAREA'||(el.tagName==='INPUT'&&!/^(checkbox|radio|button|submit|reset|file|password|hidden)$/i.test(el.type)))&&touched.indexOf(el)<0) touched.push(el);
    soon();
  }
  window.ikesuDecision={
    set:function(value){manual=value==null?null:(Array.isArray(value)?value:[value]).map(function(v){return clean(v,500);}).filter(Boolean);soon();},
    clear:function(){manual=null;soon();},
    read:read
  };
  ['change','input'].forEach(function(type){document.addEventListener(type,touch,true);});
  ['click','keyup'].forEach(function(type){document.addEventListener(type,soon,true);});
  document.addEventListener('selectionchange',soon);
  soon();
})();
"""#

func videoWindowWidth(video: CGFloat) -> CGFloat { max(Look.width, VideoLook.text + video + VideoLook.gutter) }

// WebM/OGG play in WebKit. Sound is on; nothing plays until asked.
func webVideoDocument(_ url: URL) -> String {
  "<html><head><meta name=\"viewport\" content=\"width=device-width\"><meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; media-src file:;\"></head><body style=\"margin:0;background:black\"><video controls playsinline preload=\"metadata\" style=\"width:100%;height:100%\" src=\"" + url.absoluteString + "\"></video></body></html>"
}

// Match the guard's field-boundary formatting when comparing the original
// request with its display copy; keep whitespace inside each field intact.
func comparableApprovalDetail(_ text: String) -> String {
  text.replacingOccurrences(of: #"[\t \r\n]*(対象プロジェクト|必要な理由|実施内容|確認済み|戻し方)[:：]"#,
    with: "$1:", options: .regularExpression)
    .replacingOccurrences(of: "\n", with: "")
    .replacingOccurrences(of: "：", with: ":")
}

func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
           color: NSColor = .labelColor, mono: Bool = false, selectable: Bool = true) -> NSTextField {
  let field = NSTextField(wrappingLabelWithString: text)
  field.font = mono
    ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    : NSFont.systemFont(ofSize: size, weight: weight)
  field.textColor = color
  field.isSelectable = selectable
  field.lineBreakMode = .byWordWrapping
  field.translatesAutoresizingMaskIntoConstraints = false
  field.setContentCompressionResistancePriority(.required, for: .vertical)
  return field
}

// Accept the first click: the panel is usually not key when the user reaches
// for it, and AppKit otherwise swallows that click to activate the window.
final class FirstClickButton: NSButton {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var needsPanelToBecomeKey: Bool { true }
}

final class FirstClickImageView: NSImageView {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var needsPanelToBecomeKey: Bool { true }
}

final class FirstClickTextView: NSTextView {
  var imagePasteboard: NSPasteboard = .general
  var onAttachments: ((NSPasteboard) -> Bool)?
  override func paste(_ sender: Any?) {
    if onAttachments?(imagePasteboard) == true { return }; super.paste(sender)
  }
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    if sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) || sender.draggingPasteboard.availableType(from: [.png, .tiff]) != nil { return .copy }; return super.draggingEntered(sender)
  }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    if onAttachments?(sender.draggingPasteboard) == true { return true }; return super.performDragOperation(sender)
  }
  var onCommandReturn: (() -> Void)?
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func keyDown(with event: NSEvent) {
    if event.modifierFlags.contains(.command),
      event.keyCode == 36 || event.keyCode == 76
    {
      onCommandReturn?()
      return
    }
    super.keyDown(with: event)
  }
}

// A non-activating panel becomes key (without activating the process) when
// the clicked view asks for it, so every view in the panel does: after any
// click inside, Esc / ⌘↩ / ⌘1… reach the panel.
//
// Showing a panel does not activate the process. Explicit window selection
// (click, Dock, app switcher or Mission Control) may activate it for input.
final class KeyPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
  private static func enclosingPlayerView(for view: NSView?) -> AVPlayerView? {
    var cur = view
    while let v = cur {
      if let player = v as? AVPlayerView { return player }
      cur = v.superview
    }
    return nil
  }
  override func sendEvent(_ event: NSEvent) {
    // Intercept scrollWheel over AVPlayerView before AVKit's private subviews
    // can consume it to scrub video playback instead of scrolling the media column.
    if event.type == .scrollWheel,
      let hit = contentView?.hitTest(event.locationInWindow),
      let playerView = Self.enclosingPlayerView(for: hit),
      let scroll = playerView.enclosingScrollView
    {
      scroll.scrollWheel(with: event)
      return
    }
    // A click outside the text being typed ends the typing: the field gives up
    // the keyboard, so Space and the arrows go back to the video.
    if event.type == .leftMouseDown, let typing = firstResponder as? NSTextView, typing.isEditable {
      let hit = contentView?.hitTest(event.locationInWindow)
      if hit == nil || !hit!.isDescendant(of: typing.enclosingScrollView ?? typing) { makeFirstResponder(nil) }
    }
    if event.type == .leftMouseDown {
      (delegate as? DialogController)?.noteVideo(at: event.locationInWindow)
      (delegate as? DecisionInboxWindow)?.selectedController?.noteVideo(at: event.locationInWindow)
    }
    if event.type == .leftMouseDown,
      NSWorkspace.shared.frontmostApplication?.processIdentifier
        != ProcessInfo.processInfo.processIdentifier
    {
      NSApp.activate(ignoringOtherApps: true)
      makeKey()
    }
    super.sendEvent(event)
  }
  override func cancelOperation(_ sender: Any?) {
    (delegate as? DialogController)?.later()
  }
}

final class KeyRootView: NSView {
  override var needsPanelToBecomeKey: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class FlippedView: NSView {
  override var needsPanelToBecomeKey: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var isFlipped: Bool { true }
}

// One option: number, label, description and preview in a clickable card.
final class OptionCard: NSView {
  let option: DialogOption
  let index: Int
  let multi: Bool
  var checked = false { didSet { refresh() } }
  var onClick: ((OptionCard) -> Void)?
  private var hovering = false { didSet { refresh() } }
  private var descriptionField: RichTextLabel?
  private let mark = NSTextField(labelWithString: "")
  private let box = FirstClickImageView()

  init(option: DialogOption, index: Int, multi: Bool) {
    self.option = option
    self.index = index
    self.multi = multi
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.borderWidth = 1

    mark.font = NSFont.systemFont(ofSize: Look.base + 1, weight: .semibold)
    mark.translatesAutoresizingMaskIntoConstraints = false
    mark.alignment = .center

    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 4
    stack.translatesAutoresizingMaskIntoConstraints = false
    let shortcut = index < 9 ? "  ⌘\(index + 1)" : ""
    let title = label(option.label + shortcut, size: Look.base + 1, weight: .semibold, selectable: false)
    stack.addArrangedSubview(title)
    if let d = option.description, !d.isEmpty {
      let field = richLabel(d, size: Look.small + 1, color: .secondaryLabelColor, selectable: false)
      descriptionField = field
      stack.addArrangedSubview(field)
    }
    if let p = option.preview, !p.isEmpty {
      let box = previewScroll(p)
      stack.addArrangedSubview(box)
      box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    } else if option.preview_unavailable == true {
      stack.addArrangedSubview(label("プレビューあり（エージェントの画面で確認）", size: Look.small, color: .tertiaryLabelColor, selectable: false))
    }
    addSubview(mark)
    addSubview(stack)
    box.translatesAutoresizingMaskIntoConstraints = false
    addSubview(box)
    NSLayoutConstraint.activate([
      box.centerXAnchor.constraint(equalTo: mark.centerXAnchor),
      box.topAnchor.constraint(equalTo: topAnchor, constant: 10),
      mark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      mark.topAnchor.constraint(equalTo: topAnchor, constant: 11),
      mark.widthAnchor.constraint(equalToConstant: 34),
      stack.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 11),
      stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -11),
    ])
    // Prefer the content height; shorter cards leave their extra space below.
    let snugBottom = stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -11)
    snugBottom.priority = .defaultLow
    snugBottom.isActive = true
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    toolTip = multi
      ? "クリックで選ぶ／外す（⌘\(index + 1)）"
      : "クリックで選ぶ（⌘\(index + 1)）。送るのは右下の「回答する」"
    refresh()
  }

  required init?(coder: NSCoder) { fatalError() }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var needsPanelToBecomeKey: Bool { true }
  override func mouseEntered(with event: NSEvent) { hovering = true }
  override func mouseExited(with event: NSEvent) { hovering = false }
  override func mouseDown(with event: NSEvent) { layer?.opacity = 0.75 }
  override func mouseUp(with event: NSEvent) {
    layer?.opacity = 1
    // AppKit bubbles the field editor's mouse-up to the card after opening a
    // link. Test the actual glyph under that event, leaving other card clicks intact.
    if let editor = descriptionField,
      let manager = editor.layoutManager, let container = editor.textContainer, let storage = editor.textStorage {
      let local = editor.convert(event.locationInWindow, from: nil)
      let textPoint = NSPoint(x: local.x - editor.textContainerOrigin.x, y: local.y - editor.textContainerOrigin.y)
      let glyph = manager.glyphIndex(for: textPoint, in: container)
      if editor.bounds.contains(local), glyph < manager.numberOfGlyphs,
        manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(textPoint) {
        let character = manager.characterIndexForGlyph(at: glyph)
        if character < storage.length, storage.attribute(.link, at: character, effectiveRange: nil) != nil { return }
      }
    }
    if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?(self) }
  }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

  private func refresh() {
    // Checkbox for multi-choice, radio button for one-choice. A click only
    // selects; nothing is sent until 回答する / ⌘↩.
    mark.stringValue = ""
    let name = multi
      ? (checked ? "checkmark.square.fill" : "square")
      : (checked ? "largecircle.fill.circle" : "circle")
    let config = NSImage.SymbolConfiguration(pointSize: Look.base + 5, weight: .regular)
    box.image = NSImage(systemSymbolName: name, accessibilityDescription: checked ? "選択中" : "未選択")?
      .withSymbolConfiguration(config)
    box.contentTintColor = checked ? Look.accent : .secondaryLabelColor
    let active = checked || hovering
    mark.textColor = active ? Look.accent : .secondaryLabelColor
    // Layer colors are plain CGColors: resolve the dynamic system colors in
    // this view's own appearance (light or dark), and again whenever it
    // changes — otherwise the cards keep whichever look was current at
    // creation and become unreadable in the other mode.
    effectiveAppearance.performAsCurrentDrawingAppearance {
      layer?.borderColor = (checked ? Look.accent : (hovering ? Look.accent.withAlphaComponent(0.6) : NSColor.separatorColor)).cgColor
      layer?.backgroundColor = (active ? Look.accent.withAlphaComponent(checked ? 0.18 : 0.08) : NSColor.controlBackgroundColor).cgColor
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refresh()
  }
}

// MARK: - controller

final class DialogController: NSObject, NSWindowDelegate {
  let spec: DialogSpec
  let specPath: String
  var panel: KeyPanel!
  var rootView: NSView!
  var preferredContentSize = NSSize(width: Look.width, height: Look.width * 0.65)
  var embeddedInHost = false
  weak var hostWindow: NSWindow?
  var activeWindow: NSWindow? { hostWindow ?? panel }
  var onFrontRequest: ((DialogController) -> Void)?
  var onDraftChange: ((DialogController) -> Void)?
  var cards: [OptionCard] = []
  var textView: FirstClickTextView?
  var submitButton: FirstClickButton!
  var attachments: [DialogAttachment] = []
  var attachmentLoading = 0
  let attachmentRow = NSStackView()
  let richStack = NSStackView()
  let richScroll = NSScrollView()
  var mediaCards: [String: NSStackView] = [:]
  var openLink: (URL) -> Bool = { NSWorkspace.shared.open($0) }
  var players: [AVPlayer] = []
  var webVideos: [WKWebView] = []
  var videoDocuments: [URL] = []
  var videoViews: [NSView] = []
  var videoTimelines: [ObjectIdentifier: VideoSceneTimelineView] = [:]
  var videoOrder: [String] = []
  var videoComments: [String: [VideoSceneComment]] = [:]
  var videoCommentPopoverOpen = false
  var sceneProcesses: [Process] = []
  weak var lastVideo: NSView?
  var hasVideo: Bool { (spec.media_sources ?? []).contains(where: isVideoSource) }
  var hasPage: Bool { (spec.media_sources ?? []).contains(where: isPageSource) }
  var pageViews: [WKWebView] = []
  var pageBox: CGFloat = 0
  let pageGuard = PageNavigation()
  var pageChoices: [String: [String]] = [:]   // by page source, what was chosen in it
  var pageComments: [String: [DialogPageComment]] = [:] // Figma-style pinned comments per page
  var pageOrder: [String] = []
  var pageChoiceLabels: [String: NSTextField] = [:]
  var pageCommentButtons: [String: PageCommentModeButton] = [:]
  var pageHandlers: [PageSelection] = []
  var pageCommentHandlers: [PageCommentHandler] = []
  var pageCommentBubbleOpen = false
  var mediaWidth: NSLayoutConstraint?
  var richWarningShown = false
  // The media column: tabs on top when there are two or more things to look
  // at, the one shown filling the column, and its tools fixed underneath.
  let mediaPane = NSStackView()
  let tabBar = MediaTabBar()
  let mediaFooter = NSStackView()
  let mediaFooterRule = NSBox()
  var richTop: NSLayoutConstraint?
  weak var richHint: NSView?
  var fillSources: [String] = []            // videos and pages: each fills the column
  var otherSources: [String] = []           // images and links: listed together
  var mediaCaptions: [String: NSView] = [:]
  var mediaFooters: [String: NSStackView] = [:]
  var mediaToolRows: [String: NSStackView] = [:]
  var mediaFits: [String: MediaFit] = [:]
  var tabSeen: Set<String> = []
  var currentTab: String?
  var pageChoosable: [String: Bool] = [:]
  var layingOutMedia = false
  // The left column (question and body) can be folded away so the media
  // column takes the whole width; the answer bar stays.
  var bodyScroll: NSScrollView?
  var bodyHidden = false
  var bodyJoin: NSLayoutConstraint?          // body's right edge meets the media column
  var bodyFolded: [NSLayoutConstraint] = []  // media column from the left edge; body keeps its width
  var confirming = false
  // Asks before an answer goes out with something left unseen or unanswered:
  // what is left, and a reply of true to send anyway.
  lazy var confirmUnanswered: ([String], @escaping (Bool) -> Void) -> Void = { [weak self] left, reply in
    guard let self, let window = self.activeWindow else { reply(true); return }
    Self.unansweredAlert(left).beginSheetModal(for: window) { reply($0 == .alertFirstButtonReturn) }
  }
  // Return sends as it is (the answer was already asked for once); Esc goes
  // back to what is left.
  static func unansweredAlert(_ left: [String]) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = "まだ確認していないものがあります"
    alert.informativeText = left.map { "・" + $0 }.joined(separator: "\n") + "\n\nこのまま回答しますか。"
    alert.addButton(withTitle: "このまま回答する  ↩")
    alert.addButton(withTitle: "戻って確認する  esc").keyEquivalent = "\u{1b}"
    return alert
  }
  let imageWork = OperationQueue()
  var answerPending = false
  let statusLabel = NSTextField(wrappingLabelWithString: "")
  var infoLabel: NSTextField!
  var onClose: ((DialogController) -> Void)?
  var onEmit: (([String: Any]) -> Void)?
  var closed = false
  var key: String { URL(fileURLWithPath: specPath).lastPathComponent }

  init(spec: DialogSpec, specPath: String) {
    self.spec = spec
    self.specPath = specPath
  }

  func checkedIds() -> [String] { cards.filter { $0.checked }.map { $0.option.id } }
  func currentText() -> String {
    (textView?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // What was chosen inside the pages, as lines to send with the answer.
  func pageChoiceText() -> String {
    let chosen = pageOrder.filter { !(pageChoices[$0] ?? []).isEmpty }
    return chosen.map { source in
      let head = chosen.count > 1 || pageOrder.count > 1 ? "【ページで選んだ内容：\((source as NSString).lastPathComponent)】" : "【ページで選んだ内容】"
      return ([head] + (pageChoices[source] ?? []).map { "・" + $0 }).joined(separator: "\n")
    }.joined(separator: "\n\n")
  }
  func pageCommentText() -> String {
    let all = pageOrder.flatMap { pageComments[$0] ?? [] }
    return DialogPageCommentFormatter.format(comments: all)
  }
  func videoCommentText() -> String {
    let all = videoOrder.flatMap { videoComments[$0] ?? [] }
    return VideoSceneCommentFormatter.format(comments: all)
  }
  func answerText() -> String {
    [currentText(), pageCommentText(), videoCommentText(), pageChoiceText()].filter { !$0.isEmpty }.joined(separator: "\n\n")
  }
  func receiveVideoComments(_ source: String, _ items: [VideoSceneComment]) {
    guard !closed, !answerPending else { return }
    videoComments[source] = items
    refreshSubmit()
  }
  func receivePageChoices(_ source: String, _ lines: [String]) {
    guard !closed, !answerPending else { return }
    pageChoices[source] = lines
    refreshPageStatusLabel(source)
    refreshSubmit()
  }
  func receivePageCommentMessage(_ source: String, _ message: [String: Any]) {
    guard !closed, !answerPending else { return }
    let event = message["event"] as? String ?? ""
    if event == "bubble" {
      pageCommentBubbleOpen = (message["open"] as? Bool) ?? false
      return
    }
    if event == "quote", let text = message["text"] as? String {
      appendQuoteToInput(text)
      return
    }
    if event == "comments", let rawItems = message["items"] as? [[String: Any]] {
      let pageName = source.hasPrefix("/") ? (source as NSString).lastPathComponent : source
      let parsed: [DialogPageComment] = rawItems.compactMap { item in
        let comment = (item["comment"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !comment.isEmpty else { return nil }
        return DialogPageComment(
          id: item["id"] as? String ?? UUID().uuidString,
          pageName: pageName,
          quote: item["quote"] as? String ?? "",
          heading: item["heading"] as? String,
          selector: item["selector"] as? String,
          pageX: item["pageX"] as? Double,
          pageY: item["pageY"] as? Double,
          comment: comment
        )
      }
      pageComments[source] = parsed
      if let btn = pageCommentButtons[source] {
        btn.updateCount(parsed.count)
      }
      refreshPageStatusLabel(source)
      refreshSubmit()
    }
  }
  func appendQuoteToInput(_ quote: String) {
    let trimmed = quote.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let tv = textView else { return }
    let quoted = trimmed.components(separatedBy: .newlines).map { "> \($0)" }.joined(separator: "\n")
    let current = tv.string
    tv.string = current.isEmpty ? quoted + "\n" : current + (current.hasSuffix("\n") ? "" : "\n") + quoted + "\n"
    if !spec.multi_select { for card in cards { card.checked = false } }
    activeWindow?.makeFirstResponder(tv)
    refreshSubmit()
    saveDraft()
  }
  // One line in the page's toolbar; the whole of it is in the tooltip.
  func refreshPageStatusLabel(_ source: String) {
    defer { refreshTabs() }
    guard let field = pageChoiceLabels[source] else { return }
    let comments = pageComments[source] ?? []
    let choices = pageChoices[source] ?? []
    var sections: [String] = []
    if !comments.isEmpty {
      sections.append("ピン留めコメント \(comments.count) 件")
    }
    if !choices.isEmpty {
      sections.append("回答と一緒に送る内容：" + choices.joined(separator: " ／ "))
    }
    if sections.isEmpty {
      field.stringValue = "文字を選ぶと引用・コメント、「💬 コメント」でページにピン留めできます。"
      field.textColor = .secondaryLabelColor
      field.toolTip = nil
    } else {
      field.stringValue = sections.joined(separator: "　")
      field.textColor = .labelColor
      field.toolTip = (comments.isEmpty ? [] : ["ピン留めコメント \(comments.count) 件（送信時にまとめて送ります）"]
        + (choices.isEmpty ? [] : ["回答と一緒に送る内容："] + choices.map { "・" + $0 })).joined(separator: "\n")
    }
  }

  func emit(_ object: [String: Any]) {
    var event = object
    event["key"] = key
    if let onEmit {
      onEmit(event)
      return
    }
    writeOutput(event, resultPath: spec.result_path)
  }

  func saveDraft() {
    emit(["event": "draft", "draft": ["option_ids": checkedIds(), "text": textView?.string ?? "", "attachments": attachments.map { $0.object }]])
    onDraftChange?(self)
  }

  func close() {
    if closed { return }
    closed = true
    imageWork.cancelAllOperations()
    for proc in sceneProcesses where proc.isRunning { proc.terminate() }
    sceneProcesses.removeAll()
    for player in players { player.pause(); player.replaceCurrentItem(with: nil) }
    for video in webVideos + pageViews { video.stopLoading(); video.loadHTMLString("", baseURL: nil) }
    for document in videoDocuments { try? FileManager.default.removeItem(at: document) }
    saveDraft()
    if !embeddedInHost {
      panel.orderOut(nil)
      panel.close()
    }
    emit(["event": "closed"])
    onClose?(self)
  }

  func answer(ids: [String]) {
    guard !answerPending, !closed, attachmentLoading == 0 else { return }
    answerPending = true
    statusLabel.stringValue = "回答を送信中…"
    refreshSubmit()
    onDraftChange?(self)
    emit(["result": "answer", "option_ids": ids, "text": answerText(), "attachments": attachments.map { $0.object }])
  }

  @objc func submit() {
    let ids = checkedIds()
    let text = answerText()
    if ids.isEmpty && text.isEmpty && attachments.isEmpty {
      statusLabel.stringValue = "選択肢を選ぶか、回答を入力してください。"
      return
    }
    let left = unansweredTabs()
    if left.isEmpty || answerPending || confirming { answer(ids: ids); return }
    confirming = true
    confirmUnanswered(left.map { $0.note }) { [weak self] send in
      guard let self, !self.closed else { return }
      self.confirming = false
      if send { self.answer(ids: self.checkedIds()) } else { self.selectTab(left[0].key) }
    }
  }

  // MARK: media tabs

  var tabKeys: [String] { fillSources.isEmpty ? [] : fillSources + (otherSources.isEmpty ? [] : [MediaTabBar.others]) }

  func tabName(_ key: String) -> String {
    if key == MediaTabBar.others { return "画像・リンク" }
    var name = key.hasPrefix("/") ? (key as NSString).lastPathComponent : key
    if name.count > 28 { name = String(name.prefix(13)) + "…" + String(name.suffix(13)) }
    return name
  }

  // Why a tab still wants a look: never opened, or a page with something to
  // choose in it and neither a choice nor a comment.
  func tabNote(_ key: String) -> String? {
    if key == MediaTabBar.others { return nil }   // links and images are for reference
    if !tabSeen.contains(key) { return "（まだ開いていません）" }
    if isPageSource(key), pageChoosable[key] == true, (pageChoices[key] ?? []).isEmpty, (pageComments[key] ?? []).isEmpty {
      return "（ページの中で何も選んでいません）"
    }
    return nil
  }

  func unansweredTabs() -> [(key: String, note: String)] {
    let keys = tabKeys
    guard fillSources.count > 1 else { return [] }
    return keys.enumerated().compactMap { index, key in
      tabNote(key).map { (key, "\(index + 1) \(tabName(key))\($0)") }
    }
  }

  // Shows one tab (nil keeps the current one) and brings the bar, the cards
  // and the footer tools in line with it.
  func selectTab(_ key: String?) {
    let keys = tabKeys
    guard !keys.isEmpty else { refreshTabs(); return }
    let previous = currentTab
    if let key, keys.contains(key) { currentTab = key }
    if currentTab == nil || !keys.contains(currentTab!) { currentTab = keys[0] }
    let current = currentTab!
    tabSeen.insert(current)
    if previous != nil && previous != current { pauseVideos() }
    if let fit = mediaFits[current], let video = videoViews.first(where: { $0.isDescendant(of: fit.view) }) { lastVideo = video }
    refreshTabs()
  }

  // Folds the body away, or brings it back. The window keeps its size.
  @objc func toggleBody() {
    guard !fillSources.isEmpty, let scroll = bodyScroll, let join = bodyJoin, let root = rootView else { return }
    bodyHidden.toggle()
    if bodyHidden {
      let keep = scroll.widthAnchor.constraint(equalToConstant: scroll.frame.width)
      bodyFolded = [keep, mediaPane.leadingAnchor.constraint(equalTo: root.leadingAnchor)]
      NSLayoutConstraint.deactivate([join] + [mediaWidth].compactMap { $0 })
      scroll.isHidden = true
      NSLayoutConstraint.activate(bodyFolded)
    } else {
      NSLayoutConstraint.deactivate(bodyFolded)
      bodyFolded = []
      scroll.isHidden = false
      NSLayoutConstraint.activate([join] + [mediaWidth].compactMap { $0 })
    }
    tabBar.showFold(bodyHidden: bodyHidden)
    root.layoutSubtreeIfNeeded()
    layoutMedia()
  }

  func stepTab(_ delta: Int) {
    let keys = tabKeys
    guard keys.count > 1, let at = keys.firstIndex(of: currentTab ?? "") else { return }
    selectTab(keys[(at + delta + keys.count) % keys.count])
  }

  func refreshTabs() {
    let keys = tabKeys
    let filling = !keys.isEmpty
    let tabbed = keys.count > 1
    let current = currentTab ?? keys.first
    for (source, card) in mediaCards {
      let mine = fillSources.contains(source) ? source == current : current == MediaTabBar.others
      card.isHidden = filling && !mine
      mediaCaptions[source]?.isHidden = fillSources.contains(source)   // the tab carries the name
    }
    richHint?.isHidden = filling && current != MediaTabBar.others
    for (source, footer) in mediaFooters { footer.isHidden = source != current }
    let tools = filling && current != MediaTabBar.others
    mediaFooter.isHidden = !tools
    mediaFooterRule.isHidden = !tools
    tabBar.isHidden = !filling
    richTop?.constant = filling ? 10 : 18
    if filling {
      tabBar.show(keys.enumerated().map { index, key in
        MediaTabBar.Tab(key: key, title: tabbed ? "\(index + 1)  \(tabName(key))" : tabName(key), selected: key == current, pending: fillSources.count > 1 && tabNote(key) != nil,
          toolTip: (key.hasPrefix("/") ? key : tabName(key)) + (tabNote(key) ?? ""))
      })
    }
    layoutMedia()
  }

  // The shown video or page takes the room the column has under the tabs and
  // above the tools; a page is laid out again for the column's width.
  func layoutMedia() {
    guard !layingOutMedia, let current = currentTab, let fit = mediaFits[current], let root = rootView,
      let document = richScroll.documentView, richScroll.frame.height > 1 else { return }
    layingOutMedia = true
    defer { layingOutMedia = false }
    root.layoutSubtreeIfNeeded()
    if let web = fit.view as? WKWebView {
      let zoom = pageZoom(width: richScroll.frame.width - 24)
      if web.pageZoom != zoom { web.pageZoom = zoom }
    }
    let top = fit.view.convert(fit.view.bounds, to: document).minY
    let room = max(fit.floor, (richScroll.contentView.bounds.height - top - 14).rounded(.down))
    if abs(fit.height.constant - room) >= 0.5 {
      fit.height.constant = room
      root.layoutSubtreeIfNeeded()
    }
  }

  @objc func mediaColumnResized(_ note: Notification) {
    DispatchQueue.main.async { [weak self] in self?.layoutMedia() }
  }

  @objc func later() { emit(["result": "later"]); close() }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    later()
    return false
  }

  func cardClicked(_ card: OptionCard) {
    // Selecting never sends: a panel that appears under the pointer while the
    // user is busy elsewhere must not turn a stray click into an answer.
    if spec.multi_select {
      card.checked.toggle()
    } else {
      // Clicking the chosen option again clears it, so a text-only answer
      // stays possible after a choice.
      let clear = card.checked
      for other in cards { other.checked = !clear && other === card }
    }
    refreshSubmit()
    saveDraft()
  }

  func refreshSubmit() {
    let ready = !checkedIds().isEmpty || !answerText().isEmpty || !attachments.isEmpty
    submitButton.isEnabled = ready && !answerPending && attachmentLoading == 0
  }

  func handleKey(_ event: NSEvent) -> NSEvent? {
    guard let window = activeWindow, event.window === window else { return event }
    let cmd = event.modifierFlags.contains(.command)
    // While an inline Figma-style comment bubble or video scene comment popover is open,
    // let Esc cancel the bubble and ⌘↩ save the comment instead of closing/submitting the dialog.
    if (pageCommentBubbleOpen || videoCommentPopoverOpen) && (event.keyCode == 53 || (cmd && (event.keyCode == 36 || event.keyCode == 76))) {
      return event
    }
    if event.keyCode == 53 {                                        // Esc
      // While text is being typed, Esc ends the typing and the window stays:
      // an unfinished conversion is left to the input method to cancel,
      // otherwise the field gives up the keyboard. What was typed is kept.
      if let typing = window.firstResponder as? NSTextView, typing.isEditable {
        if typing.hasMarkedText() { return event }
        window.makeFirstResponder(nil); return nil
      }
      later(); return nil
    }
    if cmd && (event.keyCode == 36 || event.keyCode == 76) {        // ⌘↩
      submit(); return nil
    }
    if cmd, let ch = event.charactersIgnoringModifiers, let n = Int(ch), n >= 1, n <= cards.count {
      cardClicked(cards[n - 1]); return nil
    }
    if cmd, !fillSources.isEmpty, event.modifierFlags.intersection([.shift, .control, .option]) == [.shift], event.keyCode == 11 {   // ⌘⇧B
      toggleBody(); return nil
    }
    if cmd, tabKeys.count > 1, event.modifierFlags.intersection([.shift, .control, .option]) == [.shift],
      event.keyCode == 30 || event.keyCode == 33 {                   // ⌘⇧] ⌘⇧[
      stepTab(event.keyCode == 30 ? 1 : -1); return nil
    }
    // Space plays or pauses the video, unless it belongs to what has the
    // keyboard: text being typed, or a focused button.
    if event.keyCode == 49, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
      !videoViews.isEmpty, !spaceBelongsToFocus() {
      if !event.isARepeat { toggleVideo() }
      return nil
    }
    // Left/Right arrows step across extracted scene thumbnails for the active video,
    // unless the user is typing in an editable text view.
    if (event.keyCode == 123 || event.keyCode == 124),
      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
      !videoViews.isEmpty, !arrowBelongsToTextFocus() {
      if stepVideoScene(event.keyCode == 123 ? -1 : 1) { return nil }
    }
    // The dialog has no menu bar, and ⌘V / ⌘C / ⌘X / ⌘A / ⌘Z reach a text
    // field only through the Edit menu's key equivalents. Send the same
    // standard edit actions to the focused field directly.
    if cmd, let action = editAction(event) {
      if NSApp.sendAction(action, to: window.firstResponder, from: window) { return nil }
    }
    return event
  }

  func spaceBelongsToFocus() -> Bool {
    guard let focus = activeWindow?.firstResponder as? NSView else { return false }
    // AVKit's own controls take the keyboard after a click on them.
    if videoViews.contains(where: { focus.isDescendant(of: $0) }) { return false }
    if let text = focus as? NSTextView { return text.isEditable }
    return focus is NSControl
  }

  func arrowBelongsToTextFocus() -> Bool {
    guard let focus = activeWindow?.firstResponder as? NSView else { return false }
    if let text = focus as? NSTextView { return text.isEditable }
    return false
  }

  func pauseVideos() {
    for player in players { player.pause() }
    for web in webVideos { web.evaluateJavaScript("(function(){var v=document.querySelector('video');if(v)v.pause()})()", completionHandler: nil) }
  }

  // The video last clicked or toggled; the first one until then.
  func noteVideo(at point: NSPoint) {
    if let video = videoViews.first(where: { $0.convert($0.bounds, to: nil).contains(point) }) {
      lastVideo = video
      return
    }
    for video in videoViews {
      if let timeline = videoTimelines[ObjectIdentifier(video)],
         timeline.convert(timeline.bounds, to: nil).contains(point) {
        lastVideo = video
        return
      }
    }
  }

  func seekVideo(_ video: NSView, to seconds: Double) {
    lastVideo = video
    if let player = (video as? AVPlayerView)?.player {
      let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
      player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    } else if let web = video as? WKWebView {
      web.evaluateJavaScript("(function(){var v=document.querySelector('video');if(v)v.currentTime=\(max(0, seconds))})()", completionHandler: nil)
    }
  }

  @discardableResult
  func stepVideoScene(_ delta: Int) -> Bool {
    guard let video = lastVideo ?? videoViews.first,
          let timeline = videoTimelines[ObjectIdentifier(video)] else { return false }
    lastVideo = video
    return timeline.step(delta)
  }

  func toggleVideo() {
    guard let video = lastVideo ?? videoViews.first else { return }
    lastVideo = video
    if let player = (video as? AVPlayerView)?.player {
      if player.timeControlStatus == .paused {
        if let item = player.currentItem, item.duration.isNumeric, item.currentTime() >= item.duration { player.seek(to: .zero) }
        player.play()
      } else { player.pause() }
    } else if let web = video as? WKWebView {
      web.evaluateJavaScript("(function(){var v=document.querySelector('video');if(!v)return;if(v.paused){if(v.ended)v.currentTime=0;v.play()}else{v.pause()}})()", completionHandler: nil)
    }
  }

  func editAction(_ event: NSEvent) -> Selector? {
    let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
    switch (event.charactersIgnoringModifiers?.lowercased(), mods) {
    case ("v", [.command]): return #selector(NSText.paste(_:))
    case ("c", [.command]): return #selector(NSText.copy(_:))
    case ("x", [.command]): return #selector(NSText.cut(_:))
    case ("a", [.command]): return #selector(NSText.selectAll(_:))
    case ("z", [.command]): return Selector(("undo:"))
    case ("z", [.command, .shift]): return Selector(("redo:"))
    default: return nil
    }
  }

  // One line of a multi-line command: number, label, joiner, text. Lines the
  // guard will ask about (or block) get a red bar, a red tint and the reason.
  func unitRow(_ unit: ApprovalUnit, number: Int) -> NSView {
    let flagged = unit.verdict == "ask" || unit.verdict == "block"
    let numberWidth: CGFloat = 28, tagWidth: CGFloat = 76, opWidth: CGFloat = 30
    let ink: NSColor = flagged ? .systemRed : .secondaryLabelColor
    let weight: NSFont.Weight = flagged ? .bold : .regular

    let line = NSStackView()
    line.orientation = .horizontal
    line.alignment = .firstBaseline
    line.spacing = 6
    line.translatesAutoresizingMaskIntoConstraints = false
    let num = label(String(number), size: Look.base, weight: weight, color: ink, selectable: false)
    num.widthAnchor.constraint(equalToConstant: numberWidth).isActive = true
    let tag = label(unit.label, size: Look.small, weight: flagged ? .bold : .semibold, color: ink, selectable: false)
    tag.widthAnchor.constraint(equalToConstant: tagWidth).isActive = true
    let joiner = unit.op == "\n" ? "⏎" : unit.op
    let op = label(joiner, size: Look.base, color: .secondaryLabelColor, mono: true, selectable: false)
    op.widthAnchor.constraint(equalToConstant: opWidth).isActive = true
    let body = label(unit.text, size: Look.base, color: flagged ? .labelColor : .secondaryLabelColor, mono: true)
    body.setContentHuggingPriority(.defaultLow, for: .horizontal)
    body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    if !flagged {
      body.maximumNumberOfLines = 1
      body.lineBreakMode = .byTruncatingTail
    }
    for v in [num, tag, op, body] { line.addArrangedSubview(v) }
    if !flagged {
      let note = label(unit.verdict == "unjudged" ? "未判定" : "確認なし", size: Look.small, color: .tertiaryLabelColor, selectable: false)
      note.setContentHuggingPriority(.required, for: .horizontal)
      note.setContentCompressionResistancePriority(.required, for: .horizontal)
      line.addArrangedSubview(note)
    }

    let column = NSStackView()
    column.orientation = .vertical
    column.alignment = .leading
    column.spacing = 3
    column.translatesAutoresizingMaskIntoConstraints = false
    column.addArrangedSubview(line)
    line.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
    if flagged {
      var notes: [String] = []
      if let target = unit.target, !target.isEmpty { notes.append("中で: " + target) }
      let reason = unit.reason ?? "", rule = unit.rule ?? ""
      if !reason.isEmpty || !rule.isEmpty {
        notes.append("理由: " + reason + (!reason.isEmpty && !rule.isEmpty ? " ／ " : "") + (rule.isEmpty ? "" : "規則 " + rule))
      }
      for text in notes {
        let detail = label(text, size: Look.small, color: .systemRed)
        let indent = NSView()
        indent.translatesAutoresizingMaskIntoConstraints = false
        let row = NSStackView(views: [indent, detail])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 0
        indent.widthAnchor.constraint(equalToConstant: numberWidth + tagWidth + 12).isActive = true
        column.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
      }
    }

    let box = NSView()
    box.translatesAutoresizingMaskIntoConstraints = false
    box.wantsLayer = true
    box.addSubview(column)
    let barWidth: CGFloat = 4
    NSLayoutConstraint.activate([
      column.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10 + barWidth),
      column.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
      column.topAnchor.constraint(equalTo: box.topAnchor, constant: 5),
      column.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -5),
    ])
    if flagged {
      let bar = NSView()
      bar.translatesAutoresizingMaskIntoConstraints = false
      bar.wantsLayer = true
      bar.layer?.backgroundColor = NSColor.systemRed.cgColor
      box.addSubview(bar)
      NSLayoutConstraint.activate([
        bar.leadingAnchor.constraint(equalTo: box.leadingAnchor),
        bar.topAnchor.constraint(equalTo: box.topAnchor),
        bar.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        bar.widthAnchor.constraint(equalToConstant: barWidth),
      ])
      box.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.10).cgColor
    }
    return box
  }

  func build() {
    let content = FlippedView()
    content.translatesAutoresizingMaskIntoConstraints = false

    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Look.pad),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Look.pad),
      stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
      stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
    ])
    func full(_ v: NSView) {
      stack.addArrangedSubview(v)
      v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    if let loc = spec.location, !loc.isEmpty {
      full(label(loc, size: Look.base, weight: .semibold, color: Look.accent))
    }
    // A command approval's request reason goes on the second line, labelled
    // and in blue, so it reads as the AI's reason (2026-11-09).
    let requestReason: String? = {
      guard spec.kind == "command_guard", spec.approval_fields == nil, let body = spec.body?.trimmingCharacters(in: .whitespacesAndNewlines), !body.isEmpty,
        !body.hasPrefix("ブロック理由："), !body.hasPrefix("承認が必要な理由:") else { return nil }
      return body
    }()
    // A one-sentence reason sits on the second line; a long one keeps the
    // scrolling body area, with the same label and colour.
    let shortReason = requestReason.map { !$0.contains("\n") && $0.count <= 300 } ?? false
    if let reason = requestReason, shortReason {
      let text = "申請文：" + reason
      let field = richLabel(text, size: Look.title, weight: .semibold, color: .systemBlue)
      field.setAccessibilityLabel(text)
      full(field)
    }
    var titleText = spec.title
    if let q = spec.question_label, !q.isEmpty { titleText = "［\(q)］ " + titleText }
    if !titleText.isEmpty {
      full(richLabel(titleText, size: Look.title, weight: .bold))
    }

    if let explanation = spec.permission_explanation, !explanation.isEmpty {
      full(richLabel(explanation, size: Look.base))
    }
    if let units = spec.approval_units, !units.isEmpty {
      if let heading = spec.approval_units_heading, !heading.isEmpty {
        full(label(heading, size: Look.base, weight: .semibold))
      }
      for (index, unit) in units.enumerated() { full(unitRow(unit, number: index + 1)) }
    } else if let command = spec.approval_command, !command.isEmpty {
      if let note = spec.permission_command_note, !note.isEmpty { full(label(note, size: Look.small, color: .secondaryLabelColor)) }
      let range = spec.approval_target_range.map { NSRange(location: $0.start, length: $0.length) }
      full(richLabel(command, size: Look.base, mono: true, commandRanges: range.map { [$0] } ?? []))
    }
    if let warning = spec.permission_warning, !warning.isEmpty {
      full(richLabel(warning, size: Look.base))
    }

    if let fields = spec.approval_fields, !fields.isEmpty {
      for field in fields {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 8
        let name = label(field.label, size: Look.small, color: .secondaryLabelColor, selectable: false)
        name.widthAnchor.constraint(equalToConstant: 72).isActive = true
        row.addArrangedSubview(name)
        row.addArrangedSubview(richLabel(field.value, size: Look.base))
        full(row)
      }
    } else if let reason = requestReason, !shortReason {
      full(richLabel("申請文：" + reason, size: Look.base, weight: .semibold, color: .systemBlue))
    } else if let body = spec.display_body ?? spec.body, !body.isEmpty, requestReason == nil {
      let commands = (spec.details ?? []).filter { ["コマンド", "対象コマンド"].contains($0.label) }.map { $0.value }
      let ranges = spec.kind == "command_guard" ? commandBodyRanges(body, commands: commands) : []
      func bodyLabel(_ text: String, offset: Int, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> RichTextLabel {
        let slice = NSRange(location: offset, length: (text as NSString).length)
        let local = ranges.compactMap { range -> NSRange? in
          let part = NSIntersectionRange(slice, range)
          return part.length > 0 ? NSRange(location: part.location - offset, length: part.length) : nil
        }
        return richLabel(text, size: Look.base, weight: weight, color: color, commandRanges: local)
      }
      if spec.kind == "command_guard", (body.hasPrefix("ブロック理由：") || body.hasPrefix("承認が必要な理由:")),
        let boundary = bodyParagraphBoundary(body, commandRanges: ranges) {
        full(bodyLabel(String(body[..<boundary.lowerBound]), offset: 0, weight: .semibold, color: Look.accent))
        full(bodyLabel(String(body[boundary.upperBound...]), offset: (String(body[..<boundary.upperBound]) as NSString).length))
      } else {
        full(bodyLabel(body, offset: 0))
      }
    }

    richStack.orientation = .vertical
    richStack.alignment = .leading
    richStack.spacing = 8
    richScroll.translatesAutoresizingMaskIntoConstraints = false
    richScroll.hasVerticalScroller = true
    richScroll.drawsBackground = false
    let mediaDocument = FlippedView()
    mediaDocument.translatesAutoresizingMaskIntoConstraints = false
    mediaDocument.addSubview(richStack)
    richStack.translatesAutoresizingMaskIntoConstraints = false
    richScroll.documentView = mediaDocument
    NSLayoutConstraint.activate([
      mediaDocument.widthAnchor.constraint(equalTo: richScroll.contentView.widthAnchor),
      richStack.leadingAnchor.constraint(equalTo: mediaDocument.leadingAnchor, constant: 12),
      richStack.trailingAnchor.constraint(equalTo: mediaDocument.trailingAnchor, constant: -12),
      richStack.bottomAnchor.constraint(equalTo: mediaDocument.bottomAnchor, constant: -14),
    ])
    richTop = richStack.topAnchor.constraint(equalTo: mediaDocument.topAnchor, constant: 18)
    richTop?.isActive = true
    mediaFooterRule.boxType = .separator
    mediaFooter.orientation = .vertical
    mediaFooter.alignment = .leading
    mediaFooter.spacing = 0
    mediaFooter.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
    mediaPane.orientation = .vertical
    mediaPane.alignment = .leading
    mediaPane.spacing = 0
    mediaPane.translatesAutoresizingMaskIntoConstraints = false
    for view in [tabBar, richScroll, mediaFooterRule, mediaFooter] as [NSView] {
      view.translatesAutoresizingMaskIntoConstraints = false
      mediaPane.addArrangedSubview(view)
      view.widthAnchor.constraint(equalTo: mediaPane.widthAnchor).isActive = true
    }
    richScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
    richScroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    for view in [tabBar, mediaFooterRule, mediaFooter] as [NSView] {
      view.setContentHuggingPriority(.required, for: .vertical)
      view.isHidden = true
    }
    tabBar.onSelect = { [weak self] in self?.selectTab($0) }
    richScroll.contentView.postsFrameChangedNotifications = true
    NotificationCenter.default.addObserver(self, selector: #selector(mediaColumnResized(_:)), name: NSView.frameDidChangeNotification, object: richScroll.contentView)
    // Videos lead the list, so the first one is in view without scrolling.
    let sources = spec.media_sources ?? []
    for source in sources.filter(isVideoSource) + sources.filter({ !isVideoSource($0) }) { _ = mediaCard(source) }
    selectTab(nil)

    if let details = spec.details, !details.isEmpty {
      let grid = NSStackView()
      grid.orientation = .vertical
      grid.alignment = .leading
      grid.spacing = 3
      for d in details {
        if spec.kind == "command_guard", let body = spec.body {
          let normalizedBody = comparableApprovalDetail(body)
          let normalizedValue = comparableApprovalDetail(d.value)
          if d.label == "コマンド", body.contains("コマンド: ") { continue }
          if d.label == "対象コマンド", body.contains("対象コマンド：" + d.value) { continue }
          if ["理由", "場所"].contains(d.label), normalizedBody.contains(normalizedValue) { continue }
        }
        let row = label("\(d.label)：\(d.value)", size: Look.small, color: .secondaryLabelColor, mono: d.monospace == true)
        grid.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
      }
      full(grid)
    }

    let fixedChoices = NSStackView()
    fixedChoices.orientation = .horizontal
    fixedChoices.alignment = .top
    fixedChoices.distribution = .fillEqually
    fixedChoices.spacing = 8
    fixedChoices.translatesAutoresizingMaskIntoConstraints = false
    if !spec.options.isEmpty {
      let hint = spec.kind == "command_guard"
        ? "⌘1〜⌘\(min(spec.options.count, 9)) で選んで ⌘↩ で送信。選んだだけでは送りません。"
        : spec.multi_select
        ? "当てはまるものを選んで（複数可・⌘1〜⌘\(min(spec.options.count, 9)) でも可）、右下の「回答する」か ⌘↩ で送ります。"
        : "1つ選んで（⌘1〜⌘\(min(spec.options.count, 9)) でも可）、右下の「回答する」か ⌘↩ で送ります。選んだだけでは送りません。もう一度押すと選択を外せます。"
      full(label(hint, size: Look.small, color: .secondaryLabelColor, selectable: false))
      for (i, option) in spec.options.enumerated() {
        let card = OptionCard(option: option, index: i, multi: spec.multi_select)
        card.onClick = { [weak self] c in self?.cardClicked(c) }
        cards.append(card)
        fixedChoices.addArrangedSubview(card)
        if let first = cards.first, first !== card {
          card.heightAnchor.constraint(equalTo: first.heightAnchor).isActive = true
        }
      }
    }

    // Scrollable body so a long premise never pushes the buttons off screen.
    let scroll = NSScrollView()
    scroll.translatesAutoresizingMaskIntoConstraints = false
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    scroll.documentView = content
    content.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true

    // Bottom bar: free text, deadline and the two buttons stay put.
    let bottom = NSStackView()
    bottom.orientation = .vertical
    bottom.alignment = .leading
    bottom.spacing = 8
    statusLabel.textColor = .systemRed
    statusLabel.font = NSFont.systemFont(ofSize: Look.base)
    bottom.addArrangedSubview(statusLabel)
    statusLabel.widthAnchor.constraint(equalTo: bottom.widthAnchor, constant: -2 * Look.pad).isActive = true
    bottom.translatesAutoresizingMaskIntoConstraints = false
    bottom.edgeInsets = NSEdgeInsets(top: 12, left: Look.pad, bottom: 16, right: Look.pad)

    if !cards.isEmpty {
      bottom.addArrangedSubview(fixedChoices)
      fixedChoices.widthAnchor.constraint(equalTo: bottom.widthAnchor, constant: -2 * Look.pad).isActive = true
    }
    if spec.allow_text {
      let caption = label(spec.options.isEmpty
        ? "回答（⌘↩ で送信）\n画像を⌘V・ドラッグで添付できます（4枚・1枚20MBまで）。画像内の秘密は伏せ字になりません。"
        : spec.multi_select
        ? "自由入力（選んだ選択肢と文を一緒に送ります）\n画像を⌘V・ドラッグで添付できます（4枚・1枚20MBまで）。画像内の秘密は伏せ字になりません。"
        : "自由入力（入力すると選択が外れます。その後に選び直すと選択と文を一緒に送ります）\n画像を⌘V・ドラッグで添付できます（4枚・1枚20MBまで）。画像内の秘密は伏せ字になりません。",
        size: Look.small, color: .secondaryLabelColor, selectable: false)
      bottom.addArrangedSubview(caption)
      let tv = FirstClickTextView()
      tv.font = NSFont.systemFont(ofSize: Look.base)
      tv.isRichText = false
      tv.allowsUndo = true
      tv.isAutomaticQuoteSubstitutionEnabled = false
      tv.textContainerInset = NSSize(width: 6, height: 6)
      tv.onCommandReturn = { [weak self] in self?.submit() }
      tv.delegate = self
      tv.registerForDraggedTypes([.fileURL, .png, .tiff])
      tv.onAttachments = { [weak self] board in self?.consumeAttachments(board) ?? false }
      let tscroll = NSScrollView()
      tscroll.translatesAutoresizingMaskIntoConstraints = false
      tscroll.hasVerticalScroller = true
      tscroll.borderType = .bezelBorder
      tscroll.documentView = tv
      tv.minSize = NSSize(width: 0, height: 0)
      tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
      tv.isVerticallyResizable = true
      tv.isHorizontallyResizable = false
      tv.autoresizingMask = [.width]
      tv.textContainer?.widthTracksTextView = true
      bottom.addArrangedSubview(tscroll)
      tscroll.heightAnchor.constraint(equalToConstant: 76).isActive = true
      tscroll.widthAnchor.constraint(equalTo: bottom.widthAnchor, constant: -2 * Look.pad).isActive = true
      textView = tv
      let attachButton = FirstClickButton(title: "画像を添付", target: self, action: #selector(chooseAttachments))
      attachButton.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: "画像を添付")
      attachButton.imagePosition = .imageLeading
      attachButton.bezelStyle = .rounded
      attachButton.toolTip = "画像は4枚・1枚20MBまで。画像の中の秘密情報は伏せ字になりません。"
      bottom.addArrangedSubview(attachButton)
      attachmentRow.orientation = .horizontal
      attachmentRow.spacing = 8
      bottom.addArrangedSubview(attachmentRow)
      attachmentRow.widthAnchor.constraint(equalTo: bottom.widthAnchor, constant: -2 * Look.pad).isActive = true
    }

    let laterLabel = spec.later_label ?? "10分"
    let laterButton = FirstClickButton(title: "あとで（\(laterLabel)後にもう一度）", target: self, action: #selector(later))
    laterButton.bezelStyle = .rounded
    laterButton.controlSize = .large
    laterButton.font = NSFont.systemFont(ofSize: Look.base)
    laterButton.toolTip = "答えずに閉じます。\(laterLabel)後にまだ答えていなければもう一度出します。Slack・アプリ・グラスではいつでも答えられます。（Esc）"

    submitButton = FirstClickButton(title: "回答する  ⌘↩", target: self, action: #selector(submit))
    submitButton.bezelStyle = .rounded
    submitButton.controlSize = .large
    submitButton.font = NSFont.systemFont(ofSize: Look.base, weight: .semibold)
    submitButton.keyEquivalent = "\r"
    submitButton.keyEquivalentModifierMask = [.command]

    var info: [String] = []
    if let d = spec.deadline, !d.isEmpty { info.append(d) }
    if let q = spec.queue_remaining, q > 0 { info.append("ほかに \(q) 件待っています") }
    infoLabel = label(info.joined(separator: "  ·  "), size: Look.small, color: .secondaryLabelColor, selectable: false)

    let row = NSStackView(views: [infoLabel, NSView(), laterButton, submitButton])
    row.orientation = .horizontal
    row.spacing = 10
    row.translatesAutoresizingMaskIntoConstraints = false
    bottom.addArrangedSubview(row)
    row.widthAnchor.constraint(equalTo: bottom.widthAnchor, constant: -2 * Look.pad).isActive = true

    let separator = NSBox()
    separator.boxType = .separator
    separator.translatesAutoresizingMaskIntoConstraints = false

    let root = KeyRootView()
    root.addSubview(scroll)
    root.addSubview(mediaPane)
    root.addSubview(separator)
    root.addSubview(bottom)
    NSLayoutConstraint.activate([
      scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      mediaPane.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      mediaPane.topAnchor.constraint(equalTo: root.topAnchor),
      mediaPane.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
      scroll.topAnchor.constraint(equalTo: root.topAnchor),
      separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      separator.topAnchor.constraint(equalTo: scroll.bottomAnchor),
      bottom.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      bottom.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      bottom.topAnchor.constraint(equalTo: separator.bottomAnchor),
      bottom.bottomAnchor.constraint(equalTo: root.bottomAnchor),
    ])

    bodyScroll = scroll
    bodyJoin = scroll.trailingAnchor.constraint(equalTo: mediaPane.leadingAnchor)
    bodyJoin?.isActive = true
    tabBar.onFold = { [weak self] in self?.toggleBody() }

    let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    func mediaColumn(_ multiplier: CGFloat) {
      mediaWidth?.isActive = false
      mediaWidth = mediaPane.widthAnchor.constraint(equalTo: root.widthAnchor, multiplier: multiplier)
      mediaWidth?.isActive = true
    }
    let wide = hasVideo || hasPage
    var video = wide ? videoWidth(screen: screen.size) : 0
    var width = wide ? videoWindowWidth(video: video) : Look.width
    mediaColumn(wide ? (video + VideoLook.gutter) / width : 0.32)
    panel = KeyPanel(
      contentRect: NSRect(x: 0, y: 0, width: width, height: 400),
      styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.title = spec.window_title
    panel.contentView = root
    panel.delegate = self
    panel.level = .normal
    panel.hidesOnDeactivate = false
    panel.isFloatingPanel = false
    panel.becomesKeyOnlyIfNeeded = false
    panel.collectionBehavior = [.moveToActiveSpace]
    panel.minSize = NSSize(width: 720, height: 260)
    // Size: as tall as the content needs at the real width, capped to 85% of
    // the screen (the premise scrolls; the buttons never leave the window).
    root.layoutSubtreeIfNeeded()
    var contentHeight = stack.fittingSize.height + 32
    var bottomHeight = bottom.fittingSize.height
    let chromeHeight = panel.frame.height - panel.contentLayoutRect.height
    var height = min(max(contentHeight + bottomHeight + 2, Look.width * 0.6), screen.height * 0.85, Look.width * 0.85)
    if hasVideo {
      // The video has to fit above the fixed bottom bar: narrow it (and the
      // window) when the screen is short, then give the window that height.
      let limit = screen.height - VideoLook.margin - chromeHeight
      video = videoWidth(screen: screen.size, regionHeight: limit - bottomHeight - 2 - VideoLook.tools)
      width = videoWindowWidth(video: video)
      mediaColumn((video + VideoLook.gutter) / width)
      panel.setContentSize(NSSize(width: width, height: 400))
      root.layoutSubtreeIfNeeded()
      contentHeight = stack.fittingSize.height + 32
      bottomHeight = bottom.fittingSize.height
      let region = max(contentHeight, VideoLook.caption + (video * 9 / 16).rounded(.up) + VideoLook.tools)
      height = min(max(region + bottomHeight + 2, Look.width * 0.6), limit)
    } else if hasPage {
      // A page takes the room the screen has above the fixed bottom bar.
      let limit = screen.height - VideoLook.margin - chromeHeight
      pageBox = pageHeight(width: video, regionHeight: limit - bottomHeight - 2)
      let region = max(contentHeight, VideoLook.caption + PageLook.button + pageBox)
      height = min(max(region + bottomHeight + 2, Look.width * 0.6), limit)
    }
    if !cards.isEmpty || spec.allow_text {
      panel.minSize.height = max(panel.minSize.height, bottomHeight + chromeHeight)
    }
    panel.setContentSize(NSSize(width: width, height: height))
    panel.center()
    let top = wide ? min(60, max(10, (screen.height - panel.frame.height) / 2)) : 60
    panel.setFrameTopLeftPoint(NSPoint(x: panel.frame.minX, y: screen.maxY - top))
    self.rootView = root
    self.preferredContentSize = NSSize(width: width, height: height)
    if embeddedInHost {
      panel.contentView = nil
      root.translatesAutoresizingMaskIntoConstraints = false
    }
    if let draft = spec.draft {
      for card in cards { card.checked = draft.option_ids.contains(card.option.id) }
      textView?.string = draft.text
      attachments = draft.attachments ?? []
      refreshAttachments()
    }
    connectMediaLinks(content)
    connectMediaLinks(bottom)
    refreshSubmit()
  }

  // A panel that is frontmost takes keyboard input at once, so ⌘1… and ⌘↩
  // work without a click (2026-11-09). A panel placed behind others does not.
  // The panel is non-activating, so it becomes the keyboard target without
  // activating the process; macOS no longer lets a background app activate
  // itself, and this keeps the user's app from being pushed back.
  func takeInput() {
    if embeddedInHost {
      onFrontRequest?(self)
      return
    }
    panel.orderFrontRegardless()
    panel.makeKey()
  }

  func show(placement: PanelPlacement? = nil) {
    // A panel placed behind the open ones, or presented in the background,
    // neither activates the process nor changes the keyboard target. A panel
    // that comes out frontmost takes input (takeInput).
    var event: [String: Any] = ["event": "shown", "pid": Int(ProcessInfo.processInfo.processIdentifier)]
    if embeddedInHost {
      if let placement {
        event["placement"] = placement.behind == nil ? "front" : "behind"
        event["placement_reason"] = placement.reason
        event["open_panels"] = placement.openPanels
        event["covered_panels"] = placement.coveredPanels
      }
      let targetWindow = activeWindow ?? panel!
      event.merge(["x": targetWindow.frame.minX, "y": targetWindow.frame.minY, "key_window": targetWindow.isKeyWindow, "app_active": NSApp.isActive, "appearance": targetWindow.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])?.rawValue ?? "unknown", "frontmost_pid": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0]) { current, _ in current }
      emit(event)
      return
    }
    if let placement {
      if let behind = placement.behind { panel.order(.below, relativeTo: behind) }
      else { takeInput() }
      event["placement"] = placement.behind == nil ? "front" : "behind"
      event["placement_reason"] = placement.reason
      event["open_panels"] = placement.openPanels
      event["covered_panels"] = placement.coveredPanels
    } else if spec.present_in_background == true { panel.orderBack(nil) }
    else { takeInput() }
    event.merge(["x": panel.frame.minX, "y": panel.frame.minY, "key_window": panel.isKeyWindow, "app_active": NSApp.isActive, "appearance": panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])?.rawValue ?? "unknown", "frontmost_pid": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0]) { current, _ in current }
    emit(event)
  }

  // Close with the decision: the daemon deletes the spec when it is resolved
  // elsewhere or when the daemon stops; a dead daemon also ends the panel.
  func respond(_ message: [String: Any]) {
    if message["status"] as? String == "front" {
      takeInput()
      return
    }
    if let status = message["status"] as? String, status.hasPrefix("rich_") { receiveRich(message); return }
    if message["status"] as? String == "error" {
          self.answerPending = false
          self.statusLabel.stringValue = message["message"] as? String ?? "回答の送信に失敗しました。"
          self.refreshSubmit()
          self.rootView?.layoutSubtreeIfNeeded()
          self.onDraftChange?(self)
    } else if message["status"] as? String == "windows", let count = message["queue_remaining"] as? Int {
      var parts: [String] = []
      if let deadline = spec.deadline, !deadline.isEmpty { parts.append(deadline) }
      if count > 0 { parts.append("ほかに \(count) 件開いています") }
      infoLabel.stringValue = parts.joined(separator: "  ·  ")
    }
  }

  func startWatchdog() {
    Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      guard let self else { return }
      if !FileManager.default.fileExists(atPath: self.specPath) {
        self.close()
      }
      if let token = self.spec.daemon_owner, let ownerPath = self.spec.daemon_ownership_path {
        let data = FileManager.default.contents(atPath: ownerPath)
        let owner = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if owner?["owner"] as? String != token || (owner?["pid"] as? Int) != Int(self.spec.daemon_pid ?? 0) {
          self.close()
        }
      }
      if let pid = self.spec.daemon_pid, pid > 0, kill(pid, 0) != 0, errno == ESRCH {
        self.close()
      }
    }
  }
}

extension DialogController: NSTextViewDelegate {
  func textDidChange(_ notification: Notification) {
    // Single choice: typing means "answer with text instead", so the chosen
    // option is dropped. Multi-select sends the checks and the text together.
    if !spec.multi_select && !(textView?.string ?? "").isEmpty { for card in cards { card.checked = false } }
    refreshSubmit(); saveDraft()
  }
  func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
    let url: URL?
    if let value = link as? URL { url = value }
    else if let value = link as? String { url = value.hasPrefix("/") ? URL(fileURLWithPath: value) : URL(string: value) }
    else { url = nil }
    guard let url, ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else { return false }
    _ = openLink(url)
    return true
  }
}

// A page shown in the panel stays on its own file. A link the reader clicks
// opens in the browser; other loads of a new document are refused.
final class PageNavigation: NSObject, WKNavigationDelegate {
  var open: (URL) -> Void = { _ in }
  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    guard let url = action.request.url else { decisionHandler(.cancel); return }
    if action.targetFrame?.isMainFrame == false { decisionHandler(url.isFileURL || url.scheme == "about" || url.scheme == "data" || url.scheme == "blob" ? .allow : .cancel); return }
    let current = webView.url
    let same = current == nil || (url.isFileURL && url.path == current?.path)
    if same || url.scheme == "about" { decisionHandler(.allow); return }
    if action.navigationType == .linkActivated, ["http", "https"].contains(url.scheme?.lowercased() ?? "") { open(url) }
    decisionHandler(.cancel)
  }
}

// A video's frame or a page, and the height it is given in the column.
struct MediaFit {
  let view: NSView
  let height: NSLayoutConstraint
  let floor: CGFloat
}

// One tab of the media column. It reads as a tab, not a button: no bezel, the
// chosen one tinted and underlined in the accent colour like the chosen row
// of the decision list, the rest plain, all standing on one rule.
final class MediaTabItem: NSView {
  let key: String
  var onSelect: ((String) -> Void)?
  let titleLabel = NSTextField(labelWithString: "")
  let dot = NSView()
  private let underline = NSView()
  private var tracking: NSTrackingArea?
  private var hovering = false { didSet { refreshAppearance() } }
  var selected = false { didSet { refreshAppearance() } }
  var pending = false { didSet { dot.isHidden = !pending } }

  init(key: String) {
    self.key = key
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 7
    layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]   // the top two (not flipped)
    translatesAutoresizingMaskIntoConstraints = false
    titleLabel.lineBreakMode = .byTruncatingMiddle
    titleLabel.translatesAutoresizingMaskIntoConstraints = false
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    dot.wantsLayer = true
    dot.layer?.cornerRadius = 4
    dot.translatesAutoresizingMaskIntoConstraints = false
    dot.isHidden = true
    dot.toolTip = "まだ確認していません"
    underline.wantsLayer = true
    underline.translatesAutoresizingMaskIntoConstraints = false
    addSubview(titleLabel); addSubview(dot); addSubview(underline)
    NSLayoutConstraint.activate([
      titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      dot.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 7),
      dot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      dot.centerYAnchor.constraint(equalTo: centerYAnchor),
      dot.widthAnchor.constraint(equalToConstant: 8), dot.heightAnchor.constraint(equalToConstant: 8),
      underline.leadingAnchor.constraint(equalTo: leadingAnchor), underline.trailingAnchor.constraint(equalTo: trailingAnchor),
      underline.bottomAnchor.constraint(equalTo: bottomAnchor), underline.heightAnchor.constraint(equalToConstant: 2),
      widthAnchor.constraint(lessThanOrEqualToConstant: 260),
    ])
    setAccessibilityElement(true)
    setAccessibilityRole(.radioButton)
    refreshAppearance()
  }
  required init?(coder: NSCoder) { fatalError() }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }
  override func mouseEntered(with event: NSEvent) { hovering = true }
  override func mouseExited(with event: NSEvent) { hovering = false }
  override func mouseDown(with event: NSEvent) { onSelect?(key) }
  override func accessibilityPerformPress() -> Bool { onSelect?(key); return true }
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refreshAppearance()
  }

  private func refreshAppearance() {
    titleLabel.font = NSFont.systemFont(ofSize: 13, weight: selected ? .semibold : .regular)
    titleLabel.textColor = selected ? .labelColor : .secondaryLabelColor
    setAccessibilityValue(selected)
    effectiveAppearance.performAsCurrentDrawingAppearance {
      dot.layer?.backgroundColor = Look.accent.cgColor
      underline.layer?.backgroundColor = selected ? Look.accent.cgColor : NSColor.clear.cgColor
      layer?.backgroundColor = selected ? Look.accent.withAlphaComponent(0.16).cgColor
        : hovering ? NSColor.labelColor.withAlphaComponent(0.06).cgColor : NSColor.clear.cgColor
    }
  }
}

final class MediaTabBar: NSView {
  static let others = "\u{0}others"   // the tab that lists images and links
  struct Tab {
    let key: String, title: String, selected: Bool, pending: Bool, toolTip: String
  }
  var onSelect: ((String) -> Void)?
  var onFold: (() -> Void)?
  // Folds the body beside the column. Lit while the body is shown.
  let foldButton = FirstClickButton(title: "", target: nil, action: nil)
  private(set) var items: [MediaTabItem] = []
  private let strip = NSStackView()
  private let hint = NSTextField(labelWithString: "⌘⇧[ / ⌘⇧]")
  private let rule = NSBox()

  init() {
    super.init(frame: .zero)
    strip.orientation = .horizontal
    strip.alignment = .bottom
    strip.spacing = 2
    strip.translatesAutoresizingMaskIntoConstraints = false
    hint.font = NSFont.systemFont(ofSize: 11)
    hint.textColor = .tertiaryLabelColor
    hint.toolTip = "⌘⇧] で次のタブ、⌘⇧[ で前のタブ"
    hint.translatesAutoresizingMaskIntoConstraints = false
    hint.setContentCompressionResistancePriority(.required, for: .horizontal)
    rule.boxType = .separator
    rule.translatesAutoresizingMaskIntoConstraints = false
    foldButton.image = ["rectangle.lefthalf.inset.filled", "sidebar.left"].lazy.compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }.first
    foldButton.imagePosition = .imageOnly
    foldButton.bezelStyle = .accessoryBarAction
    foldButton.isBordered = false
    foldButton.refusesFirstResponder = true
    foldButton.focusRingType = .none
    foldButton.target = self
    foldButton.action = #selector(fold)
    foldButton.translatesAutoresizingMaskIntoConstraints = false
    showFold(bodyHidden: false)
    addSubview(rule); addSubview(strip); addSubview(hint); addSubview(foldButton)
    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: 38),
      foldButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      foldButton.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
      foldButton.widthAnchor.constraint(equalToConstant: 26), foldButton.heightAnchor.constraint(equalToConstant: 24),
      strip.leadingAnchor.constraint(equalTo: foldButton.trailingAnchor, constant: 6),
      strip.bottomAnchor.constraint(equalTo: rule.topAnchor),
      strip.heightAnchor.constraint(equalToConstant: 30),
      strip.trailingAnchor.constraint(lessThanOrEqualTo: hint.leadingAnchor, constant: -10),
      hint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      hint.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
      rule.leadingAnchor.constraint(equalTo: leadingAnchor), rule.trailingAnchor.constraint(equalTo: trailingAnchor),
      rule.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }
  required init?(coder: NSCoder) { fatalError() }

  @objc private func fold() { onFold?() }

  func showFold(bodyHidden: Bool) {
    let name = bodyHidden ? "本文を表示" : "本文を隠す"
    foldButton.contentTintColor = bodyHidden ? .secondaryLabelColor : .controlAccentColor
    foldButton.setAccessibilityLabel(name)
    foldButton.toolTip = bodyHidden
      ? "左の本文を表示します。（⌘⇧B）"
      : "左の本文を畳んで、この欄を広げます。選択肢と回答の欄は残ります。判断待ちの一覧は窓の左上のアイコン（⌘B）で畳めます。（⌘⇧B）"
  }

  func show(_ tabs: [Tab]) {
    hint.isHidden = tabs.count < 2
    if items.map(\.key) != tabs.map(\.key) {
      for item in items { strip.removeArrangedSubview(item); item.removeFromSuperview() }
      items = tabs.map { tab in
        let item = MediaTabItem(key: tab.key)
        item.onSelect = { [weak self] in self?.onSelect?($0) }
        strip.addArrangedSubview(item)
        item.heightAnchor.constraint(equalTo: strip.heightAnchor).isActive = true
        return item
      }
    }
    for (item, tab) in zip(items, tabs) {
      item.titleLabel.stringValue = tab.title
      item.selected = tab.selected
      item.pending = tab.pending
      item.toolTip = tab.toolTip
      item.setAccessibilityLabel(tab.title + (tab.pending ? "（未確認）" : ""))
    }
  }
}

final class PageSelection: NSObject, WKScriptMessageHandler {
  var receive: ([String]) -> Void = { _ in }
  var choosable: (Bool) -> Void = { _ in }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any], let lines = body["lines"] as? [Any] else { return }
    choosable(body["choosable"] as? Bool ?? false)
    receive(lines.compactMap { $0 as? String }.map { String($0.prefix(500)) }.filter { !$0.isEmpty }.prefix(40).map { $0 })
  }
}

// AVPlayerView intercepts scrollWheel events to scrub video playback, which
// traps vertical scrolling inside the media column when multiple videos are
// stacked. Forward wheel/trackpad scrolling to the enclosing scroll view
// instead; scrubbing still works via the inline timeline slider.
final class ScrollThroughPlayerView: AVPlayerView {
  override func scrollWheel(with event: NSEvent) {
    if let scroll = enclosingScrollView {
      scroll.scrollWheel(with: event)
    } else {
      nextResponder?.scrollWheel(with: event)
    }
  }
}

final class SourceOpenButton: NSButton {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  var source: URL?
  var open: (URL) -> Void = { _ in }
  @objc func press() { if let source { open(source) } }
}

// Rich content is constructed from the already-redacted display fields only.
func richLinkRanges(_ text: String) -> [NSTextCheckingResult] {
  guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
  return detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).filter {
    guard let url = $0.url, let range = Range($0.range, in: text) else { return false }
    guard text[range].hasPrefix("http://") || text[range].hasPrefix("https://") else { return false }
    return ["http", "https"].contains(url.scheme?.lowercased() ?? "") && !url.absoluteString.contains("***")
  }
}
// Work in UTF-16 ranges, as NSAttributedString does, without changing display bytes.
func commandBodyRanges(_ text: String, commands: [String]) -> [NSRange] {
  func firstLabel(_ heading: String) -> Range<String.Index>? {
    var cursor = text.startIndex
    while cursor < text.endIndex, let label = text.range(of: heading, range: cursor..<text.endIndex) {
      if label.lowerBound == text.startIndex || text[text.index(before: label.lowerBound)] == "\n" { return label }
      cursor = label.upperBound
    }
    return nil
  }
  func exact(_ label: Range<String.Index>) -> Range<String.Index>? {
    for command in commands where !command.isEmpty {
      guard text[label.upperBound...].hasPrefix(command) else { continue }
      let end = text.index(label.upperBound, offsetBy: command.count)
      guard end == text.endIndex || text[end...].hasPrefix("\n\n") else { continue }
      return label.upperBound..<end
    }
    return nil
  }
  var ranges: [NSRange] = []
  var outer = firstLabel("コマンド: ")
  if let target = firstLabel("対象コマンド："), outer == nil || target.lowerBound < outer!.lowerBound {
    guard let value = exact(target) else { return [] }
    ranges.append(NSRange(value, in: text))
    // The generated outer field immediately follows the complete target,
    // including any blank lines inside the command. Never scan the reason.
    let separator = "\n\nコマンド: "
    guard text[value.upperBound...].hasPrefix(separator) else { return [] }
    let start = text.index(value.upperBound, offsetBy: 2)
    outer = start..<text.index(value.upperBound, offsetBy: separator.count)
  }
  guard let outer, let value = exact(outer) else { return [] }
  ranges.append(NSRange(value, in: text))
  return ranges
}

func bodyParagraphBoundary(_ text: String, commandRanges: [NSRange]) -> Range<String.Index>? {
  var cursor = text.startIndex
  while cursor < text.endIndex, let boundary = text.range(of: "\n\n", range: cursor..<text.endIndex) {
    let span = NSRange(boundary, in: text)
    if !commandRanges.contains(where: { NSIntersectionRange($0, span).length > 0 }) { return boundary }
    cursor = boundary.upperBound
  }
  return nil
}

// An always-present text view receives a link's first click directly, without
// NSTextField first switching to its field editor.
final class RichTextLabel: NSTextView {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var needsPanelToBecomeKey: Bool { true }
  override func setFrameSize(_ size: NSSize) {
    let changed = frame.width != size.width
    super.setFrameSize(size)
    if changed { invalidateIntrinsicContentSize() }
  }
  override var intrinsicContentSize: NSSize {
    guard let container=textContainer, let manager=layoutManager else { return super.intrinsicContentSize }
    container.containerSize=NSSize(width:bounds.width > 0 ? bounds.width : Look.width - 2 * Look.pad,height:CGFloat.greatestFiniteMagnitude)
    manager.ensureLayout(for:container)
    return NSSize(width:NSView.noIntrinsicMetric,height:ceil(manager.usedRect(for:container).height))
  }
}
func richLabel(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor, selectable: Bool = true, mono: Bool = false, commandRanges: [NSRange] = []) -> RichTextLabel {
  let field=RichTextLabel(frame:.zero)
  field.isEditable=false
  field.isSelectable=selectable
  field.isRichText=true
  field.drawsBackground=false
  field.textContainerInset = .zero
  field.textContainer?.lineFragmentPadding=0
  field.textContainer?.widthTracksTextView=true
  field.isHorizontallyResizable=false
  field.isVerticallyResizable=true
  field.translatesAutoresizingMaskIntoConstraints=false
  field.setContentCompressionResistancePriority(.required,for:.vertical)
  field.linkTextAttributes=[:]
  let font=mono ? NSFont.monospacedSystemFont(ofSize:size,weight:weight) : NSFont.systemFont(ofSize:size,weight:weight)
  field.font=font;field.textColor=color
  let attributed=NSMutableAttributedString(string:text,attributes:[.font:font,.foregroundColor:color])
  for match in richLinkRanges(text) {
    attributed.addAttributes([.link:match.url!.absoluteString,.foregroundColor:NSColor.linkColor,.underlineStyle:NSUnderlineStyle.single.rawValue],range:match.range)
    field.isSelectable=true
  }
  for range in commandRanges {
    attributed.addAttributes([.font:NSFont.monospacedSystemFont(ofSize:size,weight:.regular),.foregroundColor:NSColor.systemRed,.underlineColor:NSColor.systemRed],range:range)
  }
  field.textStorage!.setAttributedString(attributed)
  return field
}
struct RichBitmap {
  let image: NSImage
  let width: Int
  let height: Int
  let ext: String
}
func readRegularImage(_ path: String, limit: Int) throws -> Data {
  let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
  guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
  let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  defer { try? handle.close() }
  var info = stat()
  guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnsupportedScheme) }
  guard info.st_size <= limit else { throw CocoaError(.fileReadTooLarge) }
  let data = try handle.read(upToCount: limit + 1) ?? Data()
  guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
  return data
}
func richBitmap(_ data: Data, attachment: Bool = false) throws -> RichBitmap {
  let limit = (attachment ? 20 : 10) * 1024 * 1024 // approved plan limits
  guard data.count <= limit, let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
    let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
    width > 0, height > 0, width <= 8000, height <= 8000,
    let type = CGImageSourceGetType(source), let ext = UTType(type as String)?.preferredFilenameExtension,
    ["png", "jpg", "jpeg", "gif", "webp"].contains(ext.lowercased()),
    let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 640, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
    else { throw NSError(domain: "ikesu", code: 1, userInfo: [NSLocalizedDescriptionKey: "画像の形式・容量・縦横8000画素の上限を確認してください。"] ) }
  return RichBitmap(image: NSImage(cgImage: image, size: .zero), width: width, height: height, ext: ext)
}
final class ImagePreviewButton: NSButton {
  var imagePath = ""
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  @objc func previewImage() {
    NSWorkspace.shared.open([URL(fileURLWithPath: imagePath)], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Preview.app"), configuration: NSWorkspace.OpenConfiguration())
  }
  init(path: String, bitmap: RichBitmap, maxHeight: CGFloat = 160) {
    super.init(frame: .zero)
    imagePath = path
    image = bitmap.image
    imageScaling = .scaleProportionallyDown
    isBordered = false
    target = self; action = #selector(previewImage)
    translatesAutoresizingMaskIntoConstraints = false
    heightAnchor.constraint(equalToConstant: min(maxHeight, CGFloat(bitmap.height))).isActive = true
    let preferredWidth = widthAnchor.constraint(equalToConstant: min(640, maxHeight * CGFloat(bitmap.width) / CGFloat(bitmap.height)))
    preferredWidth.priority = .defaultHigh
    preferredWidth.isActive = true
    toolTip = "プレビューで開く"
  }
  required init?(coder: NSCoder) { fatalError() }
}
extension DialogController {
  @objc func chooseAttachments() {
    guard let targetWindow = activeWindow else { return }
    let picker = NSOpenPanel()
    picker.canChooseDirectories = false
    picker.allowsMultipleSelection = true
    picker.allowedContentTypes = [.png, .jpeg, .gif, .webP]
    picker.beginSheetModal(for: targetWindow) { [weak self] result in
      if result == .OK { self?.attachFiles(picker.urls) }
    }
  }
  @discardableResult func consumeAttachments(_ board: NSPasteboard) -> Bool {
    guard spec.allow_text else { return false }
    if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty { attachFiles(urls); return true }
    if let data = board.data(forType: .png) { stageAttachment(data: data, name: "貼り付け画像.png"); return true }
    if let data = board.data(forType: .tiff) { stageAttachment(data: data, clipboardTIFF: true, name: "貼り付け画像.png"); return true }
    return false
  }
  func attachFiles(_ urls: [URL]) {
    for url in urls { stageAttachment(file: url, name: url.lastPathComponent) }
  }
  func stageAttachment(file: URL? = nil, data: Data? = nil, clipboardTIFF: Bool = false, name: String) {
    guard spec.allow_text, !closed else { return }
    guard attachments.count + attachmentLoading < 4 else { statusLabel.stringValue = "添付は4枚までです。"; return }
    guard let directory = spec.draft_directory else { statusLabel.stringValue = "添付の保存先を用意できません。"; return }
    attachmentLoading += 1; refreshSubmit()
    imageWork.addOperation { [weak self] in
      guard let self, !self.closed else { return }
      do {
        var bytes: Data
        if let data { bytes = data } else if let file {
          bytes = try readRegularImage(file.path, limit: 20 * 1024 * 1024)
        } else { throw CocoaError(.fileReadUnknown) }
        if clipboardTIFF {
          guard bytes.count <= 20 * 1024 * 1024,
            let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width <= 8000, height <= 8000,
            let rep = NSBitmapImageRep(data: bytes), let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileReadTooLarge) }
          bytes = png
        }
        let bitmap = try richBitmap(bytes, attachment: true)
        let destination = URL(fileURLWithPath: directory).appendingPathComponent(UUID().uuidString + "." + bitmap.ext)
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: bytes); try handle.close()
        DispatchQueue.main.async {
          if self.closed { try? FileManager.default.removeItem(at: destination); return }
          self.attachmentLoading -= 1
          self.attachments.append(DialogAttachment(path: destination.path, name: name))
          self.refreshAttachments(); self.refreshSubmit(); self.saveDraft()
        }
      } catch {
        DispatchQueue.main.async { if !self.closed { self.attachmentLoading -= 1; self.statusLabel.stringValue = "画像を添付できません: \(error.localizedDescription)"; self.refreshSubmit() } }
      }
    }
  }
  func refreshAttachments() {
    for view in attachmentRow.arrangedSubviews { attachmentRow.removeArrangedSubview(view); view.removeFromSuperview() }
    for (index, attachment) in attachments.enumerated() {
      let group = NSStackView(); group.orientation = .vertical; group.spacing = 2
      let thumbnail = FirstClickImageView(); thumbnail.imageScaling = .scaleProportionallyDown
      thumbnail.translatesAutoresizingMaskIntoConstraints = false
      thumbnail.widthAnchor.constraint(equalToConstant: 72).isActive = true
      thumbnail.heightAnchor.constraint(equalToConstant: 48).isActive = true
      group.addArrangedSubview(thumbnail)
      imageWork.addOperation { [weak self, weak thumbnail] in
        guard let data = try? readRegularImage(attachment.path, limit: 20 * 1024 * 1024), let bitmap = try? richBitmap(data, attachment: true) else { return }
        DispatchQueue.main.async { if self?.closed == false { thumbnail?.image = bitmap.image } }
      }
      let remove = FirstClickButton(title: "\(index + 1) を外す", target: self, action: #selector(removeAttachment(_:)))
      remove.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "外す")
      remove.imagePosition = .imageLeading
      remove.tag = index; remove.toolTip = attachment.name; remove.bezelStyle = .rounded
      group.addArrangedSubview(remove); attachmentRow.addArrangedSubview(group)
    }
  }
  @objc func removeAttachment(_ sender: NSButton) {
    guard !answerPending, attachments.indices.contains(sender.tag) else { return }
    attachments.remove(at: sender.tag); refreshAttachments(); refreshSubmit(); saveDraft()
  }
  @discardableResult func mediaCard(_ source: String) -> NSStackView {
    if let card = mediaCards[source] { return card }
    let card = NSStackView()
    card.orientation = .vertical; card.alignment = .leading; card.spacing = 6
    // A local file is listed by name; its full path is in the tooltip.
    let caption = richLabel(source.hasPrefix("/") ? (source as NSString).lastPathComponent : source, size: Look.small)
    if source.hasPrefix("/") { caption.toolTip = source }
    caption.delegate = self
    richStack.addArrangedSubview(card)
    card.widthAnchor.constraint(equalTo: richStack.widthAnchor).isActive = true
    card.addArrangedSubview(caption)
    caption.widthAnchor.constraint(equalTo: card.widthAnchor).isActive = true
    mediaCaptions[source] = caption
    mediaCards[source] = card
    if isVideoSource(source) || isPageSource(source) { fill(source, video: isVideoSource(source)) } else { otherSources.append(source) }
    selectTab(nil)
    return card
  }

  // A video or a page fills the column; what acts on it sits in a row fixed
  // under the column, like a toolbar. A source that only turns out to be one
  // when its content arrives is taken out of the list of images and links.
  func fill(_ source: String, video: Bool) {
    guard !fillSources.contains(source) else { return }
    otherSources.removeAll { $0 == source }
    fillSources.append(source)
    let tools = NSStackView()
    tools.orientation = .horizontal; tools.alignment = .centerY; tools.spacing = 8
    tools.distribution = .fill   // the note takes the slack, so what follows it sits at the right end
    let button = SourceOpenButton(title: video ? "別のアプリで開く" : "ブラウザで開く", target: nil, action: nil)
    button.bezelStyle = .rounded; button.controlSize = .small; button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    button.source = source.hasPrefix("/") ? URL(fileURLWithPath: source) : URL(string: source)
    // The panel's players stop first so the sound does not play twice.
    button.open = { [weak self] in if video { self?.pauseVideos() }; _ = self?.openLink($0) }
    button.target = button; button.action = #selector(SourceOpenButton.press)
    button.toolTip = !video ? "元のファイルを既定のブラウザで開きます。ブラウザで選んだ内容は回答に入りません。"
      : source.hasPrefix("/") ? "元のファイルを既定のアプリで開きます。" : "元の URL を既定のブラウザで開きます。"
    button.setContentHuggingPriority(.required, for: .horizontal)
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    let note = label(video ? "space で再生・停止、← → で場面を移ります。" : "", size: NSFont.smallSystemFontSize, color: .secondaryLabelColor, selectable: false)
    note.lineBreakMode = .byTruncatingTail
    note.maximumNumberOfLines = 1
    note.cell?.wraps = false
    note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    note.setContentHuggingPriority(.defaultLow, for: .horizontal)
    tools.addArrangedSubview(button)
    tools.addArrangedSubview(note)
    let footer = NSStackView(views: [tools])
    footer.orientation = .vertical; footer.alignment = .leading; footer.spacing = 6
    footer.isHidden = true
    mediaFooter.addArrangedSubview(footer)
    footer.widthAnchor.constraint(equalTo: mediaFooter.widthAnchor, constant: -24).isActive = true
    tools.widthAnchor.constraint(equalTo: footer.widthAnchor).isActive = true
    mediaFooters[source] = footer
    mediaToolRows[source] = tools
    if !video {
      pageChoiceLabels[source] = note
      if !pageOrder.contains(source) { pageOrder.append(source) }
      refreshPageStatusLabel(source)
    }
  }

  func connectMediaLinks(_ view: NSView) {
    if let field = view as? RichTextLabel {
      field.delegate = self
      let text=field.string as NSString
      for source in spec.media_sources ?? [] {
        var candidates=[source]
        if source.hasPrefix("/") {let encoded=URL(fileURLWithPath:source).path(percentEncoded:true);if encoded != source {candidates.append(encoded)}}
        for candidate in candidates {
          var offset=0
          while offset<text.length {
            let range=text.range(of:candidate,options:[],range:NSRange(location:offset,length:text.length-offset))
            if range.location==NSNotFound {break}
            field.textStorage?.addAttribute(.link,value:source,range:range)
            offset=NSMaxRange(range)
          }
        }
      }
    }
    for child in view.subviews { connectMediaLinks(child) }
  }

  func receiveRich(_ message: [String: Any]) {
    guard !closed, let status = message["status"] as? String else { return }
    if status == "rich_error" { statusLabel.stringValue = message["message"] as? String ?? "メディアを表示できません。"; return }
    let source = message["source"] as? String ?? message["url"] as? String ?? ""
    let group = mediaCard(source)
    if status == "rich_card", let title = message["title"] as? String {
      let caption = richLabel(title + "\n" + (message["site"] as? String ?? ""), size: Look.small)
      group.addArrangedSubview(caption)
      caption.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
      if let path = message["path"] as? String, !path.isEmpty { loadRichImage(path, into: group, height: 80) }
    } else if status == "rich_image", let path = message["path"] as? String {
      loadRichImage(path, into: group)
    } else if status == "rich_video", let path = message["path"] as? String {
      fill(source, video: true)
      let url = URL(fileURLWithPath: path)
      let video: NSView
      if ["webm", "ogv", "ogg"].contains(url.pathExtension.lowercased()) {
        let configuration = WKWebViewConfiguration()
        configuration.mediaTypesRequiringUserActionForPlayback = []  // Space starts it from outside the page
        let web = WKWebView(frame: .zero, configuration: configuration)
        let document = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".player.html")
        let html = webVideoDocument(url)
        do {
          try html.write(to: document, atomically: true, encoding: .utf8)
          try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: document.path)
          web.loadFileURL(document, allowingReadAccessTo: url.deletingLastPathComponent())
          videoDocuments.append(document); webVideos.append(web)
        } catch { statusLabel.stringValue = "動画を表示できません: " + error.localizedDescription; return }
        video = web
      } else {
        let player = AVPlayer(url: url)
        player.isMuted = false
        let native = ScrollThroughPlayerView()
        native.player = player; native.controlsStyle = .inline
        players.append(player); video = native
      }
      video.translatesAutoresizingMaskIntoConstraints = false
      videoViews.append(video)
      // The video keeps 16:9 inside a box as tall as the column has room for.
      let frame = NSView()
      frame.translatesAutoresizingMaskIntoConstraints = false
      frame.addSubview(video)
      group.addArrangedSubview(frame)
      let span = richScroll.frame.width - 24
      let tall = frame.heightAnchor.constraint(equalToConstant: ((span > 0 ? span : VideoLook.target) * 9 / 16).rounded(.down))
      let wide = video.widthAnchor.constraint(equalTo: frame.widthAnchor)
      // Weaker than the window keeping its size: a column wider than the
      // video can use leaves room beside it, it does not narrow the window.
      wide.priority = NSLayoutConstraint.Priority(rawValue: NSLayoutConstraint.Priority.windowSizeStayPut.rawValue - 10)
      NSLayoutConstraint.activate([
        frame.widthAnchor.constraint(equalTo: group.widthAnchor), tall,
        video.centerXAnchor.constraint(equalTo: frame.centerXAnchor), video.centerYAnchor.constraint(equalTo: frame.centerYAnchor),
        video.heightAnchor.constraint(equalTo: video.widthAnchor, multiplier: 9.0 / 16.0),
        video.widthAnchor.constraint(lessThanOrEqualTo: frame.widthAnchor), video.heightAnchor.constraint(lessThanOrEqualTo: frame.heightAnchor), wide,
      ])
      mediaFits[source] = MediaFit(view: frame, height: tall, floor: 120)
      let videoName = source.hasPrefix("/") ? (source as NSString).lastPathComponent : source
      let timeline = VideoSceneTimelineView(videoName: videoName)
      timeline.onSelectTime = { [weak self, weak video] seconds in
        guard let self, let video else { return }
        self.seekVideo(video, to: seconds)
      }
      timeline.onCommentsChanged = { [weak self] items in
        self?.receiveVideoComments(source, items)
      }
      timeline.onPopoverOpenChanged = { [weak self] open in
        self?.videoCommentPopoverOpen = open
      }
      if !videoOrder.contains(source) { videoOrder.append(source) }
      videoTimelines[ObjectIdentifier(video)] = timeline
      // The scene strip is one of the video's tools: under the column, in view
      // whatever the video's size.
      let under: NSStackView = mediaFooters[source] ?? group
      under.addArrangedSubview(timeline)
      // The comment button goes up into the tools row, at its right end, so
      // it is not squeezed between the status line and the scene strip.
      if let tools = mediaToolRows[source] {
        timeline.commentButton.removeFromSuperview()
        tools.addArrangedSubview(timeline.commentButton)
      }
      timeline.widthAnchor.constraint(equalTo: under.widthAnchor).isActive = true
      loadVideoScenes(url: url, into: timeline)
      selectTab(nil)
    } else if status == "rich_page", let path = message["path"] as? String {
      // The private copy is one file: it can read itself and nothing else on
      // disk. Links to other places open in the browser.
      fill(source, video: false)
      let url = URL(fileURLWithPath: path)
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = .nonPersistent()
      let choices = PageSelection()
      choices.receive = { [weak self] in self?.receivePageChoices(source, $0) }
      choices.choosable = { [weak self] in self?.pageChoosable[source] = $0 }
      pageHandlers.append(choices)
      configuration.userContentController.add(choices, name: "ikesuDecision")
      configuration.userContentController.addUserScript(WKUserScript(source: pageSelectionScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
      let commentHandler = PageCommentHandler()
      commentHandler.receive = { [weak self] msg in self?.receivePageCommentMessage(source, msg) }
      pageCommentHandlers.append(commentHandler)
      configuration.userContentController.add(commentHandler, name: "ikesuPageComment")
      configuration.userContentController.addUserScript(WKUserScript(source: pageCommentScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
      let web = WKWebView(frame: .zero, configuration: configuration)
      pageGuard.open = { [weak self] in _ = self?.openLink($0) }
      web.navigationDelegate = pageGuard
      web.allowsMagnification = true
      web.translatesAutoresizingMaskIntoConstraints = false
      let column = richScroll.frame.width - 24
      web.pageZoom = pageZoom(width: column > 0 ? column : VideoLook.target)
      web.loadFileURL(url, allowingReadAccessTo: url)
      pageViews.append(web)
      group.addArrangedSubview(web)
      let box = pageBox > 0 ? pageBox : hasVideo ? (column * 9 / 16).rounded(.down) : PageLook.floor
      let tall = web.heightAnchor.constraint(equalToConstant: box)
      NSLayoutConstraint.activate([web.widthAnchor.constraint(equalTo: group.widthAnchor), tall])
      mediaFits[source] = MediaFit(view: web, height: tall, floor: PageLook.floor)
      let commentModeBtn = PageCommentModeButton(webView: web)
      commentModeBtn.controlSize = .small; commentModeBtn.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
      commentModeBtn.setContentHuggingPriority(.required, for: .horizontal)
      commentModeBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
      pageCommentButtons[source] = commentModeBtn
      mediaToolRows[source]?.insertArrangedSubview(commentModeBtn, at: 0)
      if !pageOrder.contains(source) { pageOrder.append(source) }
      refreshPageStatusLabel(source)
    }
  }
  func loadRichImage(_ path: String, into stack: NSStackView, height: CGFloat = 160) {
    imageWork.addOperation { [weak self, weak stack] in
      do {
        let data = try readRegularImage(path, limit: 10 * 1024 * 1024)
        let bitmap = try richBitmap(data)
        DispatchQueue.main.async {
          guard let self, !self.closed, let stack else { return }
          if !self.richWarningShown {
            self.richWarningShown = true
            let hint = label("画像内の秘密は伏せ字になりません。", size: Look.small, color: .secondaryLabelColor, selectable: false)
            let videos = (self.spec.media_sources ?? []).filter(isVideoSource).count
            self.richStack.insertArrangedSubview(hint, at: min(videos, self.richStack.arrangedSubviews.count))
            self.richHint = hint
            self.refreshTabs()
          }
          let button = ImagePreviewButton(path: path, bitmap: bitmap, maxHeight: height)
          stack.addArrangedSubview(button)
          button.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        }
      } catch { DispatchQueue.main.async { if self?.closed == false { self?.statusLabel.stringValue = "画像を表示できません: \(error.localizedDescription)" } } }
    }
  }

  func loadVideoScenes(url: URL, into timeline: VideoSceneTimelineView) {
    imageWork.addOperation { [weak self, weak timeline] in
      guard let self, !self.closed else { return }
      let scenes = VideoSceneExtractor.extract(videoURL: url) { proc in
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          if self.closed {
            if proc.isRunning { proc.terminate() }
          } else {
            self.sceneProcesses.append(proc)
          }
        }
      }
      DispatchQueue.main.async {
        guard !self.closed, let timeline else { return }
        timeline.setScenes(scenes)
      }
    }
  }
}

// MARK: - Video Scene Timeline (yunomi-style meaningful scene-change thumbnails)

struct VideoSceneItem {
  let time: Double
  let image: NSImage
}

enum VideoSceneExtractor {
  static func formatTimestamp(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded(.down)))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
      return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%d:%02d", m, s)
  }

  static func parseShowinfoTimestamps(_ stderr: String) -> [Double] {
    guard let re = try? NSRegularExpression(pattern: #"pts_time:([0-9]+(?:\.[0-9]+)?)"#) else { return [] }
    let ns = stderr as NSString
    let matches = re.matches(in: stderr, range: NSRange(location: 0, length: ns.length))
    return matches.compactMap { m in
      guard m.numberOfRanges > 1 else { return nil }
      return Double(ns.substring(with: m.range(at: 1)))
    }
  }

  /// Stabilization filter (inspired by kazuph/yunomi):
  /// - Always preserves frame 0 if present.
  /// - Collapses rapid bursts of scene hits within `minGap` seconds, keeping the
  ///   last (stabilized) frame of each burst.
  /// - Caps long videos to `maxCount` evenly-spaced representative scenes.
  static func stabilize<T>(_ items: [(time: Double, value: T)], minGap: Double = 0.4, maxCount: Int = 60) -> [(time: Double, value: T)] {
    guard !items.isEmpty else { return [] }
    let sorted = items.sorted { $0.time < $1.time }
    var collapsed: [(time: Double, value: T)] = []
    for item in sorted {
      if let last = collapsed.last {
        if last.time == 0 && item.time > 0 && item.time < minGap {
          // Keep frame 0 intact and skip immediate jitter right after t=0.
          continue
        }
        if item.time - last.time < minGap {
          // Keep the later (stabilized) frame in the burst.
          collapsed[collapsed.count - 1] = item
          continue
        }
      }
      collapsed.append(item)
    }
    guard collapsed.count > maxCount, maxCount >= 2 else { return collapsed }
    var sampled: [(time: Double, value: T)] = []
    sampled.reserveCapacity(maxCount)
    let step = Double(collapsed.count - 1) / Double(maxCount - 1)
    for i in 0..<maxCount {
      let idx = min(collapsed.count - 1, Int((Double(i) * step).rounded()))
      sampled.append(collapsed[idx])
    }
    return sampled
  }

  static func findFFmpegPath() -> String? {
    let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
    for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
      return path
    }
    if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
      for dir in pathEnv.split(separator: ":") {
        let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("ffmpeg").path
        if FileManager.default.isExecutableFile(atPath: candidate) {
          return candidate
        }
      }
    }
    return nil
  }

  static func extract(videoURL: URL, registerProcess: @escaping (Process) -> Void) -> [VideoSceneItem] {
    if let ffmpeg = findFFmpegPath() {
      let items = extractWithFFmpeg(ffmpeg: ffmpeg, videoURL: videoURL, registerProcess: registerProcess)
      if !items.isEmpty { return items }
    }
    return extractWithAVFoundation(videoURL: videoURL)
  }

  private static func runFFmpeg(_ ffmpeg: String, args: [String], registerProcess: (Process) -> Void) -> (Int32, String) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: ffmpeg)
    proc.arguments = args
    proc.qualityOfService = .utility
    let errPipe = Pipe()
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = errPipe
    registerProcess(proc)
    do {
      try proc.run()
    } catch {
      return (-1, "")
    }
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return (proc.terminationStatus, String(data: errData, encoding: .utf8) ?? "")
  }

  private static func extractWithFFmpeg(ffmpeg: String, videoURL: URL, registerProcess: (Process) -> Void) -> [VideoSceneItem] {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("ikesu-video-scenes-\(UUID().uuidString)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
      return []
    }
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    var raw: [(time: Double, value: NSImage)] = []

    // 1. Always capture opening frame (t = 0)
    let firstPath = tmpDir.appendingPathComponent("first.jpg").path
    _ = runFFmpeg(ffmpeg, args: [
      "-hide_banner", "-y", "-i", videoURL.path,
      "-vframes", "1", "-vf", "scale=200:-1", "-q:v", "4", firstPath
    ], registerProcess: registerProcess)
    if let img = NSImage(contentsOfFile: firstPath) {
      raw.append((0.0, img))
    }

    // 2. Scene-change detection using yunomi's -fps_mode vfr + select='gt(scene,T)',showinfo
    let pattern = tmpDir.appendingPathComponent("scene_%04d.jpg").path
    var stderr = ""
    for threshold in ["0.05", "0.01"] {
      // Clear previous attempt files if retrying
      if let old = try? FileManager.default.contentsOfDirectory(atPath: tmpDir.path) {
        for f in old where f.hasPrefix("scene_") {
          try? FileManager.default.removeItem(at: tmpDir.appendingPathComponent(f))
        }
      }
      let (_, errOut) = runFFmpeg(ffmpeg, args: [
        "-hide_banner", "-y", "-i", videoURL.path,
        "-vf", "select='gt(scene,\(threshold))',showinfo,scale=200:-1",
        "-fps_mode", "vfr", "-q:v", "5", pattern
      ], registerProcess: registerProcess)
      stderr = errOut
      let files = ((try? FileManager.default.contentsOfDirectory(atPath: tmpDir.path)) ?? [])
        .filter { $0.hasPrefix("scene_") && $0.hasSuffix(".jpg") }
        .sorted()
      if !files.isEmpty {
        let timestamps = parseShowinfoTimestamps(stderr)
        for (idx, name) in files.enumerated() {
          let fpath = tmpDir.appendingPathComponent(name).path
          if let img = NSImage(contentsOfFile: fpath) {
            let t = idx < timestamps.count ? timestamps[idx] : Double(idx + 1)
            raw.append((t, img))
          }
        }
        break
      }
    }

    return stabilize(raw).map { VideoSceneItem(time: $0.time, image: $0.value) }
  }

  private static func extractWithAVFoundation(videoURL: URL) -> [VideoSceneItem] {
    let asset = AVURLAsset(url: videoURL)
    let duration = CMTimeGetSeconds(asset.duration)
    guard duration.isFinite, duration > 0 else { return [] }
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 200, height: 120)
    let count = min(12, max(2, Int(duration / 5) + 1))
    var out: [VideoSceneItem] = []
    for i in 0..<count {
      let t = (duration * Double(i)) / Double(max(1, count - 1))
      let cm = CMTime(seconds: min(t, max(0, duration - 0.05)), preferredTimescale: 600)
      if let cg = try? generator.copyCGImage(at: cm, actualTime: nil) {
        out.append(VideoSceneItem(time: t, image: NSImage(cgImage: cg, size: .zero)))
      }
    }
    return out
  }
}

final class HorizontalTimelineScrollView: NSScrollView {
  override func scrollWheel(with event: NSEvent) {
    // Forward vertical-dominant scroll gestures to the outer media column
    // so stacked videos remain easy to scroll past.
    if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let outer = enclosingScrollView {
      outer.scrollWheel(with: event)
      return
    }
    super.scrollWheel(with: event)
  }
}

final class VideoSceneThumbButton: NSView {
  let index: Int
  let timestamp: Double
  var onClick: ((Int) -> Void)?
  var onDoubleClick: ((Int) -> Void)?

  private let thumbFrame = NSView()
  private let imageView = NSImageView()
  private let commentBadge = NSTextField(labelWithString: "💬")
  private let timeLabel = NSTextField(labelWithString: "")
  private var tracking: NSTrackingArea?
  private var hovering = false { didSet { refreshAppearance() } }

  var selected = false {
    didSet { refreshAppearance() }
  }

  var commentText: String? {
    didSet {
      let has = !(commentText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      commentBadge.isHidden = !has
      if has, let text = commentText {
        toolTip = "\(timeLabel.stringValue) — \(text)\n（ダブルクリックで編集）"
      } else {
        toolTip = "\(timeLabel.stringValue) へ移動（ダブルクリックでコメント）"
      }
    }
  }

  init(index: Int, item: VideoSceneItem) {
    self.index = index
    self.timestamp = item.time
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false

    thumbFrame.wantsLayer = true
    thumbFrame.layer?.cornerRadius = 5
    thumbFrame.layer?.masksToBounds = true
    thumbFrame.layer?.borderWidth = 2
    thumbFrame.translatesAutoresizingMaskIntoConstraints = false

    imageView.image = item.image
    imageView.imageScaling = .scaleProportionallyUpOrDown
    imageView.translatesAutoresizingMaskIntoConstraints = false
    thumbFrame.addSubview(imageView)

    commentBadge.font = NSFont.systemFont(ofSize: 10)
    commentBadge.alignment = .center
    commentBadge.wantsLayer = true
    commentBadge.layer?.cornerRadius = 8
    commentBadge.layer?.backgroundColor = Look.accent.cgColor
    commentBadge.translatesAutoresizingMaskIntoConstraints = false
    commentBadge.isHidden = true
    thumbFrame.addSubview(commentBadge)

    timeLabel.stringValue = VideoSceneExtractor.formatTimestamp(item.time)
    timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    timeLabel.textColor = .secondaryLabelColor
    timeLabel.alignment = .center
    timeLabel.translatesAutoresizingMaskIntoConstraints = false

    addSubview(thumbFrame)
    addSubview(timeLabel)

    NSLayoutConstraint.activate([
      thumbFrame.topAnchor.constraint(equalTo: topAnchor),
      thumbFrame.leadingAnchor.constraint(equalTo: leadingAnchor),
      thumbFrame.trailingAnchor.constraint(equalTo: trailingAnchor),
      thumbFrame.widthAnchor.constraint(equalToConstant: 108),
      thumbFrame.heightAnchor.constraint(equalToConstant: 61),

      imageView.topAnchor.constraint(equalTo: thumbFrame.topAnchor),
      imageView.bottomAnchor.constraint(equalTo: thumbFrame.bottomAnchor),
      imageView.leadingAnchor.constraint(equalTo: thumbFrame.leadingAnchor),
      imageView.trailingAnchor.constraint(equalTo: thumbFrame.trailingAnchor),

      commentBadge.topAnchor.constraint(equalTo: thumbFrame.topAnchor, constant: 3),
      commentBadge.trailingAnchor.constraint(equalTo: thumbFrame.trailingAnchor, constant: -3),
      commentBadge.widthAnchor.constraint(equalToConstant: 18),
      commentBadge.heightAnchor.constraint(equalToConstant: 16),

      timeLabel.topAnchor.constraint(equalTo: thumbFrame.bottomAnchor, constant: 3),
      timeLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
      timeLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
      timeLabel.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])

    toolTip = "\(timeLabel.stringValue) へ移動（ダブルクリックでコメント）"
    refreshAppearance()
  }

  required init?(coder: NSCoder) { fatalError() }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  override func mouseEntered(with event: NSEvent) { hovering = true }
  override func mouseExited(with event: NSEvent) { hovering = false }
  override func mouseDown(with event: NSEvent) {
    onClick?(index)
    if event.clickCount == 2 {
      onDoubleClick?(index)
    }
  }

  private func refreshAppearance() {
    timeLabel.textColor = selected ? Look.accent : .secondaryLabelColor
    effectiveAppearance.performAsCurrentDrawingAppearance {
      commentBadge.layer?.backgroundColor = Look.accent.cgColor
      if selected {
        thumbFrame.layer?.borderColor = Look.accent.cgColor
        thumbFrame.layer?.borderWidth = 2.5
      } else if hovering {
        thumbFrame.layer?.borderColor = Look.accent.withAlphaComponent(0.55).cgColor
        thumbFrame.layer?.borderWidth = 2
      } else {
        thumbFrame.layer?.borderColor = NSColor.separatorColor.cgColor
        thumbFrame.layer?.borderWidth = 1
      }
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refreshAppearance()
  }
}

struct VideoSceneComment: Equatable {
  let videoName: String
  let time: Double
  let comment: String
}

enum VideoSceneCommentFormatter {
  static func format(comments: [VideoSceneComment]) -> String {
    guard !comments.isEmpty else { return "" }
    var byVideo: [(name: String, items: [VideoSceneComment])] = []
    for c in comments {
      if let idx = byVideo.firstIndex(where: { $0.name == c.videoName }) {
        byVideo[idx].items.append(c)
      } else {
        byVideo.append((c.videoName, [c]))
      }
    }
    var lines: [String] = []
    let header = comments.count == 1 ? "[動画タイムラインコメント]" : "[動画タイムラインコメント (\(comments.count)件)]"
    lines.append(header)
    for group in byVideo {
      if !group.name.isEmpty {
        lines.append("対象動画: \(group.name)")
      }
      for item in group.items.sorted(by: { $0.time < $1.time }) {
        let ts = VideoSceneExtractor.formatTimestamp(item.time)
        let text = item.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append("- \(ts): \(text)")
      }
    }
    return lines.joined(separator: "\n")
  }
}

private final class VideoCommentTextView: NSTextView {
  var onSave: (() -> Void)?
  var onCancel: (() -> Void)?

  override func keyDown(with event: NSEvent) {
    if !hasMarkedText() {
      let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      if event.keyCode == 53 && flags.isEmpty {
        onCancel?()
        return
      }
      if (event.keyCode == 36 || event.keyCode == 76) && flags.contains(.command) {
        onSave?()
        return
      }
    }
    super.keyDown(with: event)
  }
}

private final class VideoSceneCommentPopoverVC: NSViewController {
  private let videoName: String
  private let item: VideoSceneItem
  private let initialComment: String
  var onSave: ((String) -> Void)?
  var onDelete: (() -> Void)?
  var onCancel: (() -> Void)?

  private let textView = VideoCommentTextView()

  init(videoName: String, item: VideoSceneItem, initialComment: String) {
    self.videoName = videoName
    self.item = item
    self.initialComment = initialComment
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 200))
    let ts = VideoSceneExtractor.formatTimestamp(item.time)

    let thumb = NSImageView(image: item.image)
    thumb.imageScaling = .scaleProportionallyUpOrDown
    thumb.wantsLayer = true
    thumb.layer?.cornerRadius = 4
    thumb.layer?.masksToBounds = true
    thumb.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      thumb.widthAnchor.constraint(equalToConstant: 88),
      thumb.heightAnchor.constraint(equalToConstant: 50),
    ])

    let heading = NSTextField(labelWithString: "\(videoName.isEmpty ? "動画" : videoName) · \(ts)")
    heading.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    heading.lineBreakMode = .byTruncatingMiddle

    let hint = NSTextField(labelWithString: "このシーンへの指摘・コメントを入力 (⌘↩ で保存)")
    hint.font = NSFont.systemFont(ofSize: 11)
    hint.textColor = .secondaryLabelColor

    let titleStack = NSStackView(views: [heading, hint])
    titleStack.orientation = .vertical
    titleStack.alignment = .leading
    titleStack.spacing = 2

    let headerRow = NSStackView(views: [thumb, titleStack])
    headerRow.orientation = .horizontal
    headerRow.alignment = .centerY
    headerRow.spacing = 10

    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.borderType = .bezelBorder
    scroll.translatesAutoresizingMaskIntoConstraints = false

    textView.isRichText = false
    textView.font = NSFont.systemFont(ofSize: 12.5)
    textView.string = initialComment
    textView.textContainerInset = NSSize(width: 6, height: 6)
    textView.isVerticallyResizable = true
    textView.isHorizontallyResizable = false
    textView.autoresizingMask = [.width]
    textView.textContainer?.widthTracksTextView = true
    textView.onSave = { [weak self] in self?.saveTapped() }
    textView.onCancel = { [weak self] in self?.cancelTapped() }
    scroll.documentView = textView

    let cancelBtn = NSButton(title: "キャンセル", target: self, action: #selector(cancelTapped))
    cancelBtn.bezelStyle = .rounded

    let saveBtn = NSButton(title: "保存 ⌘↩", target: self, action: #selector(saveTapped))
    saveBtn.bezelStyle = .rounded
    saveBtn.bezelColor = Look.accent

    var buttonViews: [NSView] = []
    if !initialComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      let delBtn = NSButton(title: "削除", target: self, action: #selector(deleteTapped))
      delBtn.bezelStyle = .rounded
      buttonViews.append(delBtn)
    }
    buttonViews.append(contentsOf: [NSView(), cancelBtn, saveBtn])

    let btnRow = NSStackView(views: buttonViews)
    btnRow.orientation = .horizontal
    btnRow.alignment = .centerY
    btnRow.spacing = 8

    let stack = NSStackView(views: [headerRow, scroll, btnRow])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(stack)

    NSLayoutConstraint.activate([
      root.widthAnchor.constraint(equalToConstant: 340),
      stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
      stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
      stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
      headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
      scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
      scroll.heightAnchor.constraint(equalToConstant: 72),
      btnRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
    ])

    self.view = root
  }

  override func viewDidAppear() {
    super.viewDidAppear()
    view.window?.makeFirstResponder(textView)
  }

  @objc private func saveTapped() {
    let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty {
      onDelete?()
    } else {
      onSave?(text)
    }
  }

  @objc private func deleteTapped() { onDelete?() }
  @objc private func cancelTapped() { onCancel?() }
}

final class VideoSceneTimelineView: NSView, NSPopoverDelegate {
  let videoName: String
  var onSelectTime: ((Double) -> Void)?
  var onCommentsChanged: (([VideoSceneComment]) -> Void)?
  var onPopoverOpenChanged: ((Bool) -> Void)?
  private(set) var scenes: [VideoSceneItem] = []
  private(set) var selectedIndex: Int?
  private(set) var commentsByIndex: [Int: String] = [:]

  private let loadingSpinner = NSProgressIndicator()
  private let statusLabel = NSTextField(labelWithString: "シーン変化を抽出中…")
  let commentButton = FirstClickButton(title: "💬 コメント", target: nil, action: nil)
  private let scrollView = HorizontalTimelineScrollView()
  private let stripStack = NSStackView()
  private var buttons: [VideoSceneThumbButton] = []
  private var commentPopover: NSPopover?

  init(videoName: String = "") {
    self.videoName = videoName
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false

    loadingSpinner.style = .spinning
    loadingSpinner.controlSize = .small
    loadingSpinner.isDisplayedWhenStopped = false
    loadingSpinner.translatesAutoresizingMaskIntoConstraints = false
    loadingSpinner.startAnimation(nil)

    statusLabel.font = NSFont.systemFont(ofSize: 11)
    statusLabel.textColor = .secondaryLabelColor
    statusLabel.lineBreakMode = .byTruncatingTail
    statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    statusLabel.translatesAutoresizingMaskIntoConstraints = false

    commentButton.bezelStyle = .rounded
    commentButton.controlSize = .small
    commentButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
    commentButton.target = self
    commentButton.action = #selector(openCommentForSelected)
    commentButton.isHidden = true
    commentButton.setContentHuggingPriority(.required, for: .horizontal)
    commentButton.setContentCompressionResistancePriority(.required, for: .horizontal)

    let headerRow = NSStackView(views: [loadingSpinner, statusLabel, NSView(), commentButton])
    headerRow.orientation = .horizontal
    headerRow.alignment = .centerY
    headerRow.spacing = 8
    headerRow.translatesAutoresizingMaskIntoConstraints = false

    stripStack.orientation = .horizontal
    stripStack.alignment = .top
    stripStack.spacing = 6
    stripStack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
    stripStack.translatesAutoresizingMaskIntoConstraints = false

    let docView = NSView()
    docView.translatesAutoresizingMaskIntoConstraints = false
    docView.addSubview(stripStack)
    NSLayoutConstraint.activate([
      stripStack.topAnchor.constraint(equalTo: docView.topAnchor),
      stripStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
      stripStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
      stripStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
    ])

    scrollView.translatesAutoresizingMaskIntoConstraints = false
    scrollView.hasHorizontalScroller = true
    scrollView.hasVerticalScroller = false
    scrollView.autohidesScrollers = true
    scrollView.drawsBackground = false
    scrollView.documentView = docView
    scrollView.isHidden = true

    addSubview(headerRow)
    addSubview(scrollView)

    NSLayoutConstraint.activate([
      headerRow.topAnchor.constraint(equalTo: topAnchor),
      headerRow.leadingAnchor.constraint(equalTo: leadingAnchor),
      headerRow.trailingAnchor.constraint(equalTo: trailingAnchor),

      scrollView.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 4),
      scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
      scrollView.heightAnchor.constraint(equalToConstant: 86),
    ])
  }

  required init?(coder: NSCoder) { fatalError() }

  func setScenes(_ newScenes: [VideoSceneItem]) {
    loadingSpinner.stopAnimation(nil)
    loadingSpinner.isHidden = true
    scenes = newScenes
    commentsByIndex.removeAll()
    for view in stripStack.arrangedSubviews {
      stripStack.removeArrangedSubview(view)
      view.removeFromSuperview()
    }
    buttons.removeAll()
    selectedIndex = nil

    if newScenes.isEmpty {
      statusLabel.stringValue = "シーン変化サムネイルを取得できませんでした"
      commentButton.isHidden = true
      scrollView.isHidden = true
      return
    }

    scrollView.isHidden = false
    commentButton.isHidden = false
    for (idx, item) in newScenes.enumerated() {
      let btn = VideoSceneThumbButton(index: idx, item: item)
      btn.onClick = { [weak self] clicked in
        self?.selectIndex(clicked, notify: true)
      }
      btn.onDoubleClick = { [weak self] clicked in
        self?.selectIndex(clicked, notify: true)
        self?.openCommentEditor(for: clicked)
      }
      buttons.append(btn)
      stripStack.addArrangedSubview(btn)
    }
    selectIndex(0, notify: false)
    refreshHeader()
  }

  func setComment(_ text: String?, for index: Int) {
    guard scenes.indices.contains(index) else { return }
    let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      commentsByIndex.removeValue(forKey: index)
      if buttons.indices.contains(index) { buttons[index].commentText = nil }
    } else {
      commentsByIndex[index] = trimmed
      if buttons.indices.contains(index) { buttons[index].commentText = trimmed }
    }
    refreshHeader()
    let items = commentsByIndex.keys.sorted().compactMap { idx -> VideoSceneComment? in
      guard scenes.indices.contains(idx), let comment = commentsByIndex[idx] else { return nil }
      return VideoSceneComment(videoName: videoName, time: scenes[idx].time, comment: comment)
    }
    onCommentsChanged?(items)
  }

  func selectIndex(_ index: Int, notify: Bool) {
    guard scenes.indices.contains(index) else { return }
    selectedIndex = index
    for (i, btn) in buttons.enumerated() {
      btn.selected = (i == index)
    }
    if buttons.indices.contains(index) {
      buttons[index].scrollToVisible(buttons[index].bounds.insetBy(dx: -12, dy: 0))
    }
    refreshHeader()
    if notify {
      onSelectTime?(scenes[index].time)
    }
  }

  @discardableResult
  func step(_ delta: Int) -> Bool {
    guard !scenes.isEmpty else { return false }
    let current = selectedIndex ?? 0
    let next = max(0, min(scenes.count - 1, current + delta))
    selectIndex(next, notify: true)
    return true
  }

  @objc private func openCommentForSelected() {
    guard let idx = selectedIndex ?? (scenes.isEmpty ? nil : 0) else { return }
    openCommentEditor(for: idx)
  }

  private func openCommentEditor(for index: Int) {
    guard scenes.indices.contains(index), buttons.indices.contains(index) else { return }
    if let prev = commentPopover {
      prev.animates = false
      prev.close()
    }
    let popover = NSPopover()
    popover.behavior = .transient
    popover.delegate = self

    let vc = VideoSceneCommentPopoverVC(
      videoName: videoName,
      item: scenes[index],
      initialComment: commentsByIndex[index] ?? ""
    )
    let closeThis: () -> Void = { [weak self, weak popover] in
      guard let popover else { return }
      popover.close()
      if self?.commentPopover === popover {
        self?.commentPopover = nil
        self?.onPopoverOpenChanged?(false)
      }
    }
    vc.onSave = { [weak self] text in
      self?.setComment(text, for: index)
      closeThis()
    }
    vc.onDelete = { [weak self] in
      self?.setComment(nil, for: index)
      closeThis()
    }
    vc.onCancel = { closeThis() }

    popover.contentViewController = vc
    commentPopover = popover
    onPopoverOpenChanged?(true)
    let anchor = buttons[index]
    popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
  }

  func popoverDidClose(_ notification: Notification) {
    if let closed = notification.object as? NSPopover, closed !== commentPopover {
      return
    }
    commentPopover = nil
    onPopoverOpenChanged?(false)
  }

  private func refreshHeader() {
    guard !scenes.isEmpty else { return }
    let commentPart = commentsByIndex.isEmpty ? "" : " · コメント \(commentsByIndex.count) 件"
    statusLabel.stringValue = "シーン変化 \(scenes.count) 件\(commentPart)（←/→ で移動）"
    if let idx = selectedIndex, scenes.indices.contains(idx) {
      let ts = VideoSceneExtractor.formatTimestamp(scenes[idx].time)
      if commentsByIndex[idx] != nil {
        commentButton.title = "💬 \(ts) を編集"
        commentButton.bezelColor = Look.accent
      } else {
        commentButton.title = "💬 \(ts) にコメント"
        commentButton.bezelColor = nil
      }
    }
  }
}

// MARK: - Embedded HTML Figma-Style Comments

struct DialogPageComment: Equatable {
  let id: String
  let pageName: String
  let quote: String
  let heading: String?
  let selector: String?
  let pageX: Double?
  let pageY: Double?
  let comment: String
}

enum DialogPageCommentFormatter {
  static func format(comments: [DialogPageComment]) -> String {
    guard !comments.isEmpty else { return "" }
    if comments.count == 1 {
      return formatSingle(comments[0])
    }
    return formatBatch(comments)
  }

  private static func formatSingle(_ item: DialogPageComment) -> String {
    var lines: [String] = ["[ブラウザレビューコメント]"]
    if !item.pageName.isEmpty { lines.append("対象ページ: \(item.pageName)") }
    if let loc = locationText(heading: item.heading, selector: item.selector) {
      lines.append("箇所: \(loc)")
    }
    appendQuoteOrCoord(item, to: &lines)
    lines.append("コメント:")
    lines.append(item.comment.trimmingCharacters(in: .whitespacesAndNewlines))
    return lines.joined(separator: "\n")
  }

  private static func formatBatch(_ items: [DialogPageComment]) -> String {
    var lines: [String] = ["[ブラウザレビューコメント (\(items.count)件)]"]
    let uniquePages = Set(items.map(\.pageName))
    let sharedPage = uniquePages.count == 1
    if sharedPage, let first = items.first, !first.pageName.isEmpty {
      lines.append("対象ページ: \(first.pageName)")
    }
    for (idx, item) in items.enumerated() {
      lines.append("")
      let label = locationText(heading: item.heading, selector: item.selector) ?? "コメント \(idx + 1)"
      lines.append("### \(idx + 1). \(label)")
      if !sharedPage, !item.pageName.isEmpty {
        lines.append("対象ページ: \(item.pageName)")
      }
      appendQuoteOrCoord(item, to: &lines)
      lines.append("コメント:")
      lines.append(item.comment.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return lines.joined(separator: "\n")
  }

  private static func locationText(heading: String?, selector: String?) -> String? {
    let h = heading?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let s = selector?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    switch (h.isEmpty, s.isEmpty) {
    case (false, false): return "\(h) (\(s))"
    case (false, true): return h
    case (true, false): return s
    case (true, true): return nil
    }
  }

  private static func appendQuoteOrCoord(_ item: DialogPageComment, to lines: inout [String]) {
    let trimmed = item.quote.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
      lines.append("選択箇所:")
      for line in trimmed.components(separatedBy: .newlines) {
        lines.append("> \(line)")
      }
    } else if let px = item.pageX, let py = item.pageY {
      lines.append("座標: (\(Int(px.rounded())), \(Int(py.rounded())))")
    }
  }
}

final class PageCommentHandler: NSObject, WKScriptMessageHandler {
  var receive: ([String: Any]) -> Void = { _ in }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
    receive(body)
  }
}

final class PageCommentModeButton: NSButton {
  weak var webView: WKWebView?
  private var commentModeOn = false
  private var commentCount = 0

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  init(webView: WKWebView) {
    self.webView = webView
    super.init(frame: .zero)
    bezelStyle = .rounded
    target = self
    action = #selector(toggleMode)
    toolTip = "ON にすると、ページ上の好きな場所をクリックして複数箇所にピン留めコメントできます。OFF でもテキスト選択から引用・コメントできます。"
    refreshTitle()
  }

  required init?(coder: NSCoder) { fatalError() }

  func updateCount(_ count: Int) {
    commentCount = count
    refreshTitle()
  }

  @objc private func toggleMode() {
    commentModeOn.toggle()
    refreshTitle()
    let flag = commentModeOn ? "true" : "false"
    webView?.evaluateJavaScript("window.__ikesuSetPageCommentMode && window.__ikesuSetPageCommentMode(\(flag))", completionHandler: nil)
  }

  private func refreshTitle() {
    let suffix = commentCount > 0 ? " (\(commentCount))" : ""
    if commentModeOn {
      title = "💬 コメント中\(suffix)"
      bezelColor = Look.accent
    } else {
      title = "💬 コメント\(suffix)"
      bezelColor = nil
    }
  }
}

// Figma-style comment overlay injected into embedded HTML pages.
// Coexists cleanly with pageSelectionScript (ikesuDecision):
// - Always offers a floating "💬 コメント" / "📋 入力欄に引用" bar on text selection.
// - When Comment Mode is ON, clicking any location opens an inline comment composer and
//   places numbered pins that persist until the decision is submitted.
let pageCommentScript = #"""
(function(){
  if (window.__ikesuPageCommentInit) return;
  window.__ikesuPageCommentInit = true;

  var commentMode = false;
  var comments = [];
  var activeComposer = null;
  var activeViewPinId = null;

  var style = document.createElement('style');
  style.textContent = [
    '#__ikesu-comment-layer { position: absolute; top: 0; left: 0; width: 0; height: 0; z-index: 2147483640; font-family: -apple-system, BlinkMacSystemFont, "Hiragino Sans", sans-serif; }',
    '#__ikesu-comment-layer * { box-sizing: border-box; }',
    'body.__ikesu-comment-mode-on, body.__ikesu-comment-mode-on * { cursor: crosshair !important; }',
    '.__ikesu-c-pill { position: absolute; display: flex; gap: 4px; padding: 4px; background: #1e2230; color: #e6edf3; border: 1px solid #3b4261; border-radius: 8px; box-shadow: 0 6px 20px rgba(0,0,0,0.35); z-index: 2147483645; white-space: nowrap; }',
    '.__ikesu-c-pill button { border: 0; background: #2d344a; color: #e6edf3; font-size: 12px; font-weight: 600; padding: 4px 8px; border-radius: 5px; cursor: pointer !important; }',
    '.__ikesu-c-pill button:hover { background: #3b82f6; color: #fff; }',
    '.__ikesu-c-pin-wrap { position: absolute; transform: translate(-50%, -50%); z-index: 2147483642; }',
    '.__ikesu-c-pin-wrap.--open { z-index: 2147483646; }',
    '.__ikesu-c-pin { width: 26px; height: 26px; border-radius: 50% 50% 50% 4px; border: 2px solid #fff; background: #2563eb; color: #fff; font-size: 12px; font-weight: 700; display: flex; align-items: center; justify-content: center; cursor: pointer !important; box-shadow: 0 3px 10px rgba(0,0,0,0.35); padding: 0; }',
    '.__ikesu-c-pin:hover { transform: scale(1.1); background: #1d4ed8; }',
    '.__ikesu-c-bubble { position: absolute; top: 32px; left: 0; width: 300px; background: #1e2230; color: #e6edf3; border: 1px solid #3b4261; border-radius: 10px; padding: 10px; box-shadow: 0 10px 28px rgba(0,0,0,0.45); cursor: default !important; }',
    '.__ikesu-c-bubble.--left { left: auto; right: 0; }',
    '.__ikesu-c-meta { font-size: 11px; color: #9aa5ce; margin-bottom: 6px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }',
    '.__ikesu-c-quote { font-size: 11.5px; color: #c0caf5; background: #161821; border-left: 3px solid #3b82f6; padding: 5px 8px; border-radius: 0 4px 4px 0; margin-bottom: 8px; max-height: 54px; overflow: hidden; }',
    '.__ikesu-c-textarea { width: 100%; min-height: 64px; resize: vertical; background: #161821; color: #e6edf3; border: 1px solid #3b4261; border-radius: 6px; padding: 6px 8px; font-size: 12.5px; font-family: inherit; outline: none; cursor: text !important; }',
    '.__ikesu-c-textarea:focus { border-color: #3b82f6; }',
    '.__ikesu-c-actions { display: flex; justify-content: space-between; align-items: center; margin-top: 8px; gap: 6px; }',
    '.__ikesu-c-btn { border: 1px solid #3b4261; background: #2a3045; color: #e6edf3; font-size: 12px; padding: 4px 10px; border-radius: 6px; cursor: pointer !important; }',
    '.__ikesu-c-btn:hover { background: #363e59; }',
    '.__ikesu-c-btn.--primary { background: #2563eb; border-color: #2563eb; color: #fff; font-weight: 600; }',
    '.__ikesu-c-btn.--primary:hover { background: #1d4ed8; }',
    '.__ikesu-c-btn.--danger { background: #7f1d1d; border-color: #991b1b; color: #fecaca; }',
    '.__ikesu-c-text { font-size: 13px; line-height: 1.5; white-space: pre-wrap; word-break: break-word; margin-bottom: 8px; }'
  ].join('\n');
  (document.head || document.documentElement).appendChild(style);

  function ensureLayer() {
    var layer = document.getElementById('__ikesu-comment-layer');
    if (!layer) {
      layer = document.createElement('div');
      layer.id = '__ikesu-comment-layer';
      document.body.appendChild(layer);
    }
    return layer;
  }

  function post(payload) {
    try { window.webkit.messageHandlers.ikesuPageComment.postMessage(payload); } catch (e) {}
  }

  function notifyBubble(open) {
    post({ event: 'bubble', open: !!open });
  }

  function syncComments() {
    post({ event: 'comments', items: comments });
  }

  function clean(t, n) {
    return String(t == null ? '' : t).replace(/\s+/g, ' ').trim().slice(0, n || 260);
  }

  function nearestHeading(el) {
    var cur = el;
    while (cur && cur !== document.body) {
      var prev = cur.previousElementSibling;
      while (prev) {
        if (/^H[1-6]$/.test(prev.tagName)) return clean(prev.innerText, 80);
        prev = prev.previousElementSibling;
      }
      if (/^H[1-6]$/.test(cur.tagName)) return clean(cur.innerText, 80);
      cur = cur.parentElement;
    }
    return '';
  }

  function shortSelector(el) {
    if (!el || el.nodeType !== 1) return '';
    var parts = [];
    var cur = el;
    for (var depth = 0; cur && cur !== document.body && depth < 3; depth++) {
      var seg = cur.tagName.toLowerCase();
      if (cur.id) { seg += '#' + cur.id; parts.unshift(seg); break; }
      if (cur.className && typeof cur.className === 'string') {
        var cls = cur.className.trim().split(/\s+/).filter(function(c){ return c && c.indexOf('__ikesu') !== 0; })[0];
        if (cls) seg += '.' + cls;
      }
      parts.unshift(seg);
      cur = cur.parentElement;
    }
    return parts.join(' > ').slice(0, 80);
  }

  function removePill() {
    var old = document.getElementById('__ikesu-sel-pill');
    if (old) old.remove();
  }

  function closeComposer() {
    if (activeComposer) {
      activeComposer.remove();
      activeComposer = null;
      notifyBubble(false);
    }
  }

  function renderPins() {
    var layer = ensureLayer();
    layer.querySelectorAll('.__ikesu-c-pin-wrap').forEach(function(n){ n.remove(); });
    comments.forEach(function(item, idx) {
      var wrap = document.createElement('div');
      wrap.className = '__ikesu-c-pin-wrap' + (activeViewPinId === item.id ? ' --open' : '');
      wrap.style.left = item.pageX + 'px';
      wrap.style.top = item.pageY + 'px';

      var btn = document.createElement('button');
      btn.type = 'button';
      btn.className = '__ikesu-c-pin';
      btn.textContent = String(idx + 1);
      btn.title = item.comment;
      btn.addEventListener('click', function(ev) {
        ev.stopPropagation();
        ev.preventDefault();
        closeComposer();
        activeViewPinId = (activeViewPinId === item.id) ? null : item.id;
        renderPins();
      });
      wrap.appendChild(btn);

      if (activeViewPinId === item.id) {
        var bubble = document.createElement('div');
        bubble.className = '__ikesu-c-bubble' + (item.pageX > window.innerWidth * 0.55 ? ' --left' : '');
        bubble.addEventListener('click', function(ev){ ev.stopPropagation(); });

        var meta = document.createElement('div');
        meta.className = '__ikesu-c-meta';
        meta.textContent = '#' + (idx + 1) + (item.heading ? ' · ' + item.heading : (item.selector ? ' · ' + item.selector : ''));
        bubble.appendChild(meta);

        if (item.quote) {
          var q = document.createElement('div');
          q.className = '__ikesu-c-quote';
          q.textContent = item.quote;
          bubble.appendChild(q);
        }

        var body = document.createElement('div');
        body.className = '__ikesu-c-text';
        body.textContent = item.comment;
        bubble.appendChild(body);

        var actions = document.createElement('div');
        actions.className = '__ikesu-c-actions';
        var delBtn = document.createElement('button');
        delBtn.type = 'button';
        delBtn.className = '__ikesu-c-btn --danger';
        delBtn.textContent = '削除';
        delBtn.addEventListener('click', function(ev) {
          ev.stopPropagation();
          comments = comments.filter(function(c){ return c.id !== item.id; });
          activeViewPinId = null;
          renderPins();
          syncComments();
        });
        var closeBtn = document.createElement('button');
        closeBtn.type = 'button';
        closeBtn.className = '__ikesu-c-btn';
        closeBtn.textContent = '閉じる';
        closeBtn.addEventListener('click', function(ev) {
          ev.stopPropagation();
          activeViewPinId = null;
          renderPins();
        });
        actions.appendChild(delBtn);
        actions.appendChild(closeBtn);
        bubble.appendChild(actions);
        wrap.appendChild(bubble);
      }

      layer.appendChild(wrap);
    });
  }

  function openComposer(ctx) {
    removePill();
    closeComposer();
    activeViewPinId = null;
    renderPins();

    var layer = ensureLayer();
    var wrap = document.createElement('div');
    wrap.className = '__ikesu-c-pin-wrap --open';
    wrap.style.left = ctx.pageX + 'px';
    wrap.style.top = ctx.pageY + 'px';

    var pin = document.createElement('button');
    pin.type = 'button';
    pin.className = '__ikesu-c-pin';
    pin.textContent = '+';
    wrap.appendChild(pin);

    var bubble = document.createElement('div');
    bubble.className = '__ikesu-c-bubble' + (ctx.pageX > window.innerWidth * 0.55 ? ' --left' : '');
    bubble.addEventListener('click', function(ev){ ev.stopPropagation(); });

    var meta = document.createElement('div');
    meta.className = '__ikesu-c-meta';
    meta.textContent = (ctx.quote ? '選択箇所にコメント' : 'この位置にコメント') + (ctx.heading ? ' · ' + ctx.heading : (ctx.selector ? ' · ' + ctx.selector : ''));
    bubble.appendChild(meta);

    if (ctx.quote) {
      var q = document.createElement('div');
      q.className = '__ikesu-c-quote';
      q.textContent = ctx.quote;
      bubble.appendChild(q);
    }

    var ta = document.createElement('textarea');
    ta.className = '__ikesu-c-textarea';
    ta.placeholder = 'AIへのコメントを入力... (⌘↩ で追加)';
    bubble.appendChild(ta);

    function commit() {
      var text = ta.value.trim();
      if (!text) return;
      comments.push({
        id: 'c_' + Date.now() + '_' + Math.random().toString(36).slice(2, 6),
        quote: ctx.quote || '',
        heading: ctx.heading || '',
        selector: ctx.selector || '',
        pageX: Math.round(ctx.pageX),
        pageY: Math.round(ctx.pageY),
        comment: text
      });
      closeComposer();
      renderPins();
      syncComments();
    }

    ta.addEventListener('keydown', function(ev) {
      if (ev.isComposing) return;
      if (ev.key === 'Escape') {
        ev.preventDefault();
        ev.stopPropagation();
        closeComposer();
      } else if (ev.key === 'Enter' && ev.metaKey) {
        ev.preventDefault();
        ev.stopPropagation();
        commit();
      }
    });

    var actions = document.createElement('div');
    actions.className = '__ikesu-c-actions';
    var cancelBtn = document.createElement('button');
    cancelBtn.type = 'button';
    cancelBtn.className = '__ikesu-c-btn';
    cancelBtn.textContent = 'キャンセル';
    cancelBtn.addEventListener('click', function(ev){ ev.stopPropagation(); closeComposer(); });

    var addBtn = document.createElement('button');
    addBtn.type = 'button';
    addBtn.className = '__ikesu-c-btn --primary';
    addBtn.textContent = 'コメントを追加 ⌘↩';
    addBtn.addEventListener('click', function(ev){ ev.stopPropagation(); commit(); });

    actions.appendChild(cancelBtn);
    actions.appendChild(addBtn);
    bubble.appendChild(actions);
    wrap.appendChild(bubble);

    layer.appendChild(wrap);
    activeComposer = wrap;
    notifyBubble(true);
    setTimeout(function(){ ta.focus(); }, 20);
  }

  function showSelectionPill() {
    removePill();
    if (activeComposer) return;
    var sel = window.getSelection ? window.getSelection() : null;
    if (!sel || sel.isCollapsed || sel.rangeCount === 0) return;
    var anchor = sel.anchorNode ? (sel.anchorNode.nodeType === 1 ? sel.anchorNode : sel.anchorNode.parentElement) : null;
    if (anchor && anchor.closest && anchor.closest('#__ikesu-comment-layer')) return;
    var text = clean(sel.toString(), 400);
    if (!text) return;

    var rect = sel.getRangeAt(0).getBoundingClientRect();
    var pageX = rect.left + window.scrollX + Math.min(rect.width / 2, 120);
    var pageY = Math.max(8, rect.top + window.scrollY - 38);
    var ctx = {
      quote: text,
      heading: nearestHeading(anchor),
      selector: shortSelector(anchor),
      pageX: rect.left + window.scrollX + Math.min(rect.width, 160),
      pageY: rect.bottom + window.scrollY
    };

    var layer = ensureLayer();
    var pill = document.createElement('div');
    pill.id = '__ikesu-sel-pill';
    pill.className = '__ikesu-c-pill';
    pill.style.left = Math.max(8, Math.min(pageX, window.innerWidth - 230)) + 'px';
    pill.style.top = pageY + 'px';
    pill.addEventListener('mousedown', function(ev){ ev.preventDefault(); ev.stopPropagation(); });

    var cBtn = document.createElement('button');
    cBtn.type = 'button';
    cBtn.textContent = '💬 コメント';
    cBtn.addEventListener('click', function(ev) {
      ev.preventDefault();
      ev.stopPropagation();
      openComposer(ctx);
    });

    var qBtn = document.createElement('button');
    qBtn.type = 'button';
    qBtn.textContent = '📋 入力欄に引用';
    qBtn.addEventListener('click', function(ev) {
      ev.preventDefault();
      ev.stopPropagation();
      removePill();
      post({ event: 'quote', text: text });
    });

    pill.appendChild(cBtn);
    pill.appendChild(qBtn);
    layer.appendChild(pill);
  }

  document.addEventListener('mouseup', function(ev) {
    if (ev.target && ev.target.closest && ev.target.closest('#__ikesu-comment-layer')) return;
    setTimeout(showSelectionPill, 20);
  }, true);

  document.addEventListener('click', function(ev) {
    if (ev.target && ev.target.closest && ev.target.closest('#__ikesu-comment-layer')) return;
    if (!commentMode) {
      if (activeViewPinId) { activeViewPinId = null; renderPins(); }
      return;
    }
    var sel = window.getSelection ? window.getSelection() : null;
    var quote = (sel && !sel.isCollapsed) ? clean(sel.toString(), 400) : '';
    ev.preventDefault();
    ev.stopPropagation();
    openComposer({
      quote: quote,
      heading: nearestHeading(ev.target),
      selector: shortSelector(ev.target),
      pageX: ev.pageX,
      pageY: ev.pageY
    });
  }, true);

  window.__ikesuSetPageCommentMode = function(enabled) {
    commentMode = !!enabled;
    if (commentMode) {
      document.body.classList.add('__ikesu-comment-mode-on');
    } else {
      document.body.classList.remove('__ikesu-comment-mode-on');
      closeComposer();
    }
  };
})();
"""#
