import AppKit
import Foundation

// `screen` is CGWindowListCopyWindowInfo's front-to-back order. `panels` are
// this process's open panels on the active space, front to back. Own windows
// that are not panels (previews) neither count as panels nor cover them.
// A panel ordered moments ago may not be in `screen` yet; it was placed in
// front or behind an uncovered panel, so it counts as uncovered.
func panelPlacement(screen: [[String: Any]], panels: [Int], peers: Set<Int>, own: Int) -> PanelPlacement {
  var others: [CGRect] = []
  var peerBehind: Int?
  var seen = 0, covered = 0
  var listed = Set<Int>(), hiddenPanels = Set<Int>()
  for window in screen {
    guard (window[kCGWindowLayer as String] as? Int) == 0,
      let number = window[kCGWindowNumber as String] as? Int,
      let rect = window[kCGWindowBounds as String] as? NSDictionary,
      let bounds = CGRect(dictionaryRepresentation: rect as CFDictionary) else { continue }
    let pid = window[kCGWindowOwnerPID as String] as? Int ?? 0
    let ownPanel = panels.contains(number)
    if ownPanel || peers.contains(pid) {
      seen += 1
      listed.insert(number)
      let hidden = others.contains { other in
        let overlap = other.intersection(bounds)
        return !overlap.isNull && overlap.width > 0 && overlap.height > 0
      }
      if hidden { covered += 1; hiddenPanels.insert(number) } else if !ownPanel { peerBehind = number }
    } else if pid != own && (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 {
      others.append(bounds)
    }
  }
  let unlisted = panels.filter { !listed.contains($0) }.count
  // Prefer this process's lowest uncovered panel (its own order is current).
  if let behind = panels.last(where: { !hiddenPanels.contains($0) }) ?? peerBehind {
    return PanelPlacement(behind: behind, reason: "panel_in_front", openPanels: seen + unlisted, coveredPanels: covered)
  }
  let reason = seen > 0 ? "all_panels_covered" : panels.isEmpty && peers.isEmpty ? "no_open_panel" : "panel_not_on_screen"
  return PanelPlacement(behind: nil, reason: reason, openPanels: seen, coveredPanels: covered)
}

// Other processes running this same dialog executable (one-dialog helpers).
func peerPanelPIDs(own: Int) -> Set<Int> {
  guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return [] }
  return Set(NSWorkspace.shared.runningApplications.compactMap { app in
    Int(app.processIdentifier) != own && app.executableURL?.resolvingSymlinksInPath() == executable ? Int(app.processIdentifier) : nil
  })
}

