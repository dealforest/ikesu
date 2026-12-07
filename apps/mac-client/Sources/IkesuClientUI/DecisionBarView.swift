import AppKit
import IkesuClientCore

final class DecisionBarView: NSView, NSTextFieldDelegate {
    var onSubmitAnswer: ((_ decisionID: String, _ optionIDs: [String], _ text: String?) -> Void)?
    var onOpenURL: ((String) -> Void)?

    private var decisions: [DecisionPayload] = []
    private var currentIndex: Int = 0
    private var selectedOptionIDs: Set<String> = []
    private var isSubmitting = false

    private let rootStack = NSStackView()
    private let originBadge = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let prevButton = NSButton(title: "◀", target: nil, action: nil)
    private let nextButton = NSButton(title: "▶", target: nil, action: nil)
    private let titleLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private let openURLButton = NSButton(title: "このURLを上で開く", target: nil, action: nil)
    private let optionsStack = NSStackView()
    private let textInput = NSTextField()
    private let submitButton = NSButton(title: "回答する", target: nil, action: nil)
    private let errorLabel = NSTextField(labelWithString: "")

    private let theme: IkesuTheme
    private var heightConstraint: NSLayoutConstraint?
    private var rootBottomConstraint: NSLayoutConstraint?

    init(theme: IkesuTheme = IkesuThemeLoader.palette(named: "tokyo-night")) {
        self.theme = theme
        super.init(frame: .zero)
        setupUI()
    }

    override init(frame frameRect: NSRect) {
        self.theme = IkesuThemeLoader.palette(named: "tokyo-night")
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        self.theme = IkesuThemeLoader.palette(named: "tokyo-night")
        super.init(coder: coder)
        setupUI()
    }

    private func setupUI() {
        wantsLayer = true
        layer?.backgroundColor = theme.surface.nsColor.cgColor
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let topBorder = NSView()
        topBorder.wantsLayer = true
        topBorder.layer?.backgroundColor = theme.divider.nsColor.cgColor
        topBorder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBorder)

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.setHuggingPriority(.init(1), for: .horizontal)
        rootStack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        addSubview(rootStack)

        originBadge.font = .systemFont(ofSize: 11, weight: .bold)
        originBadge.textColor = theme.accent.nsColor
        originBadge.lineBreakMode = .byTruncatingTail
        originBadge.setContentHuggingPriority(.init(1), for: .horizontal)
        originBadge.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        countLabel.textColor = theme.subtle.nsColor
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        prevButton.bezelStyle = .rounded
        prevButton.controlSize = .small
        prevButton.contentTintColor = theme.text.nsColor
        prevButton.target = self
        prevButton.action = #selector(prevDecision)
        prevButton.setContentHuggingPriority(.required, for: .horizontal)

        nextButton.bezelStyle = .rounded
        nextButton.controlSize = .small
        nextButton.contentTintColor = theme.text.nsColor
        nextButton.target = self
        nextButton.action = #selector(nextDecision)
        nextButton.setContentHuggingPriority(.required, for: .horizontal)

