package core

import (
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unicode"
	"unicode/utf16"
	"unicode/utf8"

	"github.com/kazuph/ikesu/internal/api"
)

// DefaultLaterDuration is the default snooze period ("あとで").
const DefaultLaterDuration = 10 * time.Minute

// FmtDeadline formats a decision deadline like mac-dialog-decisions/spec.mjs.
func FmtDeadline(decision api.Decision, now time.Time) string {
	if decision.ExpiresUnixMS == nil || *decision.ExpiresUnixMS == 0 {
		return "期限なし"
	}
	exp := *decision.ExpiresUnixMS
	at := time.UnixMilli(exp).In(now.Location())
	remainSec := max(0, int(math.Round(float64(exp-now.UnixMilli())/1000.0)))
	var remain string
	if remainSec >= 120 {
		remain = fmt.Sprintf("%d分", int(math.Round(float64(remainSec)/60.0)))
	} else {
		remain = fmt.Sprintf("%d秒", remainSec)
	}
	return fmt.Sprintf("%02d:%02d（残り約%s）", at.Hour(), at.Minute(), remain)
}

// DurationLabel formats milliseconds as minutes or seconds.
func DurationLabel(d time.Duration) string {
	ms := d.Milliseconds()
	if ms >= 60_000 {
		return fmt.Sprintf("%d分", int(math.Round(float64(ms)/60_000.0)))
	}
	return fmt.Sprintf("%d秒", max(1, int(math.Round(float64(ms)/1000.0))))
}

// SourceLabel returns the badge line describing the originator or kind.
func SourceLabel(decision api.Decision) string {
	if decision.Origin != nil && decision.Origin.Agent != "" {
		return "🤖 " + decision.Origin.Agent
	}
	switch decision.Kind {
	case "command_guard":
		return "🛡 危険コマンドの承認"
	case "tool_permission":
		return "🔐 ツールの許可"
	case "agent_prompt":
		return "💬 エージェントの質問"
	case "ask":
		return "❓ 確認"
	default:
		return ""
	}
}

// LocationLabel builds the "host｜project｜space｜pane" summary string.
func LocationLabel(decision api.Decision, machine Machine) string {
	var origin api.DecisionOrigin
	if decision.Origin != nil {
		origin = *decision.Origin
	}
	id := machine.ID
	if id == "" {
		id = origin.Machine
	}
	host := "不明"
	switch {
	case id == "local":
		host = "ローカル"
	case machine.Label != "":
		host = machine.Label
	case id != "":
		host = id
	}
	project := "不明"
	if origin.Cwd != "" {
		project = filepath.Base(origin.Cwd)
	}
	space := origin.WorkspaceLabel
	if space == "" {
		space = "不明"
	}
	var pane string
	if origin.OutsidePane {
		pane = "ペインの外"
	} else {
		var parts []string
		if p := firstNonEmpty(origin.PaneLabel, origin.PaneID); p != "" {
			parts = append(parts, p)
		}
		if origin.Agent != "" {
			parts = append(parts, origin.Agent)
		}
		pane = strings.Join(parts, " / ")
		if pane == "" {
			pane = "不明"
		}
	}
	raw := []string{host, project, space, pane}
	filtered := make([]string, 0, len(raw))
	for i, part := range raw {
		if i == 0 || part != raw[i-1] {
			filtered = append(filtered, part)
		}
	}
	return strings.Join(filtered, "｜")
}

// IsClaudeCommandPermission reports whether decision is a Claude shell tool permission with a command.
func IsClaudeCommandPermission(decision api.Decision) bool {
	return decision.Kind == "tool_permission" &&
		decision.Origin != nil &&
		decision.Origin.Agent == "claude" &&
		decision.Origin.Tool != "" &&
		decision.Origin.Command != ""
}

