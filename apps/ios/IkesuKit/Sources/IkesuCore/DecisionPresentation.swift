import IkesuProtocol
/// コマンドの1行（approval_units の1つ。K/MainActivity.kt:258-285）
public struct CommandUnit: Equatable, Sendable {
    public let number: Int            // 1 から
    public let label: String
    public let line: String           // unitJoiner が空でなければ「<joiner> <text>」、空なら text
    public let variables: [String]    // 変数の文（PC が準備した、出してよい形の文）。flagged（赤い行）のときだけ入る。そうでなければ空
    public let flagged: Bool          // isFlaggedVerdict。赤い行
    public let notes: [String]        // flagged のときだけ unitNotes。そうでなければ空
    public let allowNote: String      // flagged でないときだけ unitAllowNote。そうでなければ ""
    public init(number: Int, label: String, line: String, variables: [String], flagged: Bool, notes: [String], allowNote: String) {
        self.number = number
        self.label = label
        self.line = line
        self.variables = variables
        self.flagged = flagged
        self.notes = notes
        self.allowNote = allowNote
    }
}
/// 詳細に「何を・どの順に出すか」（設計 3.2 の B3・B4・B10。順は K/MainActivity.kt:397-454, 524）。選択肢・コメント・添付・ボタンは入らない
public enum DecisionPart: Equatable, Sendable {
    case location(String)
    case lockedHeading(String)                      // 鍵がかかっているとき。decisionHeading(raw_title, "", kind)。この後は lockedNote だけ。**見出しだけにするときの kind は、いつも agent_prompt**（題が空なら「エージェントの質問」。K/DecisionService.kt:127, 435）
    case lockedNote                                 // 「中身と選択肢は、顔・指紋で開くと見えます。」と「顔・指紋で開く」
    case readOnlyBanner(connected: Bool)            // 閲覧のみ。connected なら「再接続しました（閲覧のみ）」と「顔・指紋で操作再開」、そうでなければ「回線が切れています · 再接続中（閲覧のみ）」
    case questionLabel(String)
    case heading(String)
    case unitsHeading(String)
    case unit(CommandUnit)   // 赤くない行は2行で省略、赤い行は全文（K/MainActivity.kt:277）
    case permission(label: String, text: String)    // permissionDetails の1つ。label が「コマンド」のものは赤・等幅。**理由・注記・警告は値だけを出す（見出し語は出さない。K/MainActivity.kt:432-437）**
    case variable(String)                           // approval_variables の1行（permission の全部の後、detail の前。等幅で出す）
    case detail(String)                             // 「<label>：<value>」
    case warning(String)                            // マシン停止・SSH の再承認・再試行の失敗・メディアの失敗（media_errors）
    case body(String)
    case media                                      // メディアの行（MediaRows）を置く位置
    case deadline(String)                           // deadlineAndCount
}
/// 選択肢の1行（設計 3.2 の B5。K/MainActivity.kt:455-495）
public struct OptionRow: Equatable, Sendable, Identifiable {
    public struct Choice: Equatable, Sendable, Identifiable { public let id: String; public let text: String; public init(id: String, text: String) { self.id = id; self.text = text } }
    public let id: String             // 今この行が表している選択肢の id（group の行は、選んでいる選択肢 → groupChoice にあるもの → 最初、の順）
    public let heading: String        // optionHeading（番号・ラベル・複数選択の印）。group の行のラベルは groupHeading
    public let supplement: String     // optionSupplement。group の行は ""
    public let group: String?         // **元の group の値**（group の行だけ。ふつうの行は nil）。画面は、これを toggleGroup(_:)・choose(group:option:)・識別子 decisions.group.<group> に使う。選び直しても変わらない（id は変わる）
    public let choices: [Choice]      // group の行だけ。行の下に開く選択肢（choiceText）。そうでなければ空
    public let checked: Bool
    public init(id: String, heading: String, supplement: String, group: String?, choices: [Choice], checked: Bool) {
        self.id = id
        self.heading = heading
        self.supplement = supplement
        self.group = group
        self.choices = choices
        self.checked = checked
    }
}
/// Kotlin の DecisionPresentation.kt と同じ名前・同じ引数（通知用の関数は移さない）
public enum DecisionPresentation {
    public static func decisionHeading(title: String, body: String, kind: String) -> String {
        let trimmedTitle = ktTrim(title)
        if !trimmedTitle.isEmpty { return trimmedTitle }
        let firstLine = ktTrim(kotlinLines(body).first ?? "")
        if !firstLine.isEmpty { return firstLine }
        switch kind {
        case "command_guard": return "コマンドの承認"
        case "tool_permission": return "ツールの許可"
        case "agent_prompt": return "エージェントの質問"
        case "ask": return "確認"
        default: return "判断待ち"
        }
    }
    public static func detailHeadingAndBody(title: String, body: String, kind: String) -> (heading: String, body: String) {
        if !ktTrim(title).isEmpty {
            let head = normalizeSpaces(title)
            let flatBody = normalizeSpaces(body)
            if ktSame(flatBody, head) { return (ktTrim(title), "") }
            if Array(flatBody.utf16).starts(with: Array(head.utf16)) {
                // Drop the leading copy of the title from the body.
                let units = Array(body.utf16)
                let target = head.utf16.filter { $0 != 0x20 }   // 空白（U+0020）だけを除く。結合文字は残す
                var consumed = 0
                var matched = 0
                while consumed < units.count && matched < target.count {
                    if !isKotlinWhitespace(units[consumed]) { matched += 1 }
                    consumed += 1
                }
                return (ktTrim(title), ktTrim(String(decoding: units[consumed...], as: UTF16.self), trailing: false))
            }
            return (ktTrim(title), body)
        }
        let lines = kotlinLines(ktTrim(body))
        let first = ktTrim(lines.first ?? "")
        if first.isEmpty { return (decisionHeading(title: "", body: "", kind: kind), "") }
        return (first, ktTrim(lines.dropFirst().joined(separator: "\n")))
    }
    public static func optionSupplement(description: String, preview: String, previewUnavailable: Bool) -> String {
        [description, preview, previewUnavailable ? "画面で確認" : ""].filter { !$0.isEmpty }.joined(separator: "\n")
    }
    public static func deadlineAndCount(deadline: String, remaining: Int) -> String {
        "\(deadline.isEmpty ? "期限なし" : deadline)　｜　ほか \(remaining) 件"
    }
    public static func permissionDetails(explanation: String, command: String, warning: String, note: String = "") -> [(label: String, text: String)] {
        [(label: "理由", text: explanation), (label: "注記", text: note), (label: "コマンド", text: command), (label: "警告", text: warning)]
            .filter { !$0.text.isEmpty }
    }
    public static func isFlaggedVerdict(_ verdict: String) -> Bool { verdict == "ask" || verdict == "block" }
    /// PC が準備した変数の文（Kotlin の variableLines）。配列でなければ空。文字列でない要素は飛ばし、空の文は除く（残りは全部、順のまま）
    public static func variableLines(_ values: [JSONValue]) -> [String] {
        values.compactMap { $0.stringValue }.filter { !$0.isEmpty }
    }
    public static func unitJoiner(_ op: String) -> String { op == "\n" ? "⏎" : op }
    /// Red lines under a flagged command row: where it hit (target), then why and which rule.
    public static func unitNotes(target: String, reason: String, rule: String) -> [String] {
        var notes: [String] = []
        if !target.isEmpty { notes.append("中で: \(target)") }
        if !reason.isEmpty || !rule.isEmpty {
            notes.append("理由: " + reason + (!reason.isEmpty && !rule.isEmpty ? " ／ " : "") + (rule.isEmpty ? "" : "規則 \(rule)"))
        }
        return notes
    }
    public static func unitAllowNote(_ verdict: String) -> String { verdict == "unjudged" ? "未判定" : "確認なし" }
    /// 読み上げを始める部品の番号（parts の中の位置）。鍵がかかっていれば .lockedHeading、そうでなければ .heading。無ければ nil
    public static func spokenStart(_ parts: [DecisionPart]) -> Int? {
        parts.firstIndex { part in
            switch part {
            case .heading, .lockedHeading: return true
            default: return false
            }
        }
    }
    /// 部品ごとの、並びが変わっても変わらない名前。見出し（.heading・.lockedHeading）は、いつも "heading"。
    /// 権限の行は見出しの文字（"permission:コマンド#0"）、警告はその文（"warning:<文>#0"）を種類に入れる。ほかは「種類の名前#その種類の中で何番目か」（例: "unit#0"・"detail#1"）
    public static func partKeys(_ parts: [DecisionPart]) -> [String] {
        var counts: [String: Int] = [:]
        return parts.map { part in
            let kind = kindName(part)
            if kind == "heading" { return kind }
            let n = counts[kind, default: 0]
            counts[kind] = n + 1
            return "\(kind)#\(n)"
        }
    }
    private static func kindName(_ part: DecisionPart) -> String {
        switch part {
        case .location: return "location"
        case .lockedHeading, .heading: return "heading"
        case .lockedNote: return "lockedNote"
        case .readOnlyBanner: return "readOnlyBanner"
        case .questionLabel: return "questionLabel"
        case .unitsHeading: return "unitsHeading"
        case .unit: return "unit"
        case .permission(let label, _): return "permission:\(label)"
        case .variable: return "variable"
        case .detail: return "detail"
        case .warning(let text): return "warning:\(text)"
        case .body: return "body"
        case .media: return "media"
        case .deadline: return "deadline"
        }
    }
    /// Option heading: multi-select rows carry a checkbox, single-select rows a check on the chosen one.
    public static func optionHeading(index: Int, label: String, multiSelect: Bool, checked: Bool) -> String {
        if multiSelect { return "\(checked ? "☑" : "☐") \(index + 1). \(label)" }
        return "\(checked ? "✓ " : "")\(index + 1). \(label)"
    }
    /// The rows a decision's options show, as option indices. Options sharing a non-empty group are
    /// alternatives of one choice (the hours of 任せる): one row at the place of the first of them, in
    /// their order (the first is the pulldown's default). Every other option is a row of its own.
    public static func optionSlots(groups: [String]) -> [[Int]] {
        var slots: [[Int]] = []
        var at: [[UInt16]: Int] = [:]   // Kotlin と同じ、UTF-16 の並びで比べる
        for (i, group) in groups.enumerated() {
            if !group.isEmpty, let slot = at[Array(group.utf16)] {
                slots[slot].append(i)
            } else {
                if !group.isEmpty { at[Array(group.utf16)] = slots.count }
                slots.append([i])
            }
        }
        return slots
    }
    public static func optionSlots(item: JSONValue) -> [[Int]] {
        optionSlots(groups: item.array("options").map { $0.string("group") })
    }
    /// A grouped row's heading: the group's button text (任せる and its scope).
    public static func groupHeading(_ groupLabel: String) -> String { groupLabel.isEmpty ? "選ぶ" : groupLabel }
    /// What a choice shows in its row's pulldown: the hours alone, else the whole label.
    public static func choiceText(choiceLabel: String, label: String) -> String { choiceLabel.isEmpty ? label : choiceLabel }
    /// Shown above the options of a multi-select decision, so it is not mistaken for a single choice.
    public static func multiSelectGuide(selected: Int) -> String {
        "複数選べます。選んだら「回答する」で送ります" + (selected > 0 ? "（\(selected)つ選択中）" : "")
    }
    /// The answer button names how many choices a multi-select answer carries.
    public static func answerLabel(multiSelect: Bool, selected: Int) -> String {
        multiSelect && selected > 0 ? "回答する（\(selected)つ）" : "回答する"
    }
    /// Whether two lists show the same on screen: only the notify flag (whether the PC shows it) may differ.
    public static func sameForDisplay(_ old: [JSONValue], _ new: [JSONValue]) -> Bool {
        old.count == new.count && zip(old, new).allSatisfy { sameJSON(withoutNotify($0), withoutNotify($1)) }
    }
    /// 上の関数を使って、詳細の部品を順に並べる。item は判断待ちの JSON。locked = 見出しだけ、readOnly = 閲覧のみ、connected = その PC とつながっているか
    public static func parts(item: JSONValue, locked: Bool, readOnly: Bool, connected: Bool) -> [DecisionPart] {
        var out: [DecisionPart] = [.location(item.string("location"))]
        if locked {
            // Only the heading arrives until the biometric signature is accepted (PROTOCOL 3.4).
            out.append(.lockedHeading(decisionHeading(title: item.string("raw_title"), body: "", kind: "agent_prompt")))
            out.append(.lockedNote)
            return out
        }
        if readOnly { out.append(.readOnlyBanner(connected: connected)) }
        let question = item.string("question_label")
        if !ktTrim(question).isEmpty { out.append(.questionLabel(question)) }
        let (heading, rest) = detailHeadingAndBody(title: item.string("title"), body: item.string("body"), kind: item.string("kind"))
        out.append(.heading(heading))

        // approval_units は1つでも無ければ、コマンドは approval_command を出す（K/MainActivity.kt:412-416）。
        let units = item.array("approval_units")
        if !units.isEmpty {
            let unitsHeading = item.string("approval_units_heading")
            if !unitsHeading.isEmpty { out.append(.unitsHeading(unitsHeading)) }
            for (index, unit) in units.enumerated() {
                guard case .object = unit else { continue }
                out.append(.unit(commandUnit(unit, number: index + 1)))
            }
        }
        for detail in permissionDetails(explanation: item.string("permission_explanation"),
                                        command: units.isEmpty ? item.string("approval_command") : "",
                                        warning: item.string("permission_warning"),
                                        note: item.string("permission_command_note")) {
            out.append(.permission(label: detail.label, text: detail.text))
        }
        for line in variableLines(item.array("approval_variables")) {
            out.append(.variable(line))
        }
        for detail in item.array("details") {
            guard case .object = detail else { continue }
            out.append(.detail("\(detail.string("label"))：\(detail.string("value"))"))
        }
        if item.bool("machine_down") { out.append(.warning("出どころのマシンに接続できないため送れません")) }
        let reauthURL = item.string("reauth_url")
        if !reauthURL.isEmpty {
            let text = "SSH の再承認が必要です\n\(reauthURL)"
            out.append(.warning(text))
        }
        let retryError = item.string("retry_error")
        if !retryError.isEmpty { out.append(.warning(retryError)) }
        if !rest.isEmpty { out.append(.body(rest)) }
        out.append(.media)
        for error in item.array("media_errors") {
            if case .string(let message) = error, !message.isEmpty { out.append(.warning(message)) }
        }
        out.append(.deadline(deadlineAndCount(deadline: item.string("deadline"), remaining: Int(clamping: item.int("queue_remaining")))))
        return out
    }
    /// 選択肢の行。selected は選んでいる選択肢の id、groupChoice は group ごとに、開いた選択肢から選んだ id
    public static func optionRows(item: JSONValue, selected: [String], groupChoice: [ExactText: String]) -> [OptionRow] {
        let options = item.array("options")
        let multiSelect = item.bool("multi_select")
        // 選んだ物は、UTF-16 の並びの Set に1回だけ作る（行ごとに一覧を探すと、選択肢の数の2乗になる）
        let chosen = Set(selected.map { Array($0.utf16) })
        func isChosen(_ id: String) -> Bool { chosen.contains(Array(id.utf16)) }
        var rows: [OptionRow] = []
        for (index, members) in optionSlots(item: item).enumerated() {
            let option = options[members[0]]
            guard case .object = option else { continue }
            if members.count == 1 {
                let id = option.string("id")
                let checked = isChosen(id)
                rows.append(OptionRow(
                    id: id,
                    heading: optionHeading(index: index, label: option.string("label"), multiSelect: multiSelect, checked: checked),
                    supplement: optionSupplement(description: option.string("description"), preview: option.string("preview"),
                                                 previewUnavailable: option.bool("preview_unavailable")),
                    group: nil, choices: [], checked: checked))
                continue
            }
            // Options sharing a group are one row: its button text and a pulldown (K/MainActivity.kt:465-495).
            let group = option.string("group")
            let ids = members.map { options[$0].string("id") }
            let checked = ids.contains { isChosen($0) }
            let id = ids.first { isChosen($0) }
                ?? groupChoice[ExactText(group)].flatMap { ktContains(ids, $0) ? $0 : nil }
                ?? ids[0]
            rows.append(OptionRow(
                id: id,
                heading: optionHeading(index: index, label: groupHeading(option.string("group_label")), multiSelect: multiSelect, checked: checked),
                supplement: "",
                group: group,
                choices: members.map { member in
                    let choice = options[member]
                    return OptionRow.Choice(id: choice.string("id"), text: choiceText(choiceLabel: choice.string("choice_label"), label: choice.string("label")))
                },
                checked: checked))
        }
        return rows
    }

