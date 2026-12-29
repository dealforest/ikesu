package slack

import (
	"fmt"
	"math"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
)

// NumberEmojis maps 0-based option indices to Slack reaction names (:one:..:nine:).
var NumberEmojis = []string{
	"one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
}

// AttachLocalMediaEmoji is the Slack reaction added when local HTML/video files
// are referenced in a decision body and auto-upload is disabled. Reacting with
// this emoji uploads those files to the decision thread on demand.
const AttachLocalMediaEmoji = "outbox_tray"

const (
	SlackSectionTextLimit  = 2800
	SlackMessageBlockLimit = 50
	SlackMessageTextLimit  = 40000
	decisionBlockIDPrefix  = "ikesu:"
)

func decisionBlockID(decisionID string) string {
	if decisionID == "" {
		return ""
	}
	id := decisionBlockIDPrefix + decisionID
	if len(id) > 255 {
		return ""
	}
	return id
}

func contextElementTexts(block map[string]any) []string {
	if block["type"] != "context" {
		return nil
	}
	var out []string
	switch elems := block["elements"].(type) {
	case []map[string]any:
		for _, el := range elems {
			if s, ok := el["text"].(string); ok && s != "" {
				out = append(out, s)
			}
		}
	case []any:
		for _, raw := range elems {
			if el, ok := raw.(map[string]any); ok {
				if s, ok := el["text"].(string); ok && s != "" {
					out = append(out, s)
				}
			}
		}
	}
	return out
}

func messageMatchesDecision(msg SlackMessage, decisionID, botUserID string) bool {
	if decisionID == "" || msg.TS == "" {
		return false
	}
	if msg.Subtype == "tombstone" || msg.Subtype == "message_deleted" {
		return false
	}
	if msg.ThreadTS != "" && msg.ThreadTS != msg.TS {
		return false
	}
	if msg.BotID == "" && (botUserID == "" || msg.User != botUserID) {
		return false
	}
	wantBlockID := decisionBlockID(decisionID)
	for _, block := range msg.Blocks {
		if wantBlockID != "" {
			if bid, ok := block["block_id"].(string); ok && bid == wantBlockID {
				return true
			}
		}
		for _, text := range contextElementTexts(block) {
			trimmed := strings.TrimSpace(text)
			if trimmed == decisionID ||
				strings.HasSuffix(trimmed, "|  "+decisionID) ||
				strings.HasSuffix(trimmed, "| "+decisionID) ||
				strings.HasSuffix(trimmed, "|"+decisionID) {
				return true
			}
		}
	}
	return false
}

var statusTextMap = map[string]string{
	"pending":      ":hourglass_flowing_sand: 回答待ち",
	"answered":     ":white_check_mark: 決定済み",
	"expired":      ":hourglass: 期限切れ",
	"cancelled":    ":no_entry_sign: 取り消し",
	"machine_down": ":warning: マシン切断",
}

var emojiTagRe = regexp.MustCompile(`:[a-z_0-9]+:`)

// BoldLines wraps each non-empty line in Slack mrkdwn bold markers unless already delimited by *.
func BoldLines(text string) string {
	lines := strings.Split(text, "\n")
	for i, line := range lines {
		trimmed := strings.TrimSpace(line)
		if trimmed != "" && !strings.HasPrefix(trimmed, "*") && !strings.HasSuffix(trimmed, "*") {
			lines[i] = "*" + trimmed + "*"
		}
	}
	return strings.Join(lines, "\n")
}

// FmtDeadline formats a decision deadline relative to now (matching slack-decisions.mjs).
func FmtDeadline(decision api.Decision, now time.Time) string {
	if decision.ExpiresUnixMS == nil || *decision.ExpiresUnixMS == 0 {
		return "期限なし"
	}
	exp := time.UnixMilli(*decision.ExpiresUnixMS)
	remainSec := math.Max(0, math.Round(float64(*decision.ExpiresUnixMS-now.UnixMilli())/1000.0))
	remain := fmt.Sprintf("%d秒", int(remainSec))
	if remainSec >= 120 {
		remain = fmt.Sprintf("%d分", int(math.Round(remainSec/60.0)))
	}
	return fmt.Sprintf("%02d:%02d（残り約%s）", exp.Hour(), exp.Minute(), remain)
}

