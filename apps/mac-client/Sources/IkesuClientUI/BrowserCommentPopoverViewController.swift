import AppKit
import UniformTypeIdentifiers
import IkesuClientCore

extension NSPopUpButton {
    /// Populates the popup menu with active-tab panes and selects the resolved target pane ID.
    func applyTabPanes(_ panes: [TabPaneTarget], selectedPaneID: String?) -> String? {
        removeAllItems()
        for pane in panes {
            let item = NSMenuItem(title: pane.displayLabel, action: nil, keyEquivalent: "")
            item.representedObject = pane.paneID
            menu?.addItem(item)
        }
        let resolved = TabPaneTarget.resolveTargetPaneID(preferred: selectedPaneID, candidates: panes)
        if let resolved,
           let idx = itemArray.firstIndex(where: { ($0.representedObject as? String) == resolved }) {
            selectItem(at: idx)
        }
        return resolved
    }

    var selectedPaneID: String? {
        selectedItem?.representedObject as? String
    }
}

final class CommentInputTextView: NSTextView {
    var onPasteImage: ((Data) -> Void)?
    /// Injectable so tests never touch the user's clipboard.
    var pasteboard: NSPasteboard = .general

    var pasteAction: CommentPasteAction {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let text = pasteboard.string(forType: .string) ?? ""
        return CommentPasteResolver.resolve(
            fileURLs: urls,
            hasPlainText: !text.isEmpty,
            hasImageData: pasteboard.availableType(from: [.png, .tiff]) != nil
        )
    }

    override func paste(_ sender: Any?) {
        switch pasteAction {
        case .imageFiles(let urls):
            for url in urls { onPasteImage?((try? Data(contentsOf: url)) ?? Data()) }
        case .imageData:
            onPasteImage?(pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) ?? Data())
        case .text:
            if pasteboard == NSPasteboard.general {
                super.paste(sender)
            } else {
                _ = readSelection(from: pasteboard)
            }
        }
    }

    // A plain-text view disables Paste when the clipboard holds only an image,
    // so ⌘V would never reach paste(_:) for a clipboard screenshot.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), pasteAction != .text {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    /// ⌘P pastes like ⌘V, only while this input has focus (the app has no ⌘P menu item).
    static func isPasteShortcut(_ event: NSEvent) -> Bool {
        event.type == .keyDown
            && event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
            && event.charactersIgnoringModifiers?.lowercased() == "p"
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.isPasteShortcut(event), window?.firstResponder === self {
            paste(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    var onSubmitAdd: (() -> Void)?
    var onSubmitSendNow: (() -> Void)?
    var onCancelShortcut: (() -> Void)?
    var placeholderText: String = "" {
        didSet { needsDisplay = true }
    }
    var placeholderColor: NSColor = .secondaryLabelColor {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholderText.isEmpty else { return }
        let origin = textContainerOrigin
        let padding = textContainer?.lineFragmentPadding ?? 0
        let drawOrigin = NSPoint(x: origin.x + padding, y: origin.y)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 12.5),
            .foregroundColor: placeholderColor
        ]
        (placeholderText as NSString).draw(at: drawOrigin, withAttributes: attrs)
    }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            if Self.isPasteShortcut(event) {
                paste(nil)
                return
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isReturn = event.keyCode == 36 || event.keyCode == 76
            if isReturn && flags.contains(.command) {
                if flags.contains(.shift) {
                    onSubmitAdd?()
                } else {
                    onSubmitSendNow?()
                }
                return
            }
            if event.keyCode == 53 && flags.isEmpty {
                onCancelShortcut?()
                return
            }
        }
        super.keyDown(with: event)
    }
}

final class BrowserCommentPopoverViewController: NSViewController, NSTextViewDelegate {
    private let selection: BrowserSelectionContext
    private let theme: IkesuTheme
    private var tabPanes: [TabPaneTarget] = []
    private var selectedPaneID: String?

    var onAddComment: ((BrowserSelectionContext, String) -> Void)?
    var onSendNow: ((BrowserSelectionContext, String, String?) -> Void)?
    var onSelectTargetPane: ((String) -> Void)?
    var onCancel: (() -> Void)?
    /// Set when the box edits a comment already on the list.
    var onDelete: (() -> Void)?
    var startsWithScreenshot = true

    let titleLabel = NSTextField(labelWithString: "選択箇所にコメント")
    let locationLabel = NSTextField(labelWithString: "")
    let quoteContainer = NSView()
    let quoteLabel = NSTextField(wrappingLabelWithString: "")
    let targetRow = NSStackView()
    let targetLabel = NSTextField(labelWithString: "送信先:")
    let targetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let cancelButton = NSButton(title: "キャンセル", target: nil, action: nil)
    let deleteButton = NSButton(title: "削除", target: nil, action: nil)
    let addButton = NSButton(title: "コメントを追加", target: nil, action: nil)
    let sendNowButton = NSButton(title: "今すぐ AI に送る", target: nil, action: nil)