// ApprovalCommand returns the command displayed in the approval box, if any.
func ApprovalCommand(decision api.Decision) string {
	if decision.Kind == "command_guard" || IsClaudeCommandPermission(decision) {
		if decision.Origin != nil {
			return decision.Origin.Command
		}
	}
	return ""
}

var unsafeTargetRe = regexp.MustCompile("['\"`$\\\\\n]")

func utf16Len(s string) int {
	n := 0
	for _, r := range s {
		if l := utf16.RuneLen(r); l > 0 {
			n += l
		} else {
			n++
		}
	}
	return n
}

func approvalTargetPrefix(decision api.Decision) (cmd, target string, ok bool) {
	cmd = ApprovalCommand(decision)
	if cmd == "" {
		return "", "", false
	}
	if decision.Origin != nil {
		target = decision.Origin.TargetCommand
	}
	if target == "" || target == cmd {
		return cmd, cmd, true
	}
	if strings.Contains(cmd, "***") || unsafeTargetRe.MatchString(target) {
		return "", "", false
	}
	_, firstSize := utf8.DecodeRuneInString(cmd)
	if !strings.HasPrefix(cmd, target) || strings.Contains(cmd[firstSize:], target) {
		return "", "", false
	}
	rest := cmd[len(target):]
	if strings.HasPrefix(rest, "\n") || hasLeadingCommandOp(rest) {
		return cmd, target, true
	}
	return "", "", false
}

// ApprovalTargetRange locates target_command when it is a clean top-level prefix of approval_command.
// Start and Length are UTF-16 code units, matching NSString/NSRange in the Mac dialog.
func ApprovalTargetRange(decision api.Decision) *ApprovalRange {
	_, target, ok := approvalTargetPrefix(decision)
	if !ok {
		return nil
	}
	return &ApprovalRange{Start: 0, Length: utf16Len(target)}
}

// ApprovalTargetRuneRange locates target_command in Unicode code points (runes)
// for human-facing character counts such as Slack summaries.
func ApprovalTargetRuneRange(decision api.Decision) *ApprovalRange {
	_, target, ok := approvalTargetPrefix(decision)
	if !ok {
		return nil
	}
	return &ApprovalRange{Start: 0, Length: utf8.RuneCountInString(target)}
}

func hasLeadingCommandOp(rest string) bool {
	trimmed := strings.TrimLeftFunc(rest, func(r rune) bool { return r != '\n' && unicode.IsSpace(r) })
	if trimmed == "" {
		return false
	}
	return strings.HasPrefix(rest, "\n") ||
		strings.HasPrefix(trimmed, "&&") ||
		strings.HasPrefix(trimmed, "||") ||
		(strings.HasPrefix(trimmed, "|") && !strings.HasPrefix(trimmed, "||")) ||
		strings.HasPrefix(trimmed, ";")
}

// ApprovalUnits validates and returns command_guard per-line units, matching spec.mjs.
func ApprovalUnits(decision api.Decision) []api.CommandUnit {
	if decision.Kind != "command_guard" || decision.Origin == nil || len(decision.Origin.CommandUnits) == 0 {
		return nil
	}
	units := make([]api.CommandUnit, 0, len(decision.Origin.CommandUnits))
	for _, item := range decision.Origin.CommandUnits {
		switch item.Op {
		case "", "&&", "||", "|", ";", "\n":
		default:
			return nil
		}
		if item.Label == "" {
			return nil
		}
		switch item.Verdict {
		case "allow", "ask", "block", "unjudged":
		default:
			return nil
		}
		units = append(units, item)
	}
	return units
}

