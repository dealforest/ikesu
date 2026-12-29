import AppKit
import Foundation

// Consolidated single-window inbox for pending decisions.
// Shared by both `apps/mac-dialog-decisions` (mac-dialog) and `apps/mac-client` (Ikesu.app)
// so multiple pending asks appear as a selectable list on the left and detail/answer UI on the right.

private final class FlippedInboxView: NSView {
  override var isFlipped: Bool { true }
}

final class DecisionInboxRowView: NSView {
  let key: String
  var onSelect: ((String) -> Void)?

  private let accentBar = NSView()
  private let titleLabel = NSTextField(labelWithString: "")
  private let subtitleLabel = NSTextField(labelWithString: "")
  private let statusDot = NSView()
  private var tracking: NSTrackingArea?
  private var hovering = false { didSet { refreshAppearance() } }

  var selected = false {
    didSet {
      titleLabel.font = NSFont.systemFont(ofSize: 13, weight: selected ? .semibold : .medium)
      refreshAppearance()
    }
  }

  init(key: String) {
    self.key = key
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 8
    translatesAutoresizingMaskIntoConstraints = false

    accentBar.wantsLayer = true
    accentBar.layer?.cornerRadius = 1.5
    accentBar.translatesAutoresizingMaskIntoConstraints = false

    titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    titleLabel.textColor = .labelColor
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.maximumNumberOfLines = 2
    titleLabel.usesSingleLineMode = false
    titleLabel.cell?.wraps = true
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    subtitleLabel.font = NSFont.systemFont(ofSize: 11)
    subtitleLabel.textColor = .secondaryLabelColor
    subtitleLabel.lineBreakMode = .byTruncatingTail
    subtitleLabel.maximumNumberOfLines = 1
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

    statusDot.wantsLayer = true
    statusDot.layer?.cornerRadius = 4
    statusDot.translatesAutoresizingMaskIntoConstraints = false
    statusDot.isHidden = true

    let textStack = NSStackView(views: [titleLabel, subtitleLabel])
    textStack.orientation = .vertical
    textStack.alignment = .leading
    textStack.spacing = 3
    textStack.translatesAutoresizingMaskIntoConstraints = false

    addSubview(accentBar)
    addSubview(textStack)
    addSubview(statusDot)

    NSLayoutConstraint.activate([
      accentBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      accentBar.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      accentBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
      accentBar.widthAnchor.constraint(equalToConstant: 3),

      textStack.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 8),
      textStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
      textStack.trailingAnchor.constraint(equalTo: statusDot.leadingAnchor, constant: -6),

      statusDot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      statusDot.centerYAnchor.constraint(equalTo: centerYAnchor),
      statusDot.widthAnchor.constraint(equalToConstant: 8),
      statusDot.heightAnchor.constraint(equalToConstant: 8),
    ])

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

  func configure(controller: DialogController) {
    let spec = controller.spec
    let prefix: String
    switch spec.kind {
    case "command_guard", "tool_permission": prefix = "⚠️ "
    default: prefix = ""
    }
    let rawTitle = spec.title.isEmpty ? (spec.body ?? spec.window_title) : spec.title
    titleLabel.stringValue = prefix + rawTitle.replacingOccurrences(of: "\n", with: " ")

    let meta = [spec.machine, spec.location, spec.source]
      .compactMap { $0 }
      .filter { !$0.isEmpty }
      .joined(separator: " · ")
    subtitleLabel.stringValue = meta.isEmpty ? spec.window_title : meta
    subtitleLabel.isHidden = subtitleLabel.stringValue.isEmpty

    let hasDraft = !controller.checkedIds().isEmpty
      || !controller.currentText().isEmpty
      || !controller.attachments.isEmpty
    if controller.answerPending {
      statusDot.isHidden = false
      effectiveAppearance.performAsCurrentDrawingAppearance {
        statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
      }
      statusDot.toolTip = "回答を送信中"
    } else if hasDraft {
      statusDot.isHidden = false
      effectiveAppearance.performAsCurrentDrawingAppearance {
        statusDot.layer?.backgroundColor = Look.accent.cgColor
      }
      statusDot.toolTip = "下書きあり"
    } else {
      statusDot.isHidden = true
      statusDot.toolTip = nil
    }
  }