    var contextImages: [ReviewImage] = []
    private var references: [ReviewImage] = []
    private let includeImages = NSButton(checkboxWithTitle: "指摘画像も送る", target: nil, action: nil)
    let includeScreenshot = NSButton(checkboxWithTitle: "スクショ", target: nil, action: nil)
    let attachButton = NSButton()
    private var capturedScreenshot: Data?
    /// The browser capture taken when the popover opened, unless the user unchecked it.
    var screenshotPNG: Data? {
        includeScreenshot.state == .on ? capturedScreenshot : nil
    }
    private let attachmentRow = NSStackView()
    private let referencesMenu = NSPopUpButton()
    private let removeButton = NSButton()
    private let preview = NSImageView()
    private let attachmentError = NSTextField(labelWithString: "")
    var images: [ReviewImage] {
        (includeImages.state == .on ? contextImages : []) + references
    }

    let commentTextView = CommentInputTextView()

    var isTargetPickerVisible: Bool {
        !targetRow.isHidden
    }

    var placeholderOrigin: NSPoint {
        let origin = commentTextView.textContainerOrigin
        let padding = commentTextView.textContainer?.lineFragmentPadding ?? 0
        return NSPoint(x: origin.x + padding, y: origin.y)
    }

    init(
        selection: BrowserSelectionContext,
        tabPanes: [TabPaneTarget],
        selectedPaneID: String?,
        theme: IkesuTheme = IkesuThemeLoader.palette(named: "tokyo-night")
    ) {
        self.selection = selection
        self.tabPanes = tabPanes
        self.selectedPaneID = selectedPaneID
        self.theme = theme
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 260))
        root.wantsLayer = true
        root.layer?.backgroundColor = theme.surface.nsColor.cgColor

        let trimmedQuote = selection.quote.trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.stringValue = trimmedQuote.isEmpty ? "この位置にコメント" : "選択箇所にコメント"
        titleLabel.font = .systemFont(ofSize: 13, weight: .bold)
        titleLabel.textColor = theme.text.nsColor

        locationLabel.font = .systemFont(ofSize: 11, weight: .medium)
        locationLabel.textColor = theme.subtle.nsColor
        locationLabel.lineBreakMode = .byTruncatingTail
        locationLabel.maximumNumberOfLines = 1
        var locParts = [selection.heading, selection.selector]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if locParts.isEmpty, let px = selection.pageX, let py = selection.pageY {
            locParts.append("座標 (\(Int(px.rounded())), \(Int(py.rounded())))")
        }
        var locText = selection.location?.label ?? locParts.joined(separator: " · ")
        if selection.sceneTime != nil {
            titleLabel.stringValue = "\(selection.heading ?? "シーン") にコメント"
            locText = selection.pageTitle
        }
        locationLabel.stringValue = locText
        locationLabel.isHidden = locText.isEmpty

        let headerStack = NSStackView(views: [titleLabel, locationLabel])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 2

        quoteContainer.wantsLayer = true
        quoteContainer.layer?.backgroundColor = theme.terminalBG.nsColor.cgColor
        quoteContainer.layer?.borderColor = theme.divider.nsColor.cgColor
        quoteContainer.layer?.borderWidth = 1
        quoteContainer.layer?.cornerRadius = 6
        quoteContainer.translatesAutoresizingMaskIntoConstraints = false

        quoteLabel.font = .systemFont(ofSize: 11.5)
        quoteLabel.textColor = theme.subtle.nsColor
        quoteLabel.maximumNumberOfLines = 3
        quoteLabel.lineBreakMode = .byTruncatingTail
        quoteLabel.stringValue = trimmedQuote
        quoteLabel.translatesAutoresizingMaskIntoConstraints = false
        quoteContainer.addSubview(quoteLabel)
        quoteContainer.isHidden = trimmedQuote.isEmpty

        NSLayoutConstraint.activate([
            quoteLabel.leadingAnchor.constraint(equalTo: quoteContainer.leadingAnchor, constant: 10),
            quoteLabel.trailingAnchor.constraint(equalTo: quoteContainer.trailingAnchor, constant: -10),
            quoteLabel.topAnchor.constraint(equalTo: quoteContainer.topAnchor, constant: 7),
            quoteLabel.bottomAnchor.constraint(equalTo: quoteContainer.bottomAnchor, constant: -7)
        ])

        let textScroll = NSScrollView()
        textScroll.hasVerticalScroller = true
        textScroll.borderType = .bezelBorder
        textScroll.drawsBackground = true
        textScroll.backgroundColor = theme.terminalBG.nsColor
        textScroll.translatesAutoresizingMaskIntoConstraints = false

        commentTextView.isRichText = false
        commentTextView.isAutomaticQuoteSubstitutionEnabled = false
        commentTextView.isAutomaticDashSubstitutionEnabled = false
        commentTextView.font = .systemFont(ofSize: 12.5)
        commentTextView.backgroundColor = theme.terminalBG.nsColor
        commentTextView.textColor = theme.text.nsColor
        commentTextView.insertionPointColor = theme.text.nsColor
        commentTextView.textContainerInset = NSSize(width: 6, height: 6)
        commentTextView.placeholderText = "AIへのコメント・修正指示を入力..."
        commentTextView.placeholderColor = theme.subtle.nsColor.withAlphaComponent(0.7)
        commentTextView.isVerticallyResizable = true
        commentTextView.isHorizontallyResizable = false
        commentTextView.autoresizingMask = [.width]
        commentTextView.textContainer?.widthTracksTextView = true
        commentTextView.delegate = self
        commentTextView.onSubmitAdd = { [weak self] in self?.addTapped() }
        commentTextView.onSubmitSendNow = { [weak self] in self?.sendNowTapped() }
        commentTextView.onCancelShortcut = { [weak self] in self?.cancelTapped() }
        textScroll.documentView = commentTextView

        targetLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        targetLabel.textColor = theme.subtle.nsColor
        targetLabel.setContentHuggingPriority(.required, for: .horizontal)

        targetPopup.controlSize = .small
        targetPopup.font = .systemFont(ofSize: 11.5)
        targetPopup.target = self
        targetPopup.action = #selector(targetSelectionChanged)
        targetPopup.setContentHuggingPriority(.init(1), for: .horizontal)
        targetPopup.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        targetRow.orientation = .horizontal
        targetRow.alignment = .centerY
        targetRow.spacing = 6
        targetRow.addArrangedSubview(targetLabel)
        targetRow.addArrangedSubview(targetPopup)

        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .regular
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)

        deleteButton.bezelStyle = .rounded
        deleteButton.target = self
        deleteButton.action = #selector(deleteTapped)
        deleteButton.isHidden = onDelete == nil
        if onDelete != nil { addButton.title = "保存" }

        addButton.bezelStyle = .rounded
        addButton.controlSize = .regular
        addButton.toolTip = "コメント一覧に追加してページ上にマークを残す (⌘⇧↩)"
        addButton.target = self
        addButton.action = #selector(addTapped)

        sendNowButton.bezelStyle = .rounded
        sendNowButton.controlSize = .regular
        sendNowButton.bezelColor = theme.accent.nsColor
        sendNowButton.title = "今すぐ AI に送る ⌘↩"
        sendNowButton.toolTip = "このコメントだけを今すぐ対象ペインへ送信 (⌘↩)"
        sendNowButton.target = self
        sendNowButton.action = #selector(sendNowTapped)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let buttonRow = NSStackView(views: [cancelButton, deleteButton, spacer, addButton, sendNowButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8

        includeImages.target = self
        includeImages.action = #selector(updateActionButtons)
        includeImages.state = .on
        includeImages.isHidden = contextImages.isEmpty
        includeImages.title = "指摘画像 \(contextImages.count)枚"
        includeImages.toolTip = "周辺とページ全体を赤入れ付きで送ります"
        preview.image = contextImages.first.flatMap { NSImage(data: $0.png) }
        preview.isHidden = contextImages.isEmpty
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.widthAnchor.constraint(equalToConstant: 54).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 38).isActive = true
        commentTextView.onPasteImage = { [weak self] data in self?.addReference(data) }
        attachButton.image = NSImage(systemSymbolName: "photo.badge.plus", accessibilityDescription: "画像を追加")
        attachButton.imagePosition = .imageOnly
        attachButton.bezelStyle = .rounded
        attachButton.setAccessibilityLabel("画像を追加")
        attachButton.toolTip = "画像を追加（入力欄に ⌘V か ⌘P でスクショを貼り付けも可）"
        attachButton.target = self
        attachButton.action = #selector(chooseImage)
        includeScreenshot.state = startsWithScreenshot ? .on : .off
        includeScreenshot.isHidden = capturedScreenshot == nil
        includeScreenshot.toolTip = "コメントを始めた時のブラウザ表示を PNG で一緒に送ります"
        removeButton.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "選択した画像を外す")
        removeButton.target = self
        removeButton.action = #selector(removeImage)
        referencesMenu.isHidden = true
        removeButton.isHidden = true
        attachmentError.isHidden = true
        attachmentError.textColor = .systemRed
        for control in [preview, includeImages, includeScreenshot, attachButton, referencesMenu, removeButton] as [NSControl] {
            control.controlSize = .small
            attachmentRow.addArrangedSubview(control)
        }
        // When the row is full, the thumbnail menu shrinks before the checkbox labels truncate.
        for control in [includeImages, includeScreenshot] { control.setContentCompressionResistancePriority(.required, for: .horizontal) }
        referencesMenu.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [headerStack, quoteContainer, textScroll, attachmentRow, attachmentError, targetRow, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 390),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),

            headerStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
            quoteContainer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            textScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            textScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 78),
            targetRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        self.view = root
        updateTabPanes(tabPanes, selectedPaneID: selectedPaneID)
        updateActionButtons()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(commentTextView)
    }

    func updateTabPanes(_ panes: [TabPaneTarget], selectedPaneID: String?) {
        self.tabPanes = panes
        self.selectedPaneID = targetPopup.applyTabPanes(panes, selectedPaneID: selectedPaneID)
        // Show target pane dropdown strictly when there are 2 or more panes in the same tab.
        targetRow.isHidden = (panes.count <= 1)
        updateActionButtons()
    }

    func setDraftText(_ text: String) {
        commentTextView.string = text
        textDidChange(Notification(name: NSText.didChangeNotification, object: commentTextView))
    }

    func sendInputKeyDown(_ event: NSEvent) {
        commentTextView.keyDown(with: event)
    }

    func textDidChange(_ notification: Notification) {
        commentTextView.needsDisplay = true
        updateActionButtons()
    }

    @objc private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK {
                for url in panel.urls { self?.addReference((try? Data(contentsOf: url)) ?? Data()) }
            }
        }
    }

    func addReference(_ data: Data) {
        guard let image = ReviewImage.orientedImage(data),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            showError("画像を読み込めませんでした")
            return
        }
        attachmentError.isHidden = true
        references.append(ReviewImage(label: "参考画像", png: png))
        referencesMenu.addItem(withTitle: "\(references.count)枚")
        let thumbnail = NSImage(cgImage: image, size: NSSize(width: 26, height: 26))
        referencesMenu.lastItem?.image = thumbnail
        referencesMenu.selectItem(at: references.count - 1)
        referencesMenu.isHidden = false
        removeButton.isHidden = false
        updateActionButtons()
    }

    /// Called once the browser capture finishes; nil means it failed and nothing is claimed.
    func setScreenshot(_ png: Data?) {
        capturedScreenshot = (png?.isEmpty ?? true) ? nil : png
        if isViewLoaded { includeScreenshot.isHidden = capturedScreenshot == nil }
    }

    func showError(_ message: String) {
        attachmentError.stringValue = message
        attachmentError.isHidden = false
    }

    @objc private func removeImage() {
        let index = referencesMenu.indexOfSelectedItem
        guard references.indices.contains(index) else { return }
        references.remove(at: index)
        referencesMenu.removeItem(at: index)
        for (i, item) in referencesMenu.itemArray.enumerated() { item.title = "\(i + 1)枚" }
        referencesMenu.isHidden = references.isEmpty
        removeButton.isHidden = references.isEmpty
        updateActionButtons()
    }

    @objc private func updateActionButtons() {
        let trimmed = commentTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasComment = !trimmed.isEmpty || !images.isEmpty
        addButton.isEnabled = hasComment
        sendNowButton.isEnabled = hasComment && (resolvedSelectedPaneID != nil)
    }

    private var resolvedSelectedPaneID: String? {
        targetPopup.selectedPaneID ?? TabPaneTarget.resolveTargetPaneID(preferred: selectedPaneID, candidates: tabPanes)
    }

    @objc private func targetSelectionChanged() {
        if let paneID = targetPopup.selectedPaneID {
            selectedPaneID = paneID
            onSelectTargetPane?(paneID)
        }
        updateActionButtons()
    }

    @objc private func cancelTapped() {
        onCancel?()
    }

    @objc private func deleteTapped() {
        onDelete?()
    }

    @objc private func addTapped() {
        let trimmed = commentTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty else { return }
        onAddComment?(selection, trimmed.isEmpty ? "添付画像の指摘を確認してください" : trimmed)
    }

    @objc private func sendNowTapped() {
        let trimmed = commentTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty else { return }
        let targetID = resolvedSelectedPaneID
        guard targetID != nil else { return }
        onSendNow?(selection, trimmed.isEmpty ? "添付画像の指摘を確認してください" : trimmed, targetID)
    }
}