// OriginLines builds origin bullet lines for Slack decision blocks.
func OriginLines(decision api.Decision) []string {
	if decision.Origin == nil {
		return nil
	}
	o := decision.Origin
	if decision.Kind == "command_guard" {
		if o.Cwd != "" {
			return []string{"*場所* `" + o.Cwd + "`"}
		}
		return nil
	}
	var lines []string
	if o.Machine != "" {
		lines = append(lines, "*出どころマシン* "+o.Machine)
	}
	if o.WorkspaceLabel != "" {
		lines = append(lines, "*スペース* "+o.WorkspaceLabel)
	}
	if o.TabLabel != "" {
		lines = append(lines, "*タブ* "+o.TabLabel)
	}
	if o.PaneLabel != "" {
		lines = append(lines, "*ペイン* "+o.PaneLabel)
	}
	if o.PaneID != "" {
		lines = append(lines, "*ペインID* `"+o.PaneID+"`")
	}
	if o.Agent != "" {
		lines = append(lines, "*エージェント* `"+o.Agent+"`")
	}
	if o.Cwd != "" {
		lines = append(lines, "*ディレクトリ* `"+o.Cwd+"`")
	}
	if o.Branch != "" {
		lines = append(lines, "*ブランチ* `"+o.Branch+"`")
	}
	if o.Command != "" {
		lines = append(lines, "*コマンド* `"+o.Command+"`")
	}
	if o.Reason != "" {
		lines = append(lines, "*理由* "+o.Reason)
	}
	return lines
}

// SplitExactText splits text into UTF-16/UTF-8 safe chunks up to limit runes (never dropping text).
func SplitExactText(text string, limit int) []string {
	if limit <= 0 {
		limit = SlackSectionTextLimit
	}
	if text == "" {
		return nil
	}
	var parts []string
	for len(text) > 0 {
		count := 0
		splitIdx := len(text)
		for i := range text {
			if count == limit {
				splitIdx = i
				break
			}
			count++
		}
		parts = append(parts, text[:splitIdx])
		text = text[splitIdx:]
	}
	return parts
}

func optionDescription(opt api.DecisionOption) string {
	if opt.Description == nil {
		return ""
	}
	return *opt.Description
}

func optionPreview(opt api.DecisionOption) string {
	if opt.Preview == nil {
		return ""
	}
	return strings.TrimRight(*opt.Preview, " \t\r\n")
}

func optionEntryText(opt api.DecisionOption, index int, multiSelect bool) string {
	emoji := fmt.Sprintf("%d番", index+1)
	if index >= 0 && index < len(NumberEmojis) {
		emoji = NumberEmojis[index]
	}
	box := ""
	if multiSelect {
		box = ":white_medium_square: "
	}
	lbl := opt.Label
	if lbl == "" {
		lbl = opt.ID
	}
	label := fmt.Sprintf(":%s: %s%s", emoji, box, lbl)
	entry := label
	if desc := optionDescription(opt); desc != "" {
		entry = label + "\n> " + strings.ReplaceAll(desc, "\n", "\n> ")
	}
	if preview := optionPreview(opt); preview != "" {
		entry += "\n```\n" + strings.ReplaceAll(preview, "```", "'``'") + "\n```"
	} else if opt.PreviewUnavailable {
		entry += "\n> プレビューあり（画面で確認）"
	}
	return entry
}

// OptionBlockChunks splits numbered options cleanly into Slack section chunks <= SlackSectionTextLimit.
func OptionBlockChunks(options []api.DecisionOption, multiSelect bool) []string {
	var pieces []string
	for i, opt := range options {
		pieces = append(pieces, SplitExactText(optionEntryText(opt, i, multiSelect), SlackSectionTextLimit)...)
	}
	var chunks []string
	current := ""
	for _, piece := range pieces {
		if current != "" && utf8.RuneCountInString(current)+1+utf8.RuneCountInString(piece) > SlackSectionTextLimit {
			chunks = append(chunks, current)
			current = piece
		} else if current != "" {
			current += "\n" + piece
		} else {
			current = piece
		}
	}
	if current != "" {
		chunks = append(chunks, current)
	}
	return chunks
}