// ApprovalUnitsHeading formats the heading for flagged command lines.
func ApprovalUnitsHeading(units []api.CommandUnit, origin *api.DecisionOrigin) string {
	if len(units) == 0 {
		return ""
	}
	var flagged []string
	for i, u := range units {
		if u.Verdict == "ask" || u.Verdict == "block" {
			flagged = append(flagged, fmt.Sprintf("%d", i+1))
		}
	}
	if len(flagged) == 0 {
		var rule, reason string
		if origin != nil {
			rule = origin.GuardRule
			reason = origin.GuardReason
		}
		head := "行を特定できない"
		if rule != "" {
			head += fmt.Sprintf("（規則 %s）", rule)
		}
		if reason != "" {
			head += "\n" + reason
		}
		return head
	}
	return fmt.Sprintf("%d行のうち %s行目が確認対象", len(units), strings.Join(flagged, "・"))
}

// ApprovalVariables returns the values of the variables the whole command reads,
// for a guard decision without a flagged line. A flagged line carries its own.
func ApprovalVariables(decision api.Decision) []string {
	if decision.Kind != "command_guard" || decision.Origin == nil {
		return nil
	}
	return decision.Origin.CommandVariables
}

var inheritedApprovalRe = regexp.MustCompile(`^申請文（(外側(?:から引き継ぎ|のコマンド [^\n]* から引き継ぎ))）\n`)
var approvalFieldCandidateRe = regexp.MustCompile(`(対象プロジェクト|必要な理由|実施内容|確認済み|戻し方)[:：]`)

// ApprovalFields extracts structured Japanese command-guard request fields outside quotes.
func ApprovalFields(body string) []ApprovalField {
	text := body
	var inherited string
	if m := inheritedApprovalRe.FindStringSubmatchIndex(text); m != nil {
		inherited = text[m[2]:m[3]]
		text = text[m[1]:]
	}
	labels := map[string]string{
		"対象プロジェクト": "対象",
		"必要な理由":    "理由",
		"実施内容":     "内容",
		"確認済み":     "確認済み",
		"戻し方":      "戻し方",
	}
	order := map[string]int{
		"対象プロジェクト": 0,
		"必要な理由":    1,
		"実施内容":     2,
		"確認済み":     3,
		"戻し方":      4,
	}
	quotes := map[rune]rune{'\'': '\'', '"': '"', '`': '`', '「': '」', '『': '』'}

	type matchSpan struct {
		start int
		end   int
		key   string
	}
	locs := approvalFieldCandidateRe.FindAllStringSubmatchIndex(text, -1)
	matches := make([]matchSpan, 0, len(locs))
	runes := []rune(text)
	byteToRune := make([]int, len(text)+1)
	ri := 0
	for bi := range text {
		byteToRune[bi] = ri
		ri++
	}
	byteToRune[len(text)] = ri

	cursor := 0
	var closing rune
	escaped := false
	for _, loc := range locs {
		targetRune := byteToRune[loc[0]]
		for ; cursor < targetRune; cursor++ {
			ch := runes[cursor]
			if escaped {
				escaped = false
				continue
			}
			if ch == '\\' {
				escaped = true
				continue
			}
			if closing != 0 && ch == closing {
				closing = 0
			} else if closing == 0 {
				if c, ok := quotes[ch]; ok {
					closing = c
				}
			}
		}
		if closing == 0 {
			matches = append(matches, matchSpan{
				start: loc[0],
				end:   loc[1],
				key:   text[loc[2]:loc[3]],
			})
		}
	}
	if len(matches) < 3 || strings.TrimSpace(text[:matches[0].start]) != "" {
		return nil
	}
	for i := 1; i < len(matches); i++ {
		if order[matches[i].key] <= order[matches[i-1].key] {
			return nil
		}
	}
	fields := make([]ApprovalField, 0, len(matches)+1)
	if inherited != "" {
		fields = append(fields, ApprovalField{Label: "申請文", Value: inherited})
	}
	for i, m := range matches {
		nextStart := len(text)
		if i+1 < len(matches) {
			nextStart = matches[i+1].start
		}
		fields = append(fields, ApprovalField{
			Label: labels[m.key],
			Value: strings.TrimSpace(text[m.end:nextStart]),
		})
	}
	return fields
}

