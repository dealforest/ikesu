public enum BackTarget: Equatable, Sendable { case closeSettings, toList, nothing }
public enum BackNav {
    /// showingDetail は Kotlin の showList の逆（K/VolumeNav.kt:101-107）
    public static func target(showingSettings: Bool, showingDetail: Bool) -> BackTarget {
        if showingSettings { return .closeSettings }
        return showingDetail ? .toList : .nothing
    }
}
public enum RenderDefer {
    /// Kotlin と同じ名前・同じ引数（K/KeySwipe.kt:82-101）
    public static func whileEditingComment(settingsVisible: Bool, showList: Bool, commentFocused: Bool, renderedDecisionId: String?,
                                           currentDecisionId: String?, locked: Bool, submitting: Bool, allowText: Bool) -> Bool {
        !settingsVisible
            && !showList
            && commentFocused
            && renderedDecisionId != nil
            && renderedDecisionId.map { id in currentDecisionId.map { ktSame(id, $0) } ?? false } == true
            && !locked
            && !submitting
            && allowText
    }
}
public enum PanelClose {
    /// Kotlin と同じ名前・同じ引数（K/KeySwipe.kt:76-80）
    public static func afterAnswer(answeredHere: Bool, remaining: Int, sending: Int, settingsVisible: Bool) -> Bool {
        answeredHere && remaining == 0 && sending == 0 && !settingsVisible
    }
}