func escapeSlackMrkdwn(s string) string {
	s = strings.ReplaceAll(s, "&", "&amp;")
	s = strings.ReplaceAll(s, "<", "&lt;")
	return strings.ReplaceAll(s, ">", "&gt;")
}

func sectionBlock(kind, text string) map[string]any {
	return map[string]any{
		"type": "section",
		"text": map[string]any{
			"type": kind,
			"text": text,
		},
	}
}

func contextBlock(text string) map[string]any {
	return map[string]any{
		"type": "context",
		"elements": []map[string]any{
			{"type": "mrkdwn", "text": text},
		},
	}
}

func preformattedBlock(text string) map[string]any {
	return map[string]any{
		"type": "rich_text",
		"elements": []map[string]any{
			{
				"type":     "rich_text_preformatted",
				"elements": []map[string]any{{"type": "text", "text": text}},
			},
		},
	}
}

// BlockOptions controls BuildDecisionBlocks output.
type BlockOptions struct {
	Decision    api.Decision
	Machine     core.Machine
	Status      string
	Mention     string
	Now         time.Time
	RepeatCount int
}

// BuildDecisionBlocks renders a Slack Block Kit representation of a pending or resolved decision.
func BuildDecisionBlocks(opts BlockOptions) []map[string]any {
	decision := opts.Decision
	status := opts.Status
	if status == "" {
		status = "pending"
	}
	now := opts.Now
	if now.IsZero() {
		now = time.Now()
	}
	repeatCount := opts.RepeatCount
	if repeatCount <= 0 {
		repeatCount = 1
	}

	statusText := statusTextMap[status]
	if statusText == "" {
		statusText = status
	}
	machineLabel := core.LocationLabel(decision, opts.Machine)
	headParts := []string{machineLabel, "【" + statusText + "】判断待ち"}
	if decision.Kind != "agent_prompt" && decision.QuestionLabel != nil && *decision.QuestionLabel != "" {
		headParts = append(headParts, *decision.QuestionLabel)
	}
	if opts.Mention != "" {
		headParts = append(headParts, opts.Mention)
	}
	header := contextBlock(strings.Join(headParts, " | "))
	if bid := decisionBlockID(decision.DecisionID); bid != "" {
		header["block_id"] = bid
	}
	blocks := []map[string]any{
		header,
	}
	if repeatCount > 1 {
		blocks = append(blocks, contextBlock(fmt.Sprintf("同じ申請 %d回目", repeatCount)))
	}

	title, body, _ := core.DecisionText(decision)
	if title != "" {
		marks := 2 * (strings.Count(title, "\n") + 1)
		limit := SlackSectionTextLimit - marks
		if limit < 500 {
			limit = 500
		}
		for _, chunk := range SplitExactText(title, limit) {
			blocks = append(blocks, sectionBlock("mrkdwn", BoldLines(chunk)))
		}
	}
	if core.IsClaudeCommandPermission(decision) && decision.Origin != nil && decision.Origin.Explanation != "" {
		for _, chunk := range SplitExactText(decision.Origin.Explanation, SlackSectionTextLimit) {
			blocks = append(blocks, sectionBlock("plain_text", chunk))
		}
	}

	if units := core.ApprovalUnits(decision); len(units) > 0 {
		heading := core.ApprovalUnitsHeading(units, decision.Origin)
		headLine, headRest, hasRest := strings.Cut(heading, "\n")
		headText := "*" + headLine + "*"
		if hasRest {
			headText += "\n" + headRest
		}
		blocks = append(blocks, sectionBlock("mrkdwn", headText))

		for index, unit := range units {
			flagged := unit.Verdict == "ask" || unit.Verdict == "block"
			tag := fmt.Sprintf("`%d %s`", index+1, unit.Label)
			joiner := unit.Op
			if joiner == "\n" {
				joiner = "⏎"
			}
			var rawNotes []string
			if flagged {
				if unit.Target != "" {
					rawNotes = append(rawNotes, "中で: "+unit.Target)
				}
				if unit.Reason != "" || unit.Rule != "" {
					sep := ""
					if unit.Reason != "" && unit.Rule != "" {
						sep = " ／ "
					}
					ruleTxt := ""
					if unit.Rule != "" {
						ruleTxt = "規則 " + unit.Rule
					}
					rawNotes = append(rawNotes, "理由: "+unit.Reason+sep+ruleTxt)
				}
			} else if unit.Verdict == "unjudged" {
				rawNotes = append(rawNotes, "未判定")
			} else {
				rawNotes = append(rawNotes, "確認なし")
			}

			var noteLines []string
			for _, note := range rawNotes {
				for _, chunk := range SplitExactText(note, 500) {
					safe := escapeSlackMrkdwn(chunk)
					if flagged {
						noteLines = append(noteLines, ">"+safe)
					} else {
						noteLines = append(noteLines, "_"+safe+"_")
					}
				}
			}
			prefix := ""
			if flagged {
				prefix = "🔴 "
			}
			joinPart := ""
			if joiner != "" {
				joinPart = " " + joiner
			}
			lead := prefix + tag + joinPart
			notesText := ""
			if len(noteLines) > 0 {
				notesText = "\n" + strings.Join(noteLines, "\n")
			}
			variables := variableBlocks(unit.Variables, index)
			if len(variables) > 0 {
				// 変数の中身を、コマンドと理由の間に、別のブロックで出す。
				notesText = ""
			}
			unitLen := utf8.RuneCountInString(unit.Text)
			inline := unitLen*5 <= SlackSectionTextLimit-400 &&
				!strings.ContainsAny(unit.Text, "`\n") &&
				utf8.RuneCountInString(lead)+unitLen*5+3+utf8.RuneCountInString(notesText) <= SlackSectionTextLimit
			if inline {
				cmdText := unit.Text
				if cmdText == "" {
					cmdText = " "
				}
				blocks = append(blocks, sectionBlock("mrkdwn", fmt.Sprintf("%s `%s`%s", lead, escapeSlackMrkdwn(cmdText), notesText)))
				if len(variables) == 0 {
					noteLines = nil
				}
			} else {
				blocks = append(blocks, sectionBlock("mrkdwn", lead))
				for _, chunk := range SplitExactText(unit.Text, SlackSectionTextLimit) {
					blocks = append(blocks, preformattedBlock(chunk))
				}
			}
			blocks = append(blocks, variables...)
			page := ""
			for _, line := range noteLines {
				if page != "" && utf8.RuneCountInString(page)+1+utf8.RuneCountInString(line) > SlackSectionTextLimit {
					blocks = append(blocks, sectionBlock("mrkdwn", page))
					page = ""
				}
				if page != "" {
					page += "\n" + line
				} else {
					page = line
				}
			}
			if page != "" {
				blocks = append(blocks, sectionBlock("mrkdwn", page))
			}
		}
	} else if cmd := core.ApprovalCommand(decision); cmd != "" {
		if core.IsClaudeCommandPermission(decision) {
			blocks = append(blocks, sectionBlock("plain_text", "画面の表示どおり（折り返しを含む）"))
		}
		for _, chunk := range SplitExactText(cmd, SlackSectionTextLimit) {
			blocks = append(blocks, preformattedBlock(chunk))
		}
		if r := core.ApprovalTargetRuneRange(decision); r != nil && r.Length != utf8.RuneCountInString(cmd) {
			blocks = append(blocks, contextBlock(fmt.Sprintf("止めた部分：%d文字目から%d文字", r.Start+1, r.Length)))
		}
	}

	blocks = append(blocks, variableBlocks(core.ApprovalVariables(decision), -1)...)

	if core.IsClaudeCommandPermission(decision) && decision.Origin != nil && decision.Origin.Warning != "" {
		for _, chunk := range SplitExactText(decision.Origin.Warning, SlackSectionTextLimit) {
			blocks = append(blocks, sectionBlock("plain_text", chunk))
		}
	}

	renderBody := ""
	if decision.Kind == "agent_prompt" || core.IsClaudeCommandPermission(decision) {
		renderBody = body
	} else if decision.Body != nil {
		renderBody = *decision.Body
	}
	if renderBody != "" {
		if decision.Kind == "command_guard" {
			if fields := core.ApprovalFields(renderBody); len(fields) > 0 {
				var lines []string
				for _, f := range fields {
					lines = append(lines, fmt.Sprintf("*%s* %s", f.Label, f.Value))
				}
				renderBody = strings.Join(lines, "\n")
			}
		}
		for _, chunk := range SplitExactText(renderBody, SlackSectionTextLimit) {
			blocks = append(blocks, sectionBlock("mrkdwn", chunk))
		}
	}

	if origins := OriginLines(decision); len(origins) > 0 {
		blocks = append(blocks, sectionBlock("mrkdwn", strings.Join(origins, "\n")))
	}

	if status == "pending" {
		if len(decision.Options) > 0 {
			blocks = append(blocks, map[string]any{"type": "divider"})
			for _, chunk := range OptionBlockChunks(decision.Options, decision.MultiSelect) {
				blocks = append(blocks, sectionBlock("mrkdwn", chunk))
			}
			var hints []string
			if decision.MultiSelect {
				hints = append(hints, "複数選択: 番号リアクションをいくつでも付ける（そのまま送られる） or スレッドに「1,3」と番号を並べて返信")
			} else {
				hints = append(hints, "数字リアクションで選択 or スレッドに番号で返信")
			}
			if decision.AllowText {
				hints = append(hints, "自由記述はスレッドに文で返信")
			}
			hints = append(hints, fmt.Sprintf("番号を押してから%d秒は書き足せる（最後の番号操作から数え直し）", int(ReactionGrace.Seconds())))
			blocks = append(blocks, contextBlock(fmt.Sprintf("%s  |  ⏱️ 期限: %s  |  %s", strings.Join(hints, " / "), FmtDeadline(decision, now), decision.DecisionID)))
		} else {
			blocks = append(blocks, contextBlock(fmt.Sprintf("スレッドに返信してください  |  ⏱️ 期限: %s  |  %s", FmtDeadline(decision, now), decision.DecisionID)))
		}
		return blocks
	}

	if decision.Delivery != nil && (decision.Delivery.Status == "pending" || decision.Delivery.Status == "failed") {
		msg := "配達待ち：Codex が入力を待つ状態になったら、会話で届けます"
		if decision.Delivery.Status == "failed" {
			reason := decision.Delivery.Reason
			if reason == "" {
				reason = "理由不明"
			}
			msg = "届けられなかった：" + reason
		}
		blocks = append(blocks, map[string]any{"type": "divider"})
		text := msg
		if decision.Delivery.Text != "" {
			text += "\n" + decision.Delivery.Text
		}
		for _, chunk := range SplitExactText(text, SlackSectionTextLimit) {
			blocks = append(blocks, sectionBlock("mrkdwn", chunk))
		}
		return blocks
	}

	var answerIDs []string
	var answerText, who string
	if decision.Answer != nil {
		if len(decision.Answer.OptionIDs) > 0 {
			answerIDs = decision.Answer.OptionIDs
		} else if decision.Answer.OptionID != nil && *decision.Answer.OptionID != "" {
			answerIDs = []string{*decision.Answer.OptionID}
		}
		if decision.Answer.Text != nil {
			answerText = *decision.Answer.Text
		}
		who = decision.Answer.Responder
	}
	var pickedLabels []string
	for _, id := range answerIDs {
		label := id
		for _, opt := range decision.Options {
			if opt.ID == id && opt.Label != "" {
				label = opt.Label
				break
			}
		}
		pickedLabels = append(pickedLabels, label)
	}
	what := strings.Join(pickedLabels, " + ")
	if what == "" {
		what = answerText
	}
	if what == "" {
		what = "（空）"
	}

	var resultText string
	switch status {
	case "answered":
		whoLine := ""
		if who != "" {
			whoLine = "\n*回答者* " + who
		}
		resultText = fmt.Sprintf("*結果* %s%s", what, whoLine)
	case "expired":
		resultText = "期限切れになりました"
	case "cancelled":
		resultText = "取り消されました"
	case "machine_down":
		resultText = "マシンとの接続が切れました（回答を送れません）"
	default:
		resultText = "状態: " + status
	}
	blocks = append(blocks, map[string]any{"type": "divider"})
	blocks = append(blocks, sectionBlock("mrkdwn", resultText))
	return blocks
}