final class DialogHost: NSObject, NSApplicationDelegate {
  // Rapid activation-policy changes can leave stale Dock tiles; allow the Dock to settle.
  private let dockRemovalDelay: TimeInterval = 1
  private var dockGeneration = 0
  private var appActivationObserver: NSObjectProtocol?
  var windows: [String: DialogController] = [:]
  let inbox = DecisionInboxWindow()
  let directory: String?
  init(directory: String?) {
    self.directory = directory
    super.init()
    inbox.onWindowShouldClose = { [weak self] in
      self?.laterAll()
    }
    appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self else { return }
      let activatedApp = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      guard let pid = activatedApp?.processIdentifier,
            pid != ProcessInfo.processInfo.processIdentifier else { return }
      self.inbox.panel.disableNonActivating()
      for controller in self.windows.values {
        controller.panel?.disableNonActivating()
      }
    }
  }

  deinit {
    if let appActivationObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
    }
  }

  private func laterAll() {
    for entry in inbox.entries {
      entry.controller.later()
    }
  }

  func open(_ specPath: String) {
    let key = URL(fileURLWithPath: specPath).lastPathComponent
    if windows[key] != nil { return }
    if let directory, URL(fileURLWithPath: specPath).deletingLastPathComponent().standardizedFileURL.path != directory {
      writeOutput(["event": "closed", "key": key, "error": "spec outside owning directory"])
      return
    }
    guard let data = FileManager.default.contents(atPath: specPath),
      let spec = try? JSONDecoder().decode(DialogSpec.self, from: data) else {
      writeOutput(["event": "closed", "key": key, "error": "unreadable dialog specification"])
      return
    }
    let controller = DialogController(spec: spec, specPath: specPath)
    controller.embeddedInHost = true
    controller.onClose = { [weak self] window in
      self?.windows.removeValue(forKey: window.key)
      self?.inbox.remove(key: window.key)
      self?.refresh()
      if self?.directory == nil { NSApp.terminate(nil) }
    }
    controller.build()
    let own = Int(ProcessInfo.processInfo.processIdentifier)
    let open = Set(inbox.panel.isVisible && inbox.panel.isOnActiveSpace ? [inbox.panel.windowNumber] : [])
    let panels = (NSWindow.windowNumbers(options: []) ?? []).map { $0.intValue }.filter { open.contains($0) }
    // A one-dialog helper shares the screen with sibling helper processes.
    let peers = directory == nil && controller.spec.present_in_background == true ? peerPanelPIDs(own: own) : []
    let screen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let placement = panelPlacement(screen: screen, panels: panels, peers: peers, own: own)
    windows[key] = controller
    promoteToRegularPolicy()
    inbox.add(key: key, controller: controller, selectIfEmpty: true, bringToFront: false, placement: placement)
    refresh()
    controller.show(placement: placement)
    controller.startWatchdog()
  }

  private func promoteToRegularPolicy() {
    dockGeneration += 1
    if NSApp.activationPolicy() != .regular {
      NSApp.setActivationPolicy(.regular)
    }
  }

  func refresh() {
    dockGeneration += 1
    if windows.isEmpty {
      let generation = dockGeneration
      DispatchQueue.main.asyncAfter(deadline: .now() + dockRemovalDelay) { [weak self] in
        guard let self, self.dockGeneration == generation, self.windows.isEmpty else { return }
        NSApp.setActivationPolicy(.accessory)
      }
    } else if NSApp.activationPolicy() != .regular {
      NSApp.setActivationPolicy(.regular)
    }
    NSApp.dockTile.badgeLabel = windows.isEmpty ? nil : String(windows.count)
    for controller in windows.values { controller.respond(["status": "windows", "queue_remaining": windows.count - 1]) }
    writeOutput(["event": "windows", "count": windows.count, "pid": ProcessInfo.processInfo.processIdentifier])
  }

  func closeAll() {
    for window in Array(windows.values) { window.close() }
  }

  func handle(_ message: [String: Any]) {
    let key = message["key"] as? String ?? ""
    switch message["op"] as? String {
    case "open": if let path = message["path"] as? String { open(path) }
    case "close": windows[key]?.close()
    case "stop": closeAll(); NSApp.terminate(nil)
    default: windows[key]?.respond(message)
    }
  }

  private func bringSelectedPanelForward(scheduleRetry: Bool = false) {
    guard !inbox.isEmpty else { return }
    inbox.bringToFront()
    if scheduleRetry {
      DispatchQueue.main.async { [weak self] in
        guard let self, NSApp.isActive, !self.inbox.isEmpty else { return }
        self.inbox.bringToFront()
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
        guard let self, NSApp.isActive, !self.inbox.isEmpty else { return }
        self.inbox.bringToFront()
      }
    }
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    bringSelectedPanelForward(scheduleRetry: true)
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    sender.activate(ignoringOtherApps: true)
    bringSelectedPanelForward(scheduleRetry: true)
    return true
  }

  func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
    let menu = NSMenu()
    for key in windows.keys.sorted() {
      guard let controller = windows[key] else { continue }
      let spec = controller.spec
      let source = [spec.machine, spec.location, spec.source].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " › ")
      let question = spec.title.isEmpty ? (spec.body ?? "") : spec.title
      let item = NSMenuItem(title: source + " — " + question, action: #selector(chooseWindow(_:)), keyEquivalent: "")
      item.representedObject = key
      item.target = self
      menu.addItem(item)
    }
    return menu
  }

  @objc func chooseWindow(_ sender: NSMenuItem) {
    guard let key = sender.representedObject as? String, windows[key] != nil else { return }
    NSApp.activate(ignoringOtherApps: true)
    inbox.bringToFront(selecting: key)
  }
}