    private static func commandUnit(_ unit: JSONValue, number: Int) -> CommandUnit {
        let verdict = unit.string("verdict")
        let flagged = isFlaggedVerdict(verdict)
        let joiner = unitJoiner(unit.string("op"))
        return CommandUnit(
            number: number,
            label: unit.string("label"),
            line: (joiner.isEmpty ? "" : "\(joiner) ") + unit.string("text"),
            variables: flagged ? variableLines(unit.array("variables")) : [],   // 赤い行だけ（そうでなければ、変数は出さない）
            flagged: flagged,
            notes: flagged ? unitNotes(target: unit.string("target"), reason: unit.string("reason"), rule: unit.string("rule")) : [],
            allowNote: flagged ? "" : unitAllowNote(verdict))
    }
    private static func withoutNotify(_ value: JSONValue) -> JSONValue {
        guard case .object(var fields) = value else { return value }
        fields.removeValue(forKey: "notify")
        return .object(fields)
    }
}

// MARK: Kotlin と同じ文字の決まり（trim・isBlank は Char.isWhitespace、\s は Unicode の空白、lines() は改行で割る）

/// Kotlin の Char.isWhitespace || Char.isSpaceChar（UTF-16 の1単位）
private func isKotlinWhitespace(_ unit: UInt16) -> Bool {
    if (0x09...0x0D).contains(unit) || (0x1C...0x1F).contains(unit) { return true }
    guard let scalar = Unicode.Scalar(unit) else { return false }
    switch scalar.properties.generalCategory {
    case .spaceSeparator, .lineSeparator, .paragraphSeparator: return true
    default: return false
    }
}