func blockPlainText(block map[string]any) string {
	switch block["type"] {
	case "section":
		if t, ok := block["text"].(map[string]any); ok {
			s, _ := t["text"].(string)
			return s
		}
	case "context":
		var parts []string
		if elems, ok := block["elements"].([]map[string]any); ok {
			for _, el := range elems {
				if s, _ := el["text"].(string); s != "" {
					parts = append(parts, s)
				}
			}
		}
		return strings.Join(parts, " ")
	case "rich_text":
		var out strings.Builder
		if elems, ok := block["elements"].([]map[string]any); ok {
			for _, el := range elems {
				if inner, ok := el["elements"].([]map[string]any); ok {
					for _, sub := range inner {
						if s, _ := sub["text"].(string); s != "" {
							out.WriteString(s)
						}
					}
				}
			}
		}
		return out.String()
	}
	return ""
}

// BlockPages paginates Block Kit blocks cleanly under Slack's 50-block and 40,000-char limits.
func BlockPages(blocks []map[string]any) [][]map[string]any {
	var pages [][]map[string]any
	var page []map[string]any
	length := 0
	for _, b := range blocks {
		sz := utf8.RuneCountInString(blockPlainText(b))
		sep := 0
		if len(page) > 0 {
			sep = 1
		}
		if len(page) > 0 && (len(page) >= SlackMessageBlockLimit || length+sz+sep > SlackMessageTextLimit) {
			pages = append(pages, page)
			page = nil
			length = 0
			sep = 0
		}
		length += sz + sep
		page = append(page, b)
	}
	if len(page) > 0 {
		pages = append(pages, page)
	}
	return pages
}

