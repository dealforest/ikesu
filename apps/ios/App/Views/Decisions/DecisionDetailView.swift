import SwiftUI
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 判断待ちの1件の詳細。中身は DecisionDetailModel.parts の順に出す。選択肢・コメント・添付・回答のボタンは、モデルの値のとおりに押せるかを決める。
struct DecisionDetailView: View {
    let app: AppModel
    let detail: DecisionDetailModel
    let voice: VoiceModel
    @FocusState private var commentFocused: Bool

    /// 文中の URL をリンクにした文字（UrlFinder.find の範囲に .link を付ける。リンクになるのは http・https だけ）
    /// 前のリンクの終わりから次のリンクまで、一度だけ進む（先頭から数え直すと、リンクの数だけ本文を読むことになる）。
    /// 通常の字の並びと、リンクの字の並びを順に足していく。
    static func linkified(_ text: String) -> AttributedString {
        var result = AttributedString()
        var cursor = text.startIndex
        for range in UrlFinder.find(text) {
            let candidate = String(text[range])
            guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { continue }
            result += AttributedString(String(text[cursor..<range.lowerBound]))
            var linked = AttributedString(candidate)
            linked.link = url
            result += linked
            cursor = range.upperBound
        }
        result += AttributedString(String(text[cursor...]))
        return result
    }

    var body: some View {
        let parts = detail.parts
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(indexedParts(parts)) { keyed in
                    partView(keyed.part)
                }
                OptionRows(detail: detail, rows: detail.optionRows)
                if let guide = detail.multiSelectGuide {
                    Text(guide)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if detail.allowText && !detail.locked {
                    commentSection
                    AttachmentSection(app: app, detail: detail)
                }
                if !detail.locked {   // 鍵がかかっている間は、見出しと「解除」だけ（PC の失敗の文も出さない）
                    if case .failed(let message) = detail.status {
                        Text(message)
                            .font(.body)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .background(TestMark(id: "mark.decisions.failure"))
                    }
                    answerControls
                }
            }
            .padding()
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: commentFocused) { _, on in app.setCommentFocused(on) }
        .onDisappear { app.setCommentFocused(false) }
    }

    private func indexedParts(_ parts: [DecisionPart]) -> [IndexedPart] {
        parts.enumerated().map { IndexedPart(index: $0.offset, part: $0.element) }
    }

    @ViewBuilder
    private func partView(_ part: DecisionPart) -> some View {
        switch part {
        case .location(let text):
            Text(text).font(.footnote).foregroundStyle(.secondary)
        case .lockedHeading(let text):
            Text(text).font(.headline).textSelection(.enabled)
        case .lockedNote:
            LockedNoteView(app: app).background(TestMark(id: "mark.decisions.locked"))
        case .readOnlyBanner(let connected):
            ReadOnlyBannerView(app: app, connected: connected)
        case .questionLabel(let text):
            Text(text).font(.subheadline).foregroundStyle(.secondary)
        case .heading(let text):
            Text(Self.linkified(text)).font(.headline).textSelection(.enabled)
        case .unitsHeading(let text):
            Text(text).font(.subheadline.bold())
        case .unit(let unit):
            unitView(unit)
        case .permission(let label, let text):
            if label == "コマンド" {
                Text(text)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            } else {
                Text(Self.linkified(text)).textSelection(.enabled)
            }
        case .variable(let text):
            Text(text)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.green)
                .textSelection(.enabled)
        case .detail(let text):
            Text(Self.linkified(text)).textSelection(.enabled)
        case .warning(let text):
            Text(Self.linkified(text)).foregroundStyle(.red).textSelection(.enabled)
        case .body(let text):
            Text(Self.linkified(text)).textSelection(.enabled).accessibilityIdentifier("decisions.body")
        case .media:
            mediaSection
        case .deadline(let text):
            Text(text).font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func unitView(_ unit: CommandUnit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(unit.line)
                .font(.body)
                .foregroundStyle(unit.flagged ? Color.red : Color.primary)
                .lineLimit(unit.flagged ? nil : 2)
                .textSelection(.enabled)
            ForEach(Array(unit.variables.enumerated()), id: \.offset) { _, variable in
                Text(variable)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.green)
                    .textSelection(.enabled)
            }
            ForEach(Array(unit.notes.enumerated()), id: \.offset) { _, note in
                Text(note).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if !unit.allowNote.isEmpty {
                Text(unit.allowNote).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var mediaSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(indexedMedia(detail.mediaRows)) { keyed in
                Button {
                    detail.fetch(row: keyed.row)
                } label: {
                    Text(mediaLabel(keyed.row))
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("decisions.media.\(keyed.row.id)")
            }
        }
    }

    private func indexedMedia(_ rows: [MediaRow]) -> [IndexedMedia] {
        rows.enumerated().map { IndexedMedia(index: $0.offset, row: $0.element) }
    }

    private func mediaLabel(_ row: MediaRow) -> String {
        var text = row.name
        if let size = row.size { text += " (\(MediaText.size(size)))" }
        if let remaining = row.remaining { text += " " + remaining }
        return text
    }

    private var commentBinding: Binding<String> {
        Binding(
            get: { detail.draft.text },
            set: { newText in
                var next = detail.draft
                next.text = newText
                detail.draft = next
            })
    }

    private var commentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("コメント（任意）").font(.headline)
            Text("コメントを入力").font(.footnote).foregroundStyle(.secondary)
            TextEditor(text: commentBinding)
                .scrollContentBackground(.hidden)   // 既定の背景は、iPhone のシートの中では地と同じ色になり、欄が見えない
                .frame(minHeight: 96)
                .padding(4)
                .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 8))
                .disabled(!detail.canEdit)
                .allowsHitTesting(detail.canEdit)
                .focused($commentFocused)
                .accessibilityIdentifier("decisions.comment")
            HStack {
                Spacer()
                VoiceButton(voice: voice,
                            owner: .comment(decisionId: detail.decisionId),
                            canStart: detail.canStartVoice,
                            start: { voice.startForComment(detail) })
            }
        }
    }

    private var answerControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                detail.answer(voiceBusy: voice.owner == .comment(decisionId: detail.decisionId))
            } label: {
                Text(detail.answerLabel)
                    .font(.headline)
                    .foregroundStyle(detail.canAnswer ? Color.black : Color.secondary)   // 明るい緑の上の白は読めない
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!detail.canAnswer)
            .accessibilityIdentifier("decisions.answer")
            .background(TestMark(id: "mark.decisions.answer"))
            Button("あとで") { detail.later() }
                .buttonStyle(.bordered)
                .disabled(!detail.canLater)
                .accessibilityIdentifier("decisions.later")
        }
    }
}

/// ForEach 用。中身に id が無いので、並びの番号で見分ける
struct IndexedPart: Identifiable {
    let index: Int
    let part: DecisionPart
    var id: Int { index }
}

/// ForEach 用。並びの番号と id を組にして見分ける
struct IndexedMedia: Identifiable {
    let index: Int
    let row: MediaRow
    var id: String { "\(index)\u{0}\(row.id)" }
}
