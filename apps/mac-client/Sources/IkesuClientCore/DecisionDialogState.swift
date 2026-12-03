import Foundation

public struct DecisionSubmissionPayload: Equatable {
    public let decisionID: String
    public let optionIDs: [String]
    public let text: String?

    public init(decisionID: String, optionIDs: [String], text: String?) {
        self.decisionID = decisionID
        self.optionIDs = optionIDs
        self.text = text
    }
}

public struct DecisionDialogState: Equatable {
    public private(set) var decisions: [DecisionPayload] = []
    public private(set) var currentIndex: Int = 0
    public private(set) var selectedOptionIDs: Set<String> = []
    public private(set) var draftText: String = ""
    public var isSubmitting: Bool = false

    public init() {}

    public var currentDecision: DecisionPayload? {
        guard !decisions.isEmpty, currentIndex >= 0, currentIndex < decisions.count else {
            return nil
        }
        return decisions[currentIndex]
    }

    public var count: Int { decisions.count }
    public var isEmpty: Bool { decisions.isEmpty }

    public mutating func applyEvent(_ event: DecisionWatchEvent) {
        switch event.event {
        case "created", "updated", "decision_created", "decision_updated":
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
                    draftText = ""
                }
            }
            isSubmitting = false
        case "resolved", "decision_resolved":
            if let d = event.decision {
                removeDecision(id: d.decisionID)
            }
        case "machine_down":
            decisions.removeAll()
            currentIndex = 0
            selectedOptionIDs.removeAll()
            draftText = ""
            isSubmitting = false
        default:
            break
        }
    }

    public mutating func removeDecision(id: String) {
        let wasCurrent = currentDecision?.decisionID == id
        decisions.removeAll { $0.decisionID == id }
        if currentIndex >= decisions.count {
            currentIndex = max(0, decisions.count - 1)
        }
        if wasCurrent || decisions.isEmpty {
            selectedOptionIDs.removeAll()
            draftText = ""
            isSubmitting = false
        }
    }

    public mutating func selectOption(id: String) {
        guard let d = currentDecision else { return }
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
                // Single-choice agy write-in rejects simultaneous option_id + text.
                draftText = ""
            }
        }
    }

    public mutating func updateText(_ text: String) {
        draftText = text
        guard let d = currentDecision else { return }
        if !d.multiSelect && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selectedOptionIDs.removeAll()
        }
    }

    public mutating func selectPrevious() {
        guard !decisions.isEmpty else { return }
        currentIndex = (currentIndex - 1 + decisions.count) % decisions.count
        selectedOptionIDs.removeAll()
        draftText = ""
        isSubmitting = false
    }

    public mutating func selectNext() {
        guard !decisions.isEmpty else { return }
        currentIndex = (currentIndex + 1) % decisions.count
        selectedOptionIDs.removeAll()
        draftText = ""
        isSubmitting = false
    }

    public var canSubmit: Bool {
        guard let d = currentDecision, !isSubmitting else { return false }
        let hasText = d.allowText && !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return !selectedOptionIDs.isEmpty || hasText || d.options.isEmpty
    }

    public func submissionPayload() -> DecisionSubmissionPayload? {
        guard let d = currentDecision, !isSubmitting else { return nil }
        let orderedSelected = d.options.map(\.id).filter { selectedOptionIDs.contains($0) }
        let trimmedText = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let textToSend: String? = (d.allowText && !trimmedText.isEmpty) ? trimmedText : nil
        if orderedSelected.isEmpty && textToSend == nil && !d.options.isEmpty {
            return nil
        }
        return DecisionSubmissionPayload(
            decisionID: d.decisionID,
            optionIDs: orderedSelected,
            text: textToSend
        )
    }
}
