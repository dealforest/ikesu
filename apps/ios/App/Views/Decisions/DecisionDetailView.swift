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

    @Environment(\.dynamicTypeSize) private var typeSize
    @AccessibilityFocusState(for: .voiceOver) private var spokenHeading: Bool   // 読み上げを、質問の見出し（鍵の時は鍵の見出し）から始める
    @Environment(\.noticeHeight) private var noticeHeight   // 重ねている物（取得の表示・知らせ）の高さ。固定しない時、末尾をその上まで上げる
    @State private var visibleHeight = 0.0     // キーボードを除いた、見えている高さ（バーの外側で測る）
    @State private var barHeight = 0.0         // 固定した回答のバーの高さ（重なりを避けるために、重ねる側へ知らせる）
    @Environment(\.accessibilityReduceMotion) private var reduceMotion   // 「視差効果を減らす」: 動かさず、位置だけ替える
    @AccessibilityFocusState(for: .voiceOver) private var outlineFocus: OutlineFocus?   // 目次で飛んだ先の見出しへ、VoiceOver の焦点を移す（ほかの支援機能の焦点は動かさない）
    /// 読み上げの焦点を見出しへ入れる、ただ1つの道。入れた回数を詳細モデルに数える（試験から見える）
    private func enterSpokenHeading() {
        spokenHeading = true
        detail.noteHeadingFocusEntered()
    }
    /// 余白に数える知らせの高さ。高さを測り終えていて（visibleHeight > 0）、固定していない時だけ。ほかは 0
    private var marginNotice: Double { visibleHeight > 0 && !barPinned ? noticeHeight : 0 }
    /// 失敗の文の移動の合図: 文と、止めた回数の組。鍵がかかっている時と、失敗の文が無い時は nil（動かさない）
    private struct FailureTarget: Equatable { let message: String; let notice: Int }
    private var failureTarget: FailureTarget? {
        guard !detail.locked, case .failed(let message) = detail.status else { return nil }
        return FailureTarget(message: message, notice: detail.failureNotice)
    }
    private var barPinned: Bool {
        AnswerBar.pinned(visibleHeight: visibleHeight, accessibilitySize: typeSize.isAccessibilitySize)
    }

    var body: some View {
        let parts = detail.parts
        let mediaRows = detail.mediaRows     // 1回だけ作り、目次の件数と本文の表示の両方へ渡す（下書きの更新で作り直さない）
        let optionRows = detail.optionRows
        let outline = DecisionOutline.entries(parts: parts, mediaCount: mediaRows.count, optionCount: optionRows.count,
                                              allowText: detail.allowText, locked: detail.locked)
        let slot = Self.outlineSlot(parts)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Self.indexedParts(parts)) { keyed in
                        if keyed.index == slot, !outline.isEmpty { outlineView(outline, parts: parts, proxy: proxy) }
                        Group {
                            // 質問の見出しには、読み上げの焦点（spokenHeading）だけを付ける。目次の飛ぶ先に見出しは無いので、outlineFocus は付けない
                            if keyed.spokenStart {
                                partView(keyed.part, firstVariable: keyed.firstVariable, mediaRows: mediaRows)
                                    .accessibilityAddTraits(.isHeader)
                                    .accessibilityFocused($spokenHeading)
                            } else {
                                partView(keyed.part, firstVariable: keyed.firstVariable, mediaRows: mediaRows)
                                    .accessibilityFocused($outlineFocus, equals: .part(keyed.key))
                            }
                        }
                        .id(OutlineFocus.part(keyed.key).anchor)
                    }
                    if slot >= parts.count, !outline.isEmpty { outlineView(outline, parts: parts, proxy: proxy) }
                    OptionRows(detail: detail, rows: optionRows)
                        .id(OutlineFocus.options.anchor)
                        .accessibilityFocused($outlineFocus, equals: .options)
                    if let guide = detail.multiSelectGuide {
                        Text(guide)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if detail.allowText && !detail.locked {
                        commentSection
                            .id(OutlineFocus.comment.anchor)
                        AttachmentSection(app: app, detail: detail)
                    }
                    if !detail.locked {   // 鍵がかかっている間は、見出しと「解除」だけ（PC の失敗の文も出さない）
                        if case .failed(let message) = detail.status {
                            Text(message)
                                .font(.body)
                                .foregroundStyle(Color.danger)
                                .textSelection(.enabled)
                                .background(TestMark(id: "mark.decisions.failure"))
                                .id("decisions.failure")
                        }
                        if !barPinned { answerButtons(glass: false) }   // 固定しない時だけ、本文の末尾に出す
                    }
                    // 固定しない時は、取得の表示・知らせの高さの分だけ、末尾を上へ上げる（末尾まで動かしても、ボタンが重ねる物の下に隠れないように）
                    if !barPinned && detail.reservedMargin > 0 {
                        Color.clear.frame(height: detail.reservedMargin + 16)
                    }
                }
                .padding()
            }
            .dismissesKeyboardOnScroll()
            .onChange(of: failureTarget) { _, new in     // 失敗の文が出た時と、押し直して止めた時（文が同じでも回数が変わる）に、そこまで動かす。文が消えた・鍵がかかった時（nil）は動かさない
                guard new != nil else { return }
                scroll(proxy, to: "decisions.failure", anchor: .bottom)
            }
        }
        // safeAreaBar は使わない: 自動で付く「端をぼかす効果」が、キーボードの動きと重なると、終わりの合図を1つ落とす（UI テストが待ち続けて止まる）
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !detail.locked && barPinned {
                answerBar
                    .background(alignment: .top) { Divider() }
                    .background(.background, ignoresSafeAreaEdges: .bottom)   // 不透明（本文が透けない）。色はパネルの地と同じ
                    .onGeometryChange(for: Double.self) { $0.size.height } action: { barHeight = $0 }
            }
        }
        // 下のバーの外側で測る。内側で測ると、バーの高さの分だけ縮んで、固定と解除を行き来する
        .onGeometryChange(for: Double.self) { proxy in
            Double(proxy.size.height - proxy.safeAreaInsets.top - proxy.safeAreaInsets.bottom)
        } action: { visibleHeight = $0 }
        .onChange(of: commentFocused) { _, on in app.setCommentFocused(on) }
        // 読み上げの焦点は、この2か所だけで動かす（開いた時に1回。鍵がかかった・開いた時）。並びや幅の変化では動かさない
        .task { if detail.headingFocusRequest(locked: detail.locked, compactWidth: app.ui.compactWidth) { enterSpokenHeading() } }
        .onChange(of: detail.locked) { _, now in
            outlineFocus = nil   // 鍵が替わったら、目次で残した焦点を捨ててから（見出しへの移動より先に）見出しへ移す
            if detail.headingFocusRequest(locked: now, compactWidth: app.ui.compactWidth) { enterSpokenHeading() }
        }
        // 余白に数えるのは、高さを測り終えていて固定していない時の知らせの高さだけ（固定中に出て消えた知らせは数えない）
        .onChange(of: marginNotice, initial: true) { _, now in detail.reserveMargin(now) }
        .onDisappear { app.setCommentFocused(false) }
        // 固定している間だけ、バーの高さを重ねる側（OverlayPresenter）へ知らせる。固定しない・鍵・閉じた時は 0
        .preference(key: AnswerBarHeight.self, value: !detail.locked && barPinned ? barHeight : 0)
    }

    /// 試験から見えるように static（internal）。並びの名前と、読み上げを始める部品をここで決める
    static func indexedParts(_ parts: [DecisionPart]) -> [IndexedPart] {
        let keys = DecisionPresentation.partKeys(parts)
        let start = DecisionPresentation.spokenStart(parts)
        let firstVariable = parts.firstIndex { if case .variable = $0 { return true } else { return false } }
        return parts.enumerated().map {
            IndexedPart(key: keys[$0.offset], part: $0.element, spokenStart: $0.offset == start, firstVariable: $0.offset == firstVariable, index: $0.offset)
        }
    }

    /// 目次を出す場所: 先頭の、場所・質問の題・見出し・接続の帯の並びの後ろ（見出しの下）。全部が見出しなら、末尾
    static func outlineSlot(_ parts: [DecisionPart]) -> Int {
        parts.firstIndex { part in
            switch part {
            case .location, .questionLabel, .heading, .readOnlyBanner: return false
            default: return true
            }
        } ?? parts.count
    }

    /// 目次の題と読み上げ。数は、件数の付く物だけ（選択肢・コメントは数えない）。読み上げは、押すと何が起きるかを言う
    static func outlineTitles(_ entry: DecisionOutline.Entry) -> (title: String, spoken: String) {
        let name: String
        switch entry.kind {
        case .warning: name = "注意"
        case .command: name = "コマンド"
        case .media: name = "資料"
        case .options: return ("選択肢", "選択肢。その場所へ移動")
        case .comment: return ("コメント", "コメント。その場所へ移動")
        }
        let count = entry.count ?? 0
        return ("\(name) \(count)", "\(name)、\(count)件。その場所へ移動")
    }

    /// 動きの決まり: 「視差効果を減らす」の時は、動かさずに位置だけ替える（アニメーションなし = nil）。そうでなければ、動かして移る。試験から見えるように static
    static func jumpAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .default
    }

    private func scroll(_ proxy: ScrollViewProxy, to id: String, anchor: UnitPoint) {
        withAnimation(Self.jumpAnimation(reduceMotion: reduceMotion)) { proxy.scrollTo(id, anchor: anchor) }
    }

    /// 目次の行。左から詰め、入らなければ次の行へ折り返す（OutlineFlowLayout）。押すと、その見出しへ飛んで、読み上げの焦点も移す
    @ViewBuilder
    private func outlineView(_ entries: [DecisionOutline.Entry], parts: [DecisionPart], proxy: ScrollViewProxy) -> some View {
        OutlineFlowLayout {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in outlineButton(entry, parts: parts, proxy: proxy) }
        }
    }

    private func outlineButton(_ entry: DecisionOutline.Entry, parts: [DecisionPart], proxy: ScrollViewProxy) -> some View {
        let names = Self.outlineTitles(entry)
        return Button {
            jump(entry.target, parts: parts, proxy: proxy)
        } label: {
            Text(names.title).font(.footnote.bold()).borderedTouchLabel()
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(names.spoken)
        .accessibilityIdentifier("decisions.outline.\(entry.kind)")
        .background(TestMark(id: "mark.decisions.outline.\(entry.kind)", text: names.title))
    }

    /// 飛ぶ先へ動き、読み上げの焦点をその見出しへ移す。飛ぶだけ（折りたたまない・省かない・順を変えない）
    private func jump(_ target: DecisionOutline.Target, parts: [DecisionPart], proxy: ScrollViewProxy) {
        let focus: OutlineFocus
        switch target {
        case .part(let index): focus = .part(DecisionPresentation.partKeys(parts)[index])
        case .options: focus = .options
        case .comment: focus = .comment
        }
        detail.noteOutlineJump()
        scroll(proxy, to: focus.anchor, anchor: .top)
        outlineFocus = focus
    }

    @ViewBuilder
    private func partView(_ part: DecisionPart, firstVariable: Bool = false, mediaRows: [MediaRow]) -> some View {
        switch part {
        case .location(let text):
            Text(text).font(.footnote).foregroundStyle(.secondary)
        case .lockedHeading(let text):
            Text(text).font(.headline).textSelection(.enabled)
        case .lockedNote:
            LockedNoteView(app: app).background(TestMark(id: "mark.decisions.locked"))
        case .readOnlyBanner(let connected):
            ReadOnlyBannerView(app: app, connected: connected, showsResumeButton: detail.showsResumeButton, draftKeptNote: detail.draftKeptNote).background(TestMark(id: "mark.decisions.readonly"))
        case .questionLabel(let text):
            Text(text).font(.subheadline).foregroundStyle(.secondary).background(TestMark(id: "mark.decisions.question"))
        case .heading(let text):
            Text(Self.linkified(text)).font(.headline).textSelection(.enabled)
                .background(TestMark(id: "mark.decisions.heading"))
        case .unitsHeading(let text):
            Text(text).font(.subheadline.bold())
                .background(TestMark(id: "mark.decisions.units.heading", text: text))
        case .unit(let unit):
            unitView(unit)
        case .permission(let label, let text):
            if label == "コマンド" {
                VStack(alignment: .leading, spacing: 4) {
                    commandHeading("確認するコマンド", id: "mark.decisions.heading.command")
                    Text(Self.languageTagged(text))
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(Color.danger)
                        .textSelection(.enabled)
                        .speechAlwaysIncludesPunctuation()
                        .background(TestMark(id: "mark.decisions.command.text"))
                }
            } else if label == "警告" {
                VStack(alignment: .leading, spacing: 4) {
                    warningHeading(id: "mark.decisions.heading.caution")
                    Text(Self.linkified(text)).textSelection(.enabled)
                }
            } else {
                Text(Self.linkified(text)).textSelection(.enabled)
            }
        case .variable(let text):
            VStack(alignment: .leading, spacing: 4) {
                if firstVariable { commandHeading("変数", id: "mark.decisions.heading.variable") }
                Text(Self.languageTagged(text))
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                    .textSelection(.enabled)
                    .speechAlwaysIncludesPunctuation()
            }
        case .detail(let text):
            Text(Self.linkified(text)).textSelection(.enabled)
        case .warning(let text):
            VStack(alignment: .leading, spacing: 4) {
                warningHeading(id: "mark.decisions.heading.caution")
                Text(Self.linkified(text)).foregroundStyle(Color.danger).textSelection(.enabled)
            }
        case .body(let text):
            Text(Self.linkified(text)).textSelection(.enabled).accessibilityIdentifier("decisions.body")
        case .media:
            mediaSection(mediaRows)
        case .deadline(let text):
            Text(text).font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// コマンドの見出し（「変数」「確認するコマンド」）。`.isHeader` は付けない（開いた時の読み上げの始まりは、題だけ）
    /// 見出しの文字と、試験の目印の文字は、同じ値（title）から作る。見えている文字を変えると、目印も変わる
    private func commandHeading(_ title: String, id: String) -> some View {
        Text(title).font(.footnote.bold()).background(TestMark(id: id, text: title))
    }

    /// 危険なコマンドの見出し（赤い三角と「注意」）
    private func warningHeading(id: String) -> some View {
        let title = "注意"
        return Label(title, systemImage: "exclamationmark.triangle").font(.footnote.bold()).foregroundStyle(Color.danger)
            .background(TestMark(id: id, text: title))
    }

    /// 折り返しの言語を、コマンドの原文に付ける。日本語の言語にすると、単語の途中で折っても原文に無い「-」を足さない（写真で確かめた）。承認する中身だけに付ける。題・本文には付けない（ほかの言語の字の形が変わるため）
    static func languageTagged(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        attributed.languageIdentifier = "ja"
        return attributed
    }

    @ViewBuilder
    private func unitView(_ unit: CommandUnit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if unit.flagged { warningHeading(id: "mark.decisions.heading.caution") }
            Text(Self.languageTagged(unit.line))
                .font(.body)
                .foregroundStyle(unit.flagged ? Color.danger : Color.primary)
                .textSelection(.enabled)
                .speechAlwaysIncludesPunctuation()
                .background(TestMark(id: "mark.decisions.unit.line"))
            if !unit.variables.isEmpty { commandHeading("変数", id: "mark.decisions.heading.variable") }
            ForEach(Array(unit.variables.enumerated()), id: \.offset) { _, variable in
                Text(Self.languageTagged(variable))
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                    .textSelection(.enabled)
                    .speechAlwaysIncludesPunctuation()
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
    private func mediaSection(_ rows: [MediaRow]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(indexedMedia(rows)) { keyed in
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
                .accessibilityFocused($outlineFocus, equals: .comment)
                .background(TestMark(id: "mark.decisions.comment.heading", text: "コメント（任意）"))
            Text("コメントを入力").font(.footnote).foregroundStyle(.secondary)
            TextEditor(text: commentBinding)
                .scrollContentBackground(.hidden)   // 既定の背景は、iPhone のシートの中では地と同じ色になり、欄が見えない
                .scrollDismissesKeyboard(.interactively)   // 欄の中を送っても閉じない（長いコメントを書いている途中で閉じない）
                .frame(minHeight: 96)
                .padding(4)
                .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 8))
                .disabled(!detail.canEdit)
                .allowsHitTesting(detail.canEdit)
                .focused($commentFocused)
                .accessibilityIdentifier("decisions.comment")
            // 途中の文字は、欄の下（🎤 の行の上）に出す。下書き（TextEditor の文字）には入れない
            if let partial = VoiceButton.shownPartial(voice, owner: .comment(decisionId: detail.decisionId)) {
                Text(verbatim: partial)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .accessibilityIdentifier("decisions.voice.partial")
                    .background(TestMark(id: "mark.decisions.voice.partial", text: partial))
            }
            HStack {
                Spacer()
                VoiceButton(voice: voice,
                            owner: .comment(decisionId: detail.decisionId),
                            canStart: detail.canStartVoice,
                            start: { voice.startForComment(detail) })
            }
        }
    }

    /// 選んだ内容の1行 + 2つのボタン（下に固定する時だけ出す）
    private var answerBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let summary = detail.answerSummary {
                Text(verbatim: summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier("decisions.summary")
                    .background(TestMark(id: "mark.decisions.summary"))
            }
            answerButtons(glass: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(TestMark(id: "mark.decisions.answerBar"))
    }

    /// 3つのボタン（回答する・あとで・10分後）。入る幅なら横に並べ、入らなければ「回答する」の下に「あとで・10分後」を並べ、
    /// 最大の文字でその2段目も入らない時だけ、縦に3つ積む（バーと本文の末尾が、同じこの部品を使う）。glass は固定している時
    private func answerButtons(glass: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            answerStatusLine   // 回答の状態の1行（ボタンのすぐ上。固定のバーと末尾が、同じこの部品を使う）
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { answerButton(glass: glass); laterButton(glass: glass); remindButton(glass: glass) }
                VStack(alignment: .leading, spacing: 10) {
                    answerButton(glass: glass)
                    HStack(spacing: 10) { laterButton(glass: glass); remindButton(glass: glass) }
                }
                VStack(alignment: .leading, spacing: 10) { answerButton(glass: glass); laterButton(glass: glass); remindButton(glass: glass) }
            }
        }
    }

    /// 回答の状態の1行（送信中・送信待ち・確認待ち・回答しました・失敗の後の下書き）。出す文は DecisionDetailModel.answerStateNote の1か所
    @ViewBuilder
    private var answerStatusLine: some View {
        if let note = detail.answerStateNote {
            Text(note)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("decisions.answerState")
                .background(TestMark(id: "mark.decisions.answerState", text: note))
        }
    }

    /// 「回答する」。形は固定（glass）か末尾（bordered）で決まり、目立つかは地の色（tint）と文字の色で替える。形は替えない（作り直すと、押した分や読み上げの焦点が消える）。
    /// 目立たせるのは、押せて録音・画像の読み込みが終わっている時だけ。処理中は目立たせず、押すと今の理由の知らせが出る（押せなくはしない）
    @ViewBuilder
    private func answerButton(glass: Bool) -> some View {
        let busy = voice.owner == .comment(decisionId: detail.decisionId) || detail.attachmentLoading
        let strong = Self.answerIsEmphasized(canAnswer: detail.canAnswer, busy: busy)
        let base = Button {
            detail.answer(voiceBusy: voice.owner == .comment(decisionId: detail.decisionId))
        } label: {
            answerLabel(strong: strong, busy: busy)
        }
        .tint(strong ? Color.accentColor : Color(.secondarySystemFill))
        .disabled(!detail.canAnswer)
        .accessibilityIdentifier("decisions.answer")
        .background(TestMark(id: "mark.decisions.answer"))
        if glass { base.buttonStyle(.glassProminent) } else { base.buttonStyle(.borderedProminent) }
    }

    /// 「回答する」を目立たせるか。押せて、録音・画像の読み込みが終わっている時だけ。試験から見えるように static
    static func answerIsEmphasized(canAnswer: Bool, busy: Bool) -> Bool { canAnswer && !busy }

    /// 「回答する」の文字。目立つ時は緑の地の上の黒、処理中は地の上の文字の色、押せない（送信中など）時は OS の副次の色。1つの部品のまま色だけ替える
    private func answerLabel(strong: Bool, busy: Bool) -> some View {
        let color: Color = strong ? Color.onAccent : (busy ? Color.primary : Color.secondary)
        return Text(detail.answerLabel).font(.headline).foregroundStyle(color)
            .frame(maxWidth: .infinity).borderedTouchLabel()
            .background(TestMark(id: "mark.decisions.answer.label"))
            .background(TestMark(id: "mark.decisions.answer.strong", text: strong ? "1" : "0"))
    }

    /// 「10分後」（番号 7）。予約が無ければ「10分後」、予約があれば時刻（鳴っていない間）。押すと予約する・取り消す（DecisionDetailModel.remindTapped）。
    /// 読み上げは全文（app.reminders.spoken）。聞いている間と回答済みは押せない
    @ViewBuilder
    private func remindButton(glass: Bool) -> some View {
        let on = app.reminders.isSet(for: detail.decisionId)
        let base = Button { detail.remindTapped() } label: {
            Label(app.reminders.title(for: detail.decisionId), systemImage: on ? "bell.fill" : "bell")
                .borderedTouchLabel()
                .background(TestMark(id: "mark.decisions.remind.label"))
        }
        .disabled(app.reminders.asking || !detail.canRemind)
        .accessibilityLabel(app.reminders.spoken(for: detail.decisionId))
        .accessibilityIdentifier("decisions.remind")
        .background(TestMark(id: "mark.decisions.remind"))
        if glass { base.buttonStyle(.glass) } else { base.buttonStyle(.bordered) }
    }

    @ViewBuilder
    private func laterButton(glass: Bool) -> some View {
        let base = Button { detail.later() } label: {
            Text("あとで").borderedTouchLabel().background(TestMark(id: "mark.decisions.later.label"))
        }
            .disabled(!detail.canLater)
            .accessibilityHint(detail.laterHint)
            .accessibilityIdentifier("decisions.later")
            .background(TestMark(id: "mark.decisions.later"))
        if glass { base.buttonStyle(.glass) } else { base.buttonStyle(.bordered) }
    }
}

/// ForEach 用。部品の名前（DecisionPresentation.partKeys）で見分ける。並びが変わっても、同じ部品は同じ id
struct IndexedPart: Identifiable {
    let key: String                 // 並びが変わっても変わらない名前（DecisionPresentation.partKeys）
    let part: DecisionPart
    let spokenStart: Bool           // 読み上げを始める部品か
    var firstVariable = false       // 変数の最初の部品か（「変数」の見出しは、ここだけに付ける）
    var index = 0                   // 並びの中の場所（目次を出す場所と比べる）
    var id: String { key }
}

/// ForEach 用。並びの番号と id を組にして見分ける
struct IndexedMedia: Identifiable {
    let index: Int
    let row: MediaRow
    var id: String { "\(index)\u{0}\(row.id)" }
}

extension EnvironmentValues {
    /// 重ねている物（取得の表示・一時の知らせ）の高さ（pt）。0 = 重ねていない。OverlayPresenter が渡す
    @Entry var noticeHeight: Double = 0
}

/// 固定した回答のバーの高さ。取得の表示・知らせを、バーの上へ持ち上げるために使う（0 = バーなし）
struct AnswerBarHeight: PreferenceKey {
    static let defaultValue = 0.0
    static func reduce(value: inout Double, nextValue: () -> Double) { value = max(value, nextValue()) }
}

/// 目次の飛ぶ先。読み上げの焦点の名前と、scrollTo の id を兼ねる（同じ値から作るので、ずれない）
enum OutlineFocus: Hashable {
    case part(String)
    case options
    case comment

    var anchor: String {
        switch self {
        // 見出しの key（ForEach の項目の id と同じ値）と重ならない名前にする。同じだと、項目の先頭（目次）へ飛んでしまう
        case .part(let key): return "decisions.outline.part." + key
        case .options: return "decisions.outline.options"
        case .comment: return "decisions.outline.comment"
        }
    }
}