  private func refreshAppearance() {
    effectiveAppearance.performAsCurrentDrawingAppearance {
      accentBar.layer?.backgroundColor = selected ? Look.accent.cgColor : NSColor.clear.cgColor
      if selected {
        layer?.backgroundColor = Look.accent.withAlphaComponent(0.16).cgColor
      } else if hovering {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
      } else {
        layer?.backgroundColor = NSColor.clear.cgColor
      }
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refreshAppearance()
  }
}

/// Circular / pill count badge that centers its numeric label inside the
/// rounded background (a plain NSTextField forced taller than its font draws
/// text top-aligned, shifting the digit off-center inside the circle).
final class CountBadgeView: NSView {
  let label = NSTextField(labelWithString: "")

  var text: String {
    get { label.stringValue }
    set { label.stringValue = newValue }
  }

  init(diameter: CGFloat, fontSize: CGFloat = 11) {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = diameter / 2
    translatesAutoresizingMaskIntoConstraints = false

    label.font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
    label.textColor = .white
    label.alignment = .center
    label.lineBreakMode = .byClipping
    label.translatesAutoresizingMaskIntoConstraints = false
    label.setContentHuggingPriority(.required, for: .horizontal)
    label.setContentCompressionResistancePriority(.required, for: .horizontal)
    setContentHuggingPriority(.required, for: .horizontal)
    setContentCompressionResistancePriority(.required, for: .horizontal)
    addSubview(label)

    let preferredWidth = widthAnchor.constraint(equalToConstant: diameter)
    preferredWidth.priority = .defaultHigh
    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: diameter),
      widthAnchor.constraint(greaterThanOrEqualToConstant: diameter),
      preferredWidth,
      label.centerXAnchor.constraint(equalTo: centerXAnchor),
      label.centerYAnchor.constraint(equalTo: centerYAnchor),
      label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 3),
      label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -3),
    ])
    refreshAppearance()
  }

  required init?(coder: NSCoder) { fatalError() }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refreshAppearance()
  }

  private func refreshAppearance() {
    effectiveAppearance.performAsCurrentDrawingAppearance {
      layer?.backgroundColor = Look.accent.cgColor
    }
  }
}

final class DecisionInboxWindow: NSObject, NSWindowDelegate {
  static let sidebarWidth: CGFloat = 264

  struct Entry {
    let key: String
    let controller: DialogController
  }

  private(set) var entries: [Entry] = []
  private(set) var selectedKey: String?
  private var rowsByKey: [String: DecisionInboxRowView] = [:]

  let panel: KeyPanel
  private let sidebarContainer = NSView()
  private let headerTitleLabel = NSTextField(labelWithString: "判断待ち")
  let countBadge = CountBadgeView(diameter: 18)
  private let shortcutHintLabel = NSTextField(labelWithString: "⌘[ / ⌘]")
  private let listStack = NSStackView()
  private let listScroll = NSScrollView()
  private let divider = NSBox()
  private let detailContainer = NSView()
  private var mountedView: NSView?
  private var hasPositionedWindow = false
  // The list can be folded away so the decision takes the whole window.
  // Its switch is the sidebar icon at the left end of the title bar, lit
  // while the list is shown; folded, the number waiting stands beside it.
  let listToggle = FirstClickButton(title: "", target: nil, action: nil)
  let foldedCountBadge = CountBadgeView(diameter: 18)
  private(set) var listHidden = false
  private var listShown: [NSLayoutConstraint] = []
  private var listFolded: [NSLayoutConstraint] = []

  var onWindowShouldClose: (() -> Void)?
  var onSelectionChanged: ((String?) -> Void)?

  var isEmpty: Bool { entries.isEmpty }
  var count: Int { entries.count }
  var orderedKeys: [String] { entries.map(\.key) }
  var selectedController: DialogController? {
    guard let selectedKey else { return nil }
    return entries.first(where: { $0.key == selectedKey })?.controller
  }