        openURLButton.bezelStyle = .rounded
        openURLButton.controlSize = .small
        openURLButton.target = self
        openURLButton.action = #selector(openReferencedURL)
        openURLButton.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let headerRow = NSStackView(views: [originBadge, spacer, openURLButton, prevButton, countLabel, nextButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.setHuggingPriority(.init(1), for: .horizontal)
        headerRow.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        titleLabel.font = .systemFont(ofSize: 13.5, weight: .bold)
        titleLabel.textColor = theme.text.nsColor
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 2
        titleLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        bodyLabel.font = .systemFont(ofSize: 12)
        bodyLabel.textColor = theme.subtle.nsColor
        bodyLabel.maximumNumberOfLines = 4
        bodyLabel.lineBreakMode = .byTruncatingTail
        bodyLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        bodyLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        optionsStack.orientation = .horizontal
        optionsStack.alignment = .centerY
        optionsStack.spacing = 8
        optionsStack.setHuggingPriority(.init(1), for: .horizontal)
        optionsStack.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        textInput.placeholderString = "補足コメント / 自由入力（任意）"
        textInput.font = .systemFont(ofSize: 12)
        textInput.drawsBackground = true
        textInput.backgroundColor = theme.terminalBG.nsColor
        textInput.textColor = theme.text.nsColor
        textInput.cell?.usesSingleLineMode = true
        textInput.cell?.isScrollable = true
        textInput.delegate = self
        textInput.setContentHuggingPriority(.init(1), for: .horizontal)
        textInput.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        submitButton.bezelStyle = .rounded
        submitButton.keyEquivalent = "\r"
        submitButton.target = self
        submitButton.action = #selector(submitTapped)
        submitButton.setContentHuggingPriority(.required, for: .horizontal)
        submitButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let inputRow = NSStackView(views: [textInput, submitButton])
        inputRow.orientation = .horizontal
        inputRow.alignment = .centerY
        inputRow.spacing = 8
        inputRow.setHuggingPriority(.init(1), for: .horizontal)
        inputRow.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        errorLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true
        errorLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        errorLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        rootStack.addArrangedSubview(headerRow)
        rootStack.addArrangedSubview(titleLabel)
        rootStack.addArrangedSubview(bodyLabel)
        rootStack.addArrangedSubview(optionsStack)
        rootStack.addArrangedSubview(inputRow)
        rootStack.addArrangedSubview(errorLabel)

        headerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        titleLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        bodyLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        inputRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        let zeroHeight = heightAnchor.constraint(equalToConstant: 0)
        zeroHeight.priority = .required
        self.heightConstraint = zeroHeight

        let rootBottom = rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        self.rootBottomConstraint = rootBottom

        NSLayoutConstraint.activate([
            topBorder.topAnchor.constraint(equalTo: topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 1),
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            zeroHeight
        ])

        render()
    }

    func applyEvent(_ event: DecisionWatchEvent) {
        switch event.event {
        case "created", "updated":
            guard let d = event.decision else { return }
            if d.status != "pending" {
                removeDecision(id: d.decisionID)
                return
            }
            if let idx = decisions.firstIndex(where: { $0.decisionID == d.decisionID }) {
                decisions[idx] = d
            } else {
                decisions.append(d)
                if decisions.count == 1 {
                    currentIndex = 0
                    selectedOptionIDs = []
                    textInput.stringValue = ""
                }
            }
            isSubmitting = false
            errorLabel.isHidden = true
            render()
        case "resolved":
            if let d = event.decision {
                removeDecision(id: d.decisionID)
            }
        case "machine_down":
            decisions.removeAll()
            selectedOptionIDs.removeAll()
            isSubmitting = false
            render()
        default:
            break
        }
    }

    func removeDecision(id: String) {
        decisions.removeAll { $0.decisionID == id }
        if currentIndex >= decisions.count {
            currentIndex = max(0, decisions.count - 1)
        }
        selectedOptionIDs.removeAll()
        textInput.stringValue = ""
        isSubmitting = false
        errorLabel.isHidden = true
        render()
    }

    func setSubmissionResult(success: Bool, message: String, decisionID: String) {
        isSubmitting = false
        if success {
            removeDecision(id: decisionID)
        } else {
            errorLabel.stringValue = message.isEmpty ? "回答の送信に失敗しました" : message
            errorLabel.isHidden = false
            submitButton.isEnabled = true
        }
    }

    private func currentDecision() -> DecisionPayload? {
        guard !decisions.isEmpty, currentIndex >= 0, currentIndex < decisions.count else { return nil }
        return decisions[currentIndex]
    }

    private func render() {
        guard let d = currentDecision() else {
            isHidden = true
            rootStack.isHidden = true
            rootBottomConstraint?.isActive = false
            heightConstraint?.isActive = true
            return
        }

        heightConstraint?.isActive = false
        rootBottomConstraint?.isActive = true
        rootStack.isHidden = false
        isHidden = false

        var originParts: [String] = []
        if let ws = d.origin?.workspaceLabel, !ws.isEmpty { originParts.append(ws) }
        if let agent = d.origin?.agent, !agent.isEmpty { originParts.append(agent) }
        if let pane = d.origin?.paneID, !pane.isEmpty { originParts.append(pane) }
        originBadge.stringValue = originParts.isEmpty ? "判断待ち" : "判断待ち · " + originParts.joined(separator: " / ")

        countLabel.stringValue = "\(currentIndex + 1)/\(decisions.count)"
        let hasMultiple = decisions.count > 1
        prevButton.isHidden = !hasMultiple
        nextButton.isHidden = !hasMultiple
        countLabel.isHidden = !hasMultiple

        openURLButton.isHidden = (d.firstReferencedURL == nil)

        titleLabel.stringValue = d.title
        if let body = d.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bodyLabel.stringValue = body
            bodyLabel.isHidden = false
        } else {
            bodyLabel.isHidden = true
        }

        textInput.isHidden = !d.allowText
        rebuildOptionButtons(for: d)
        updateSubmitState(for: d)
    }

