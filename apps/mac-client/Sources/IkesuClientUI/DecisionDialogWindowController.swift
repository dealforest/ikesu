import AppKit
import IkesuClientCore

/// Independent floating window for reviewing and answering pending decisions
/// without opening the browser pane.
final class DecisionDialogWindowController: NSWindowController, NSTextFieldDelegate {
    var onSubmitAnswer: ((_ decisionID: String, _ optionIDs: [String], _ text: String?) -> Void)?
    var onOpenURL: ((String) -> Void)?

    private let theme: IkesuTheme
    private var state = DecisionDialogState()

    private let originBadge = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let prevButton = NSButton(title: "◀", target: nil, action: nil)
    private let nextButton = NSButton(title: "▶", target: nil, action: nil)
    private let openURLButton = NSButton(title: "ブラウザで開く", target: nil, action: nil)
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let bodyScrollView = NSScrollView()
    private let bodyTextView = NSTextView()
    private let optionsScrollView = NSScrollView()
    private let optionsStack = NSStackView()
    private let textHintLabel = NSTextField(labelWithString: "自由記述（Write-in）:")
    private let textInput = NSTextField()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let closeButton = NSButton(title: "閉じる", target: nil, action: nil)
    private let submitButton = NSButton(title: "回答する", target: nil, action: nil)
    private let emptyLabel = NSTextField(labelWithString: "現在、判断待ちの質問はありません。")

    private let contentStack = NSStackView()
    private var bodyHeightConstraint: NSLayoutConstraint?