/// Kotlin の trim()（既定は両端）。trailing: false で先頭だけ（trimStart）
private func ktTrim(_ text: String, trailing: Bool = true) -> String {
    let units = Array(text.utf16)
    var lo = 0
    var hi = units.count
    while lo < hi && isKotlinWhitespace(units[lo]) { lo += 1 }
    if trailing { while hi > lo && isKotlinWhitespace(units[hi - 1]) { hi -= 1 } }
    return String(decoding: units[lo..<hi], as: UTF16.self)
}

/// Kotlin の replace(Regex("\\s+"), " ").trim()。\s は、Android の実機に合わせて Unicode の空白（全角の空白を含む）。
/// ASCII だけで見ると、題に全角の空白がある時に、本文の頭の1文字まで消してしまう
private func normalizeSpaces(_ text: String) -> String {
    var out = String.UnicodeScalarView()
    var previousWasSpace = false
    for scalar in text.unicodeScalars {
        if scalar.properties.isWhitespace {
            if !previousWasSpace { out.append(" ") }
            previousWasSpace = true
        } else {
            out.append(scalar)
            previousWasSpace = false
        }
    }
    return ktTrim(String(out))
}

/// Kotlin の lines() / lineSequence()。改行は \n・\r・\r\n の3つだけ（Swift の Character の isNewline は使わない: 改行の直後の結合文字で続けて1つになるため）
private func kotlinLines(_ text: String) -> [String] {
    let units = Array(text.utf16)
    var lines: [String] = []
    var start = 0
    var index = 0
    while index < units.count {
        if units[index] == 0x0A || units[index] == 0x0D {
            lines.append(String(decoding: units[start..<index], as: UTF16.self))
            if units[index] == 0x0D && index + 1 < units.count && units[index + 1] == 0x0A { index += 1 }
            start = index + 1
        }
        index += 1
    }
    lines.append(String(decoding: units[start...], as: UTF16.self))
    return lines
}