  convenience override init() {
    self.init(panel: KeyPanel(
      contentRect: NSRect(x: 0, y: 0, width: Look.width + DecisionInboxWindow.sidebarWidth, height: Look.width * 0.65),
      styleMask: [.titled, .closable, .resizable],
      backing: .buffered,
      defer: false
    ))
  }

  init(panel: KeyPanel) {
    self.panel = panel
    super.init()
    panel.delegate = self
    panel.isReleasedWhenClosed = false
    panel.level = .normal
    panel.hidesOnDeactivate = false
    panel.isFloatingPanel = false
    panel.becomesKeyOnlyIfNeeded = false
    panel.collectionBehavior = [.moveToActiveSpace, .managed]
    panel.minSize = NSSize(width: 720 + DecisionInboxWindow.sidebarWidth, height: 340)
    buildLayout()
    buildListToggle()
  }

  private func buildListToggle() {
    listToggle.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: nil)
    listToggle.imagePosition = .imageOnly
    listToggle.bezelStyle = .accessoryBarAction
    listToggle.isBordered = false
    listToggle.refusesFirstResponder = true
    listToggle.focusRingType = .none
    listToggle.target = self
    listToggle.action = #selector(toggleList)
    listToggle.translatesAutoresizingMaskIntoConstraints = false
    foldedCountBadge.isHidden = true
    let holder = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 28))
    holder.addSubview(listToggle)
    holder.addSubview(foldedCountBadge)
    NSLayoutConstraint.activate([
      listToggle.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 6),
      listToggle.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
      listToggle.widthAnchor.constraint(equalToConstant: 28), listToggle.heightAnchor.constraint(equalToConstant: 24),
      foldedCountBadge.leadingAnchor.constraint(equalTo: listToggle.trailingAnchor, constant: 2),
      foldedCountBadge.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
    ])
    let bar = NSTitlebarAccessoryViewController()
    bar.view = holder
    bar.layoutAttribute = .leading
    panel.addTitlebarAccessoryViewController(bar)
    refreshListToggle()
  }

  // Folds the list away, or brings it back. The window keeps its size.
  @objc func toggleList() {
    listHidden.toggle()
    if listHidden {
      NSLayoutConstraint.deactivate(listShown)
      sidebarContainer.isHidden = true
      divider.isHidden = true
      NSLayoutConstraint.activate(listFolded)
    } else {
      NSLayoutConstraint.deactivate(listFolded)
      sidebarContainer.isHidden = false
      divider.isHidden = false
      NSLayoutConstraint.activate(listShown)
    }
    refreshListToggle()
    panel.contentView?.layoutSubtreeIfNeeded()
  }

  private func refreshListToggle() {
    let name = listHidden ? "判断待ちの一覧を表示" : "判断待ちの一覧を隠す"
    listToggle.contentTintColor = listHidden ? .secondaryLabelColor : .controlAccentColor
    listToggle.setAccessibilityLabel(name)
    listToggle.toolTip = listHidden
      ? "判断待ちの一覧を表示します。（⌘B）"
      : "左の判断待ちの一覧を畳んで、選んでいる判断待ちを窓いっぱいに広げます。畳んだままでも ⌘J / ⌘K や ⌘[ / ⌘] で切り替えられます。（⌘B）"
    foldedCountBadge.text = "\(entries.count)"
    foldedCountBadge.isHidden = !(listHidden && entries.count > 1)
    foldedCountBadge.toolTip = "判断待ちが \(entries.count) 件あります"
  }

  private func buildLayout() {
    let root = KeyRootView()

    sidebarContainer.translatesAutoresizingMaskIntoConstraints = false
    detailContainer.translatesAutoresizingMaskIntoConstraints = false

    divider.boxType = .separator
    divider.translatesAutoresizingMaskIntoConstraints = false

    // Sidebar header
    headerTitleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    headerTitleLabel.textColor = .labelColor
    headerTitleLabel.translatesAutoresizingMaskIntoConstraints = false

    countBadge.text = "0"

    shortcutHintLabel.font = NSFont.systemFont(ofSize: 11)
    shortcutHintLabel.textColor = .tertiaryLabelColor
    shortcutHintLabel.toolTip = "⌘J / ⌘K、⌘[ / ⌘]、⌥↑ / ⌥↓ で判断待ちを切り替え"
    shortcutHintLabel.translatesAutoresizingMaskIntoConstraints = false
    shortcutHintLabel.isHidden = true

    let headerRow = NSStackView(views: [headerTitleLabel, countBadge, NSView(), shortcutHintLabel])
    headerRow.orientation = .horizontal
    headerRow.alignment = .centerY
    headerRow.spacing = 6
    headerRow.translatesAutoresizingMaskIntoConstraints = false
    headerRow.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 10, right: 12)

    let headerSeparator = NSBox()
    headerSeparator.boxType = .separator
    headerSeparator.translatesAutoresizingMaskIntoConstraints = false

    listStack.orientation = .vertical
    listStack.alignment = .leading
    listStack.spacing = 4
    listStack.translatesAutoresizingMaskIntoConstraints = false
    listStack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 12, right: 8)

    let listDoc = FlippedInboxView()
    listDoc.translatesAutoresizingMaskIntoConstraints = false
    listDoc.addSubview(listStack)
    NSLayoutConstraint.activate([
      listStack.leadingAnchor.constraint(equalTo: listDoc.leadingAnchor),
      listStack.trailingAnchor.constraint(equalTo: listDoc.trailingAnchor),
      listStack.topAnchor.constraint(equalTo: listDoc.topAnchor),
      listStack.bottomAnchor.constraint(equalTo: listDoc.bottomAnchor),
    ])

    listScroll.translatesAutoresizingMaskIntoConstraints = false
    listScroll.hasVerticalScroller = true
    listScroll.drawsBackground = false
    listScroll.documentView = listDoc
    listDoc.widthAnchor.constraint(equalTo: listScroll.contentView.widthAnchor).isActive = true

    sidebarContainer.addSubview(headerRow)
    sidebarContainer.addSubview(headerSeparator)
    sidebarContainer.addSubview(listScroll)

    NSLayoutConstraint.activate([
      headerRow.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor),
      headerRow.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
      headerRow.topAnchor.constraint(equalTo: sidebarContainer.topAnchor),

      headerSeparator.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor),
      headerSeparator.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
      headerSeparator.topAnchor.constraint(equalTo: headerRow.bottomAnchor),

      listScroll.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor),
      listScroll.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
      listScroll.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor),
      listScroll.bottomAnchor.constraint(equalTo: sidebarContainer.bottomAnchor),
    ])

    root.addSubview(sidebarContainer)
    root.addSubview(divider)
    root.addSubview(detailContainer)

    listShown = [detailContainer.leadingAnchor.constraint(equalTo: divider.trailingAnchor)]
    listFolded = [detailContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor)]
    NSLayoutConstraint.activate(listShown + [
      sidebarContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      sidebarContainer.topAnchor.constraint(equalTo: root.topAnchor),
      sidebarContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
      sidebarContainer.widthAnchor.constraint(equalToConstant: DecisionInboxWindow.sidebarWidth),

      divider.leadingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
      divider.topAnchor.constraint(equalTo: root.topAnchor),
      divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
      divider.widthAnchor.constraint(equalToConstant: 1),

      detailContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      detailContainer.topAnchor.constraint(equalTo: root.topAnchor),
      detailContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
    ])

    panel.contentView = root
  }

  func add(
    key: String,
    controller: DialogController,
    selectIfEmpty: Bool = true,
    bringToFront: Bool = false,
    placement: PanelPlacement? = nil
  ) {
    if entries.contains(where: { $0.key == key }) {
      if bringToFront {
        self.bringToFront(selecting: key)
      }
      return
    }

    controller.embeddedInHost = true
    controller.hostWindow = panel
    controller.onFrontRequest = { [weak self] _ in
      self?.bringToFront(selecting: key)
    }
    controller.onDraftChange = { [weak self] changed in
      self?.rowsByKey[key]?.configure(controller: changed)
    }

    let wasEmpty = entries.isEmpty
    entries.append(Entry(key: key, controller: controller))

    let row = DecisionInboxRowView(key: key)
    row.configure(controller: controller)
    row.onSelect = { [weak self] clickedKey in
      self?.select(key: clickedKey)
    }
    rowsByKey[key] = row
    listStack.addArrangedSubview(row)
    row.widthAnchor.constraint(equalTo: listStack.widthAnchor, constant: -16).isActive = true

    if selectedKey == nil || (wasEmpty && selectIfEmpty) || bringToFront {
      select(key: key)
    } else {
      refreshHeaderAndTitle()
    }

    if wasEmpty || !panel.isVisible {
      sizeAndPositionIfNeeded(for: selectedController ?? controller)
      if bringToFront {
        panel.raiseAndFocus()
      } else if let placement {
        if let behind = placement.behind {
          panel.disableNonActivating()
          panel.order(.below, relativeTo: behind)
        } else {
          panel.presentInFrontWithoutActivating()
        }
      } else if controller.spec.present_in_background == true {
        panel.disableNonActivating()
        panel.orderBack(nil)
      } else {
        panel.presentInFrontWithoutActivating()
      }
    } else if bringToFront {
      panel.raiseAndFocus()
    } else if let placement {
      if placement.behind == nil {
        panel.presentInFrontWithoutActivating()
      } else {
        panel.disableNonActivating()
      }
    }
  }

  func remove(key: String) {
    guard let idx = entries.firstIndex(where: { $0.key == key }) else { return }
    let removed = entries.remove(at: idx)
    if let row = rowsByKey.removeValue(forKey: key) {
      listStack.removeArrangedSubview(row)
      row.removeFromSuperview()
    }

    let wasSelected = (selectedKey == key)
    if wasSelected {
      removed.controller.pauseVideos()
      if entries.isEmpty {
        unmountDetail()
        selectedKey = nil
        onSelectionChanged?(nil)
      } else {
        let nextIndex = min(idx, entries.count - 1)
        select(key: entries[nextIndex].key)
      }
    }

    refreshHeaderAndTitle()
    if entries.isEmpty {
      panel.orderOut(nil)
    }
  }

  func select(key: String) {
    guard let entry = entries.first(where: { $0.key == key }) else { return }
    if selectedKey != key {
      selectedController?.pauseVideos()
    }
    selectedKey = key

    for item in entries {
      rowsByKey[item.key]?.selected = (item.key == key)
    }
    mountDetail(entry.controller)
    expandWindowIfNeeded(for: entry.controller)
    refreshHeaderAndTitle()
    onSelectionChanged?(key)
  }

  func selectRelative(_ delta: Int) {
    guard entries.count > 1, let current = selectedKey,
          let idx = entries.firstIndex(where: { $0.key == current }) else { return }
    let next = (idx + delta + entries.count) % entries.count
    select(key: entries[next].key)
  }

  func bringToFront(selecting key: String? = nil) {
    if let key, entries.contains(where: { $0.key == key }) {
      select(key: key)
    } else if selectedKey == nil, let first = entries.first {
      select(key: first.key)
    }
    guard !entries.isEmpty else { return }
    if !panel.isVisible, let current = selectedController {
      sizeAndPositionIfNeeded(for: current)
    }
    panel.raiseAndFocus()
  }

  func handleKey(_ event: NSEvent) -> NSEvent? {
    guard event.window === panel else { return event }
    let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
    if mods == [.command], event.charactersIgnoringModifiers?.lowercased() == "b" {
      toggleList()
      return nil
    }
    if entries.count > 1 {
      // ⌘J / ⌘K, ⌘[ / ⌘], or ⌥↑ / ⌥↓ switch between pending decisions.
      if mods == [.command], let ch = event.charactersIgnoringModifiers?.lowercased() {
        if ch == "j" || ch == "]" {
          selectRelative(1)
          return nil
        }
        if ch == "k" || ch == "[" {
          selectRelative(-1)
          return nil
        }
      }
      if mods == [.option], event.keyCode == 126 { // Up arrow
        selectRelative(-1)
        return nil
      }
      if mods == [.option], event.keyCode == 125 { // Down arrow
        selectRelative(1)
        return nil
      }
    }
    // A key the decision took (nil) must stop here. Passing it on as well made
    // Space reach the video's own controls and undo the toggle.
    guard let controller = selectedController else { return event }
    return controller.handleKey(event)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if let onWindowShouldClose {
      onWindowShouldClose()
    } else {
      panel.orderOut(nil)
    }
    return false
  }

  func windowDidBecomeKey(_ notification: Notification) {
    guard (notification.object as? NSWindow) === panel else { return }
    panel.orderFrontIfActive()
  }

  func windowDidBecomeMain(_ notification: Notification) {
    guard (notification.object as? NSWindow) === panel else { return }
    panel.orderFrontIfActive()
  }

  func windowDidResignKey(_ notification: Notification) {
    guard (notification.object as? NSWindow) === panel else { return }
    panel.disableNonActivating()
  }

  private func mountDetail(_ controller: DialogController) {
    guard let view = controller.rootView else { return }
    if mountedView === view { return }
    unmountDetail()
    view.translatesAutoresizingMaskIntoConstraints = false
    detailContainer.addSubview(view)
    NSLayoutConstraint.activate([
      view.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
      view.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
      view.topAnchor.constraint(equalTo: detailContainer.topAnchor),
      view.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor),
    ])
    mountedView = view
    detailContainer.layoutSubtreeIfNeeded()
  }

  private func unmountDetail() {
    mountedView?.removeFromSuperview()
    mountedView = nil
  }

  private func refreshHeaderAndTitle() {
    countBadge.text = "\(entries.count)"
    refreshListToggle()
    shortcutHintLabel.isHidden = entries.count <= 1
    if let selected = selectedController {
      if entries.count > 1 {
        panel.title = "判断待ち (\(entries.count)) — \(selected.spec.window_title)"
      } else {
        panel.title = selected.spec.window_title
      }
    } else {
      panel.title = "判断待ち"
    }
  }

  private func sizeAndPositionIfNeeded(for controller: DialogController) {
    let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let desiredWidth = min(screen.width - 40, controller.preferredContentSize.width + DecisionInboxWindow.sidebarWidth + 1)
    let desiredHeight = min(screen.height - 40, max(controller.preferredContentSize.height, 420))
    if !hasPositionedWindow {
      panel.setContentSize(NSSize(width: desiredWidth, height: desiredHeight))
      panel.center()
      let top: CGFloat = (controller.hasVideo || controller.hasPage)
        ? min(60, max(10, (screen.height - panel.frame.height) / 2))
        : 60
      panel.setFrameTopLeftPoint(NSPoint(x: panel.frame.minX, y: screen.maxY - top))
      hasPositionedWindow = true
    } else {
      expandWindowIfNeeded(for: controller)
    }
  }

  private func expandWindowIfNeeded(for controller: DialogController) {
    guard hasPositionedWindow else { return }
    let screen = (panel.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let targetW = min(screen.width - 40, controller.preferredContentSize.width + DecisionInboxWindow.sidebarWidth + 1)
    let targetH = min(screen.height - 40, controller.preferredContentSize.height)
    let current = panel.contentLayoutRect.size
    let nextW = max(current.width, targetW)
    let nextH = max(current.height, targetH)
    if nextW > current.width + 8 || nextH > current.height + 8 {
      let topLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
      panel.setContentSize(NSSize(width: nextW, height: nextH))
      let clampedX = min(topLeft.x, screen.maxX - panel.frame.width - 10)
      panel.setFrameTopLeftPoint(NSPoint(x: max(screen.minX + 10, clampedX), y: min(screen.maxY - 10, topLeft.y)))
    }
  }
}