    private func rebuildOptionButtons(for d: DecisionPayload) {
        for view in optionsStack.arrangedSubviews {
            optionsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for option in d.options {
            let btn = NSButton(title: option.label, target: self, action: #selector(optionTapped(_:)))
            btn.bezelStyle = .rounded
            btn.identifier = NSUserInterfaceItemIdentifier(option.id)
            btn.setButtonType(.pushOnPushOff)
            btn.state = selectedOptionIDs.contains(option.id) ? .on : .off
            btn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            if let desc = option.description, !desc.isEmpty {
                btn.toolTip = desc
            }
            optionsStack.addArrangedSubview(btn)
        }
    }

    private func updateSubmitState(for d: DecisionPayload) {
        let hasText = d.allowText && !textInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        submitButton.isEnabled = !isSubmitting && (!selectedOptionIDs.isEmpty || hasText || d.options.isEmpty)
        submitButton.title = isSubmitting ? "送信中..." : "回答する"
    }

    @objc private func optionTapped(_ sender: NSButton) {
        guard let d = currentDecision(), let id = sender.identifier?.rawValue else { return }
        if d.multiSelect {
            if selectedOptionIDs.contains(id) {
                selectedOptionIDs.remove(id)
            } else {
                selectedOptionIDs.insert(id)
            }
        } else {
            if selectedOptionIDs.contains(id) {
                selectedOptionIDs.removeAll()
            } else {
                selectedOptionIDs = [id]
            }
        }
        rebuildOptionButtons(for: d)
        updateSubmitState(for: d)
    }

    @objc private func prevDecision() {
        guard !decisions.isEmpty else { return }
        currentIndex = (currentIndex - 1 + decisions.count) % decisions.count
        selectedOptionIDs.removeAll()
        render()
    }

    @objc private func nextDecision() {
        guard !decisions.isEmpty else { return }
        currentIndex = (currentIndex + 1) % decisions.count
        selectedOptionIDs.removeAll()
        render()
    }

    @objc private func openReferencedURL() {
        guard let url = currentDecision()?.firstReferencedURL else { return }
        onOpenURL?(url)
    }

    func controlTextDidChange(_ obj: Notification) {
        if let d = currentDecision() {
            updateSubmitState(for: d)
        }
    }

    @objc private func submitTapped() {
        guard let d = currentDecision(), !isSubmitting else { return }
        let orderedSelected = d.options.map(\.id).filter { selectedOptionIDs.contains($0) }
        let trimmedText = textInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if orderedSelected.isEmpty && (!d.allowText || trimmedText.isEmpty) {
            errorLabel.stringValue = "選択肢を選ぶか自由入力してください"
            errorLabel.isHidden = false
            return
        }
        isSubmitting = true
        errorLabel.isHidden = true
        updateSubmitState(for: d)
        onSubmitAnswer?(d.decisionID, orderedSelected, d.allowText && !trimmedText.isEmpty ? trimmedText : nil)
    }
}