// DecisionText normalizes title, body, and question_label cleanly without duplicate headers.
func DecisionText(decision api.Decision) (title, body, questionLabel string) {
	title = decision.Title
	if decision.Body != nil {
		body = *decision.Body
	}
	if decision.QuestionLabel != nil {
		questionLabel = *decision.QuestionLabel
	}
	if IsClaudeCommandPermission(decision) {
		return title, "", questionLabel
	}
	if decision.Kind != "agent_prompt" {
		if title == "" {
			title = decision.DecisionID
		}
		if strings.TrimSpace(body) == strings.TrimSpace(questionLabel) {
			body = ""
		}
		return title, body, questionLabel
	}
	normalize := func(s string) string {
		return strings.Join(strings.Fields(s), " ")
	}
	separateBody := strings.TrimSpace(body) != "" && normalize(body) != normalize(questionLabel)
	question := body
	if !separateBody {
		if title != "" {
			question = title
		} else {
			question = body
		}
	} else if strings.TrimSpace(questionLabel) != "" && strings.TrimSpace(title) != "" && !strings.Contains(normalize(body), normalize(title)) {
		question = title + "\n\n" + body
	}
	heading := title
	if strings.TrimSpace(questionLabel) != "" {
		heading = questionLabel
	}
	repeated := strings.HasPrefix(normalize(question), normalize(heading))
	outTitle := ""
	if strings.TrimSpace(heading) != "" && !repeated {
		outTitle = heading
	}
	return outTitle, question, ""
}

// ProjectName returns workspace label or basename(cwd).
func ProjectName(decision api.Decision) string {
	if decision.Origin == nil {
		return ""
	}
	if decision.Origin.WorkspaceLabel != "" {
		return decision.Origin.WorkspaceLabel
	}
	if decision.Origin.Cwd != "" {
		return filepath.Base(decision.Origin.Cwd)
	}
	return ""
}

// DecisionKey uniquely identifies a decision across machines.
func DecisionKey(machineID, decisionID string) string {
	return machineID + " " + decisionID
}