const variableBlockPrefix = "guard-variables-"

// variableBlocks shows the values of a command's variables. Their block ids
// keep them out of the notification text (PageFallback).
func variableBlocks(variables []string, unit int) []map[string]any {
	if len(variables) == 0 {
		return nil
	}
	var blocks []map[string]any
	for n, chunk := range SplitExactText(strings.Join(variables, "\n"), SlackSectionTextLimit) {
		block := sectionBlock("plain_text", chunk)
		block["block_id"] = fmt.Sprintf("%s%d-%d", variableBlockPrefix, unit, n)
		blocks = append(blocks, block)
	}
	return blocks
}

// PageFallback builds plain fallback text from a single page of blocks. Slack
// shows it in notifications, so the values of variables are left out.
func PageFallback(blocks []map[string]any) string {
	var parts []string
	for _, b := range blocks {
		if id, _ := b["block_id"].(string); strings.HasPrefix(id, variableBlockPrefix) {
			continue
		}
		if s := blockPlainText(b); s != "" {
			parts = append(parts, s)
		}
	}
	return strings.Join(parts, "\n")
}

// FallbackText builds a plain fallback notification text from decision fields.
func FallbackText(decision api.Decision, machine core.Machine) string {
	title, body, _ := core.DecisionText(decision)
	head := core.ApprovalCommand(decision)
	if head == "" {
		head = title
	}
	loc := core.LocationLabel(decision, machine)
	var headerParts []string
	if loc != "" {
		headerParts = append(headerParts, loc)
	}
	if head != "" {
		headerParts = append(headerParts, head)
	}
	var optLines []string
	for i, opt := range decision.Options {
		lbl := opt.Label
		if lbl == "" {
			lbl = opt.ID
		}
		line := fmt.Sprintf("%d. %s", i+1, lbl)
		if desc := optionDescription(opt); desc != "" {
			line += "\n   " + desc
		}
		optLines = append(optLines, line)
	}
	renderBody := body
	if decision.Kind != "agent_prompt" {
		if decision.Body != nil {
			renderBody = *decision.Body
		} else {
			renderBody = ""
		}
	}
	var parts []string
	if len(headerParts) > 0 {
		parts = append(parts, strings.Join(headerParts, "\n"))
	}
	if renderBody != "" {
		parts = append(parts, renderBody)
	}
	if len(optLines) > 0 {
		parts = append(parts, strings.Join(optLines, "\n"))
	}
	return strings.Join(parts, "\n")
}

func cleanStatusPlain(status string) string {
	txt := statusTextMap[status]
	if txt == "" {
		txt = status
	}
	return strings.TrimSpace(emojiTagRe.ReplaceAllString(txt, ""))
}