/// Kotlin の String の == と同じ（UTF-16 の並びが同じ）。Swift の == は結合文字を同じ扱いにするので使わない
func ktSame(_ a: String, _ b: String) -> Bool {
    a.utf16.elementsEqual(b.utf16)
}

/// Kotlin の list.contains（String）と同じ
func ktContains(_ list: [String], _ value: String) -> Bool {
    list.contains { ktSame($0, value) }
}

/// Kotlin で JSON を文字列にして比べる結果と同じ（キーも値の文字も UTF-16 で比べる）
private func sameJSON(_ a: JSONValue, _ b: JSONValue) -> Bool {
    switch (a, b) {
    case let (.string(x), .string(y)):
        return ktSame(x, y)
    case let (.array(x), .array(y)):
        return x.count == y.count && zip(x, y).allSatisfy { sameJSON($0, $1) }
    case let (.object(x), .object(y)):
        guard x.count == y.count else { return false }
        // 添字で引いてから、見つかったキーを UTF-16 で確かめる（辞書は、結合文字の違うキーを1つにまとめるので、確かめが要る）
        return x.allSatisfy { key, value in
            guard let index = y.index(forKey: key), ktSame(y[index].key, key) else { return false }
            return sameJSON(value, y[index].value)
        }
    default:
        return a == b
    }
}

/// UTF-16 の並びで見分ける文字（Kotlin の文字列の比べ方）。Swift の String は、合成済みの文字と結合文字の並びを同じと見るので、PC から来た名前を辞書のキーにする時は、これを使う
public struct ExactText: Hashable, Sendable, ExpressibleByStringLiteral {
    private let units: [UInt16]
    public init(_ text: String) { units = Array(text.utf16) }
    public init(stringLiteral value: String) { self.init(value) }
}