// BuildDialogSpec builds the full DialogSpec matching mac-dialog-decisions/spec.mjs.
func BuildDialogSpec(decision api.Decision, machine Machine, queueRemaining int, later time.Duration, now time.Time) DialogSpec {
	if later <= 0 {
		later = DefaultLaterDuration
	}
	var origin api.DecisionOrigin
	if decision.Origin != nil {
		origin = *decision.Origin
	}
	details := make([]DetailField, 0, 5)
	if origin.Command != "" && decision.Kind != "command_guard" && ApprovalCommand(decision) == "" {
		details = append(details, DetailField{Label: "コマンド", Value: origin.Command, Monospace: true})
	}
	if origin.TargetCommand != "" && origin.TargetCommand != origin.Command && decision.Kind != "command_guard" {
		details = append(details, DetailField{Label: "対象コマンド", Value: origin.TargetCommand, Monospace: true})
	}
	if origin.Cwd != "" {
		details = append(details, DetailField{Label: "場所", Value: origin.Cwd, Monospace: true})
	}
	if origin.Branch != "" {
		details = append(details, DetailField{Label: "ブランチ", Value: origin.Branch, Monospace: true})
	}
	if origin.Reason != "" && origin.Reason != "screen_prompt" && decision.Kind != "command_guard" {
		details = append(details, DetailField{Label: "理由", Value: origin.Reason})
	}
	if origin.PaneID != "" && origin.PaneLabel != "" && origin.PaneLabel != origin.PaneID {
		details = append(details, DetailField{Label: "ペイン", Value: origin.PaneID, Monospace: true})
	}

	machineID := firstNonEmpty(machine.ID, origin.Machine, "local")
	machineName := ""
	if machineID != "local" {
		machineName = firstNonEmpty(machine.Label, machineID)
	}
	units := ApprovalUnits(decision)
	project := ProjectName(decision)
	windowTitle := "ikesu 判断待ち"
	if project != "" {
		windowTitle = "ikesu 判断待ち — " + project
	}
	title, body, qLabel := DecisionText(decision)

	media := DiscoverRichContent(title, body, decision.Options)
	mediaSeen := make(map[string]bool)
	mediaSources := make([]string, 0, len(media.Links)+len(media.Images)+len(media.Videos)+len(media.Audios)+len(media.Pages))
	for _, group := range [][]string{media.Links, media.Images, media.Videos, media.Audios, media.Pages} {
		for _, item := range group {
			if !mediaSeen[item] {
				mediaSeen[item] = true
				mediaSources = append(mediaSources, item)
			}
		}
	}

	opts := make([]SpecOption, 0, len(decision.Options))
	for _, o := range decision.Options {
		label := o.Label
		if label == "" {
			label = o.ID
		}
		var desc, prev string
		if o.Description != nil {
			desc = *o.Description
		}
		if o.Preview != nil {
			prev = strings.TrimRightFunc(*o.Preview, unicode.IsSpace)
		}
		opt := SpecOption{
			ID:                 o.ID,
			Label:              label,
			Description:        desc,
			Preview:            prev,
			PreviewUnavailable: o.PreviewUnavailable,
		}
		if o.Group != "" {
			opt.Group = o.Group
			opt.GroupLabel = o.GroupLabel
			opt.ChoiceLabel = o.ChoiceLabel()
		}
		opts = append(opts, opt)
	}

	var explanation, cmdNote, warning string
	if IsClaudeCommandPermission(decision) {
		explanation = origin.Explanation
		cmdNote = "画面の表示どおり（折り返しを含む）"
		warning = origin.Warning
	}

	var deadline string
	if decision.ExpiresUnixMS != nil && *decision.ExpiresUnixMS != 0 {
		deadline = "期限 " + FmtDeadline(decision, now)
	}

	var approvalFields []ApprovalField
	if decision.Kind == "command_guard" && decision.Body != nil {
		approvalFields = ApprovalFields(*decision.Body)
	}

	displayBody := ""
	if decision.Kind != "command_guard" {
		// Audio paths stay in the body: a panel from before audio tabs lists
		// them only there.
		localMedia := make([]string, 0, len(media.Images)+len(media.Videos)+len(media.Pages))
		localMedia = append(localMedia, media.Images...)
		localMedia = append(localMedia, media.Videos...)
		localMedia = append(localMedia, media.Pages...)
		if shown := DisplayBody(body, localMedia); shown != body {
			displayBody = shown
		}
	}

	return DialogSpec{
		MediaSources:          mediaSources,
		Kind:                  decision.Kind,
		MachineID:             machineID,
		WindowTitle:           windowTitle,
		Source:                SourceLabel(decision),
		Location:              LocationLabel(decision, machine),
		ApprovalCommand:       ApprovalCommand(decision),
		ApprovalUnits:         units,
		ApprovalUnitsHeading:  ApprovalUnitsHeading(units, decision.Origin),
		ApprovalVariables:     ApprovalVariables(decision),
		PermissionExplanation: explanation,
		PermissionCommandNote: cmdNote,
		PermissionWarning:     warning,
		ApprovalTargetRange:   ApprovalTargetRange(decision),
		ApprovalFields:        approvalFields,
		Machine:               machineName,
		Title:                 title,
		Body:                  body,
		DisplayBody:           displayBody,
		QuestionLabel:         qLabel,
		Details:               details,
		Options:               opts,
		MultiSelect:           decision.MultiSelect,
		AllowText:             decision.AllowText,
		Deadline:              deadline,
		QueueRemaining:        queueRemaining,
		LaterLabel:            DurationLabel(later),
		DaemonPID:             os.Getpid(),
		DecisionID:            decision.DecisionID,
	}
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}