    init(theme: IkesuTheme = IkesuThemeLoader.palette(named: "tokyo-night")) {
        self.theme = theme
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 540),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "判断待ちの質問"
        panel.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        panel.backgroundColor = theme.surface.nsColor
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 460, height: 360)
        panel.collectionBehavior = [.moveToActiveSpace]
        super.init(window: panel)
        setupUI(in: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var pendingCount: Int { state.count }

    func present(relativeTo parentWindow: NSWindow?) {
        guard let panel = window else { return }
        render()
        if !panel.isVisible {
            if let parent = parentWindow {
                let pf = parent.frame
                let size = panel.frame.size
                let x = pf.midX - size.width / 2
                let y = pf.midY - size.height / 2
                panel.setFrameOrigin(NSPoint(x: x, y: y))
            } else {
                panel.center()
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func applyEvent(_ event: DecisionWatchEvent) {
        state.applyEvent(event)
        errorLabel.isHidden = true
        render()
        if state.isEmpty, let panel = window, panel.isVisible {
            panel.orderOut(nil)
        }
    }

    func setSubmissionResult(success: Bool, message: String, decisionID: String) {
        state.isSubmitting = false
        if success {
            state.removeDecision(id: decisionID)
            errorLabel.isHidden = true
            render()
            if state.isEmpty, let panel = window, panel.isVisible {
                panel.orderOut(nil)
            }
        } else {
            errorLabel.stringValue = message.isEmpty ? "回答の送信に失敗しました" : message
            errorLabel.isHidden = false
            updateSubmitState()
        }
    }

    private func setupUI(in panel: NSPanel) {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = theme.surface.nsColor.cgColor
        panel.contentView = root

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 12
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentStack)

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = theme.subtle.nsColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isHidden = true
        root.addSubview(emptyLabel)

        originBadge.font = .systemFont(ofSize: 12, weight: .bold)
        originBadge.textColor = theme.accent.nsColor
        originBadge.lineBreakMode = .byTruncatingTail
        originBadge.setContentHuggingPriority(.init(1), for: .horizontal)
        originBadge.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        countLabel.textColor = theme.subtle.nsColor
        countLabel.setContentHuggingPriority(.required, for: .horizontal)

        prevButton.bezelStyle = .rounded
        prevButton.controlSize = .small
        prevButton.target = self
        prevButton.action = #selector(prevDecision)

        nextButton.bezelStyle = .rounded
        nextButton.controlSize = .small
        nextButton.target = self
        nextButton.action = #selector(nextDecision)

        openURLButton.bezelStyle = .rounded
        openURLButton.controlSize = .small
        openURLButton.target = self
        openURLButton.action = #selector(openReferencedURL)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let headerRow = NSStackView(views: [originBadge, spacer, openURLButton, prevButton, countLabel, nextButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6

        titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = theme.text.nsColor
        titleLabel.maximumNumberOfLines = 0
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.isSelectable = true

        bodyTextView.isEditable = false
        bodyTextView.isSelectable = true
        bodyTextView.drawsBackground = true
        bodyTextView.backgroundColor = theme.terminalBG.nsColor
        bodyTextView.textColor = theme.text.nsColor
        bodyTextView.font = .systemFont(ofSize: 12.5)
        bodyTextView.textContainerInset = NSSize(width: 8, height: 8)
        bodyTextView.isVerticallyResizable = true
        bodyTextView.isHorizontallyResizable = false
        bodyTextView.autoresizingMask = [.width]
        bodyTextView.textContainer?.widthTracksTextView = true

        bodyScrollView.documentView = bodyTextView
        bodyScrollView.hasVerticalScroller = true
        bodyScrollView.autohidesScrollers = true
        bodyScrollView.borderType = .bezelBorder
        bodyScrollView.drawsBackground = true
        bodyScrollView.backgroundColor = theme.terminalBG.nsColor
        bodyScrollView.translatesAutoresizingMaskIntoConstraints = false
        bodyHeightConstraint = bodyScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 120)
        bodyHeightConstraint?.isActive = true

        optionsStack.orientation = .vertical
        optionsStack.alignment = .leading
        optionsStack.spacing = 6
        optionsStack.translatesAutoresizingMaskIntoConstraints = false

        let optionsContainer = FlippedClipContainerView()
        optionsContainer.translatesAutoresizingMaskIntoConstraints = false
        optionsContainer.addSubview(optionsStack)
        NSLayoutConstraint.activate([
            optionsStack.topAnchor.constraint(equalTo: optionsContainer.topAnchor, constant: 2),
            optionsStack.leadingAnchor.constraint(equalTo: optionsContainer.leadingAnchor, constant: 2),
            optionsStack.trailingAnchor.constraint(equalTo: optionsContainer.trailingAnchor, constant: -2),
            optionsStack.bottomAnchor.constraint(equalTo: optionsContainer.bottomAnchor, constant: -2)
        ])

        optionsScrollView.documentView = optionsContainer
        optionsScrollView.hasVerticalScroller = true
        optionsScrollView.autohidesScrollers = true
        optionsScrollView.drawsBackground = false
        optionsScrollView.borderType = .noBorder
        optionsScrollView.translatesAutoresizingMaskIntoConstraints = false
        optionsContainer.widthAnchor.constraint(equalTo: optionsScrollView.contentView.widthAnchor).isActive = true

        textHintLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        textHintLabel.textColor = theme.subtle.nsColor

        textInput.placeholderString = "自由記述（Write-in）で回答する場合はここに入力"
        textInput.font = .systemFont(ofSize: 13)
        textInput.drawsBackground = true
        textInput.backgroundColor = theme.terminalBG.nsColor
        textInput.textColor = theme.text.nsColor
        textInput.delegate = self

        errorLabel.font = .systemFont(ofSize: 12, weight: .medium)
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true

        closeButton.bezelStyle = .rounded
        closeButton.keyEquivalent = "\u{1b}"
        closeButton.target = self
        closeButton.action = #selector(closeTapped)

        submitButton.bezelStyle = .rounded
        submitButton.keyEquivalent = "\r"
        submitButton.target = self
        submitButton.action = #selector(submitTapped)

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let footerRow = NSStackView(views: [errorLabel, footerSpacer, closeButton, submitButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8

        contentStack.addArrangedSubview(headerRow)
        contentStack.addArrangedSubview(titleLabel)
        contentStack.addArrangedSubview(bodyScrollView)
        contentStack.addArrangedSubview(optionsScrollView)
        contentStack.addArrangedSubview(textHintLabel)
        contentStack.addArrangedSubview(textInput)
        contentStack.addArrangedSubview(footerRow)

        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            contentStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            contentStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            contentStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),

            headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            titleLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            bodyScrollView.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            optionsScrollView.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            optionsScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 110),
            optionsScrollView.heightAnchor.constraint(lessThanOrEqualToConstant: 220),
            textInput.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor)
        ])

        render()
    }

    private func render() {
        guard let d = state.currentDecision else {
            contentStack.isHidden = true
            emptyLabel.isHidden = false
            window?.title = "判断待ちの質問"
            return
        }

        contentStack.isHidden = false
        emptyLabel.isHidden = true

        var originParts: [String] = []
        if let ws = d.origin?.workspaceLabel, !ws.isEmpty { originParts.append(ws) }
        if let agent = d.origin?.agent, !agent.isEmpty { originParts.append(agent) }
        if let pane = d.origin?.paneID, !pane.isEmpty { originParts.append(pane) }
        originBadge.stringValue = originParts.isEmpty ? "判断待ち" : "判断待ち · " + originParts.joined(separator: " / ")
        window?.title = state.count > 1 ? "判断待ちの質問 (\(state.currentIndex + 1)/\(state.count))" : "判断待ちの質問"

        countLabel.stringValue = "\(state.currentIndex + 1)/\(state.count)"
        let hasMultiple = state.count > 1
        prevButton.isHidden = !hasMultiple
        nextButton.isHidden = !hasMultiple
        countLabel.isHidden = !hasMultiple

        openURLButton.isHidden = (d.firstReferencedURL == nil)

        titleLabel.stringValue = d.title

        let bodyText = d.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !bodyText.isEmpty {
            bodyTextView.string = bodyText
            bodyScrollView.isHidden = false
        } else {
            bodyTextView.string = ""
            bodyScrollView.isHidden = true
        }

        textHintLabel.isHidden = !d.allowText
        textInput.isHidden = !d.allowText
        if textInput.stringValue != state.draftText {
            textInput.stringValue = state.draftText
        }

        rebuildOptionButtons(for: d)
        updateSubmitState()
    }

    private func rebuildOptionButtons(for d: DecisionPayload) {
        for view in optionsStack.arrangedSubviews {
            optionsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        optionsScrollView.isHidden = d.options.isEmpty
        for (idx, option) in d.options.enumerated() {
            let isSelected = state.selectedOptionIDs.contains(option.id)
            let prefix = isSelected ? "● " : "○ "
            let fullLabel = "\(prefix)\(idx + 1). \(option.label)"
            let btn = NSButton(title: fullLabel, target: self, action: #selector(optionTapped(_:)))
            btn.bezelStyle = .rounded
            btn.alignment = .left
            btn.lineBreakMode = .byWordWrapping
            btn.identifier = NSUserInterfaceItemIdentifier(option.id)
            btn.setButtonType(.pushOnPushOff)
            btn.state = isSelected ? .on : .off
            btn.contentTintColor = isSelected ? theme.accent.nsColor : theme.text.nsColor
            if let desc = option.description, !desc.isEmpty {
                btn.toolTip = desc
            }
            optionsStack.addArrangedSubview(btn)
            btn.widthAnchor.constraint(equalTo: optionsStack.widthAnchor).isActive = true
        }
    }

    private func updateSubmitState() {
        submitButton.isEnabled = state.canSubmit
        submitButton.title = state.isSubmitting ? "送信中..." : "回答する"
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === textInput else { return }
        state.updateText(field.stringValue)
        if let d = state.currentDecision {
            rebuildOptionButtons(for: d)
        }
        updateSubmitState()
    }

    @objc private func optionTapped(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        state.selectOption(id: id)
        if textInput.stringValue != state.draftText {
            textInput.stringValue = state.draftText
        }
        if let d = state.currentDecision {
            rebuildOptionButtons(for: d)
        }
        updateSubmitState()
    }

    @objc private func prevDecision() {
        state.selectPrevious()
        errorLabel.isHidden = true
        render()
    }

    @objc private func nextDecision() {
        state.selectNext()
        errorLabel.isHidden = true
        render()
    }

    @objc private func openReferencedURL() {
        guard let url = state.currentDecision?.firstReferencedURL else { return }
        onOpenURL?(url)
    }

    @objc private func closeTapped() {
        window?.orderOut(nil)
    }

    @objc private func submitTapped() {
        guard let payload = state.submissionPayload() else {
            errorLabel.stringValue = "選択肢を選ぶか自由入力してください"
            errorLabel.isHidden = false
            return
        }
        state.isSubmitting = true
        errorLabel.isHidden = true
        updateSubmitState()
        onSubmitAnswer?(payload.decisionID, payload.optionIDs, payload.text)
    }
}

private final class FlippedClipContainerView: NSView {
    override var isFlipped: Bool { true }
}
