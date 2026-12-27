package api

import "strings"

const (
	MethodDecisionCreate        = "decision.create"
	MethodDecisionGuardApproved = "decision.guard-approved"
	// MethodDecisionGuardRevoke は、承認のあとで中身が変わった判断待ちの承認を無効にする。
	MethodDecisionGuardRevoke = "decision.guard-revoke"
	MethodDecisionGet         = "decision.get"
	MethodDecisionList        = "decision.list"
	MethodDecisionWait        = "decision.wait"
	MethodDecisionAnswer      = "decision.answer"
	MethodDecisionCancel      = "decision.cancel"
	MethodDecisionReach       = "decision.reach"
	ErrDecisionResolved       = "decision_already_resolved"
	ErrDecisionNotFound       = "decision_not_found"
	ErrDecisionStale          = "decision_stale"
)

type DecisionOption struct {
	ID                 string  `json:"id"`
	Label              string  `json:"label"`
	Role               string  `json:"role"`
	Description        *string `json:"description,omitempty"`
	Preview            *string `json:"preview,omitempty"`
	PreviewUnavailable bool    `json:"preview_unavailable,omitempty"`
	// Group marks alternatives of one choice: options that share a non-empty
	// Group are shown as one control (a pulldown of their choices plus one
	// button labeled GroupLabel), defaulting to the first of them. UIs that
	// ignore Group show every option as before.
	Group string `json:"group,omitempty"`
	// GroupLabel is the button text of the group's control. Each member's
	// Label ends with it, so the pulldown shows ChoiceLabel.
	GroupLabel string `json:"group_label,omitempty"`
}

// ChoiceLabel is the text a grouped option shows in its group's pulldown:
// Label without the trailing GroupLabel ("1時間任せる（…）" → "1時間"). It is
// Label when the option has no group or the Label does not end with it.
func (o DecisionOption) ChoiceLabel() string {
	if o.Group == "" || o.GroupLabel == "" {
		return o.Label
	}
	if choice, ok := strings.CutSuffix(o.Label, o.GroupLabel); ok && strings.TrimSpace(choice) != "" {
		return strings.TrimSpace(choice)
	}
	return o.Label
}

type DecisionOrigin struct {
	OutsidePane    bool   `json:"outside_pane,omitempty"`
	WorkspaceLabel string `json:"workspace_label,omitempty"`
	TabLabel       string `json:"tab_label,omitempty"`
	PaneLabel      string `json:"pane_label,omitempty"`
	PaneID         string `json:"pane_id,omitempty"`
	Agent          string `json:"agent,omitempty"`
	Cwd            string `json:"cwd,omitempty"`
	Branch         string `json:"branch,omitempty"`
	Command        string `json:"command,omitempty"`
	Tool           string `json:"tool,omitempty"`
	Explanation    string `json:"explanation,omitempty"`
	Warning        string `json:"warning,omitempty"`
	ScreenColumns  int    `json:"screen_columns,omitempty"`
	TargetCommand  string `json:"target_command,omitempty"`
	Reason         string `json:"reason,omitempty"`
	Machine        string `json:"machine,omitempty"`
	// GuardRule・GuardReason は guard が ask にした規則と判定理由（申請文の Reason とは別）。
	GuardRule   string `json:"guard_rule,omitempty"`
	GuardReason string `json:"guard_reason,omitempty"`
	// NoGrantReason は「任せる」を選べない理由。GuardReason がもう言っているときは空。
	NoGrantReason string `json:"no_grant_reason,omitempty"`
	// CommandUnits は表示用コマンド（Command）を最上位の && || ; | 改行で区切った行ごとの判定。
	// 無いときは今までどおり Command と TargetCommand だけで表示する。
	CommandUnits []CommandUnit `json:"command_units,omitempty"`
	// CommandVariables は、確認対象の行が決まらない時に、コマンド全体が読む変数の中身（CommandUnit.Variables と同じ形）。
	CommandVariables []string `json:"command_variables,omitempty"`
}

// CommandUnit はダイアログの1行。Text は伏せ字済みの Command から切り出した文字列。
type CommandUnit struct {
	Op      string `json:"op"`               // 前の行とのつなぎ: "" "&&" "||" "|" ";" "\n"
	Text    string `json:"text"`             // その行のコマンド（伏せ字済み）
	Label   string `json:"label"`            // 移動・読む・書く・消す・実行・外へ送る・別マシン・不明
	Verdict string `json:"verdict"`          // allow・ask・block・unjudged（block の後ろで判定していない）
	Rule    string `json:"rule,omitempty"`   // ask・block の規則
	Reason  string `json:"reason,omitempty"` // ask・block の判定理由（伏せ字済み）
	Target  string `json:"target,omitempty"` // スクリプトの中などで引っかかった命令（伏せ字済み）
	// Variables は、ask・block の行が読む変数の中身。1つにつき1行の、そのまま出せる文
	// （秘密の値は隠し、見えない文字は \ で書いてある）。
	Variables []string `json:"variables,omitempty"`
}
type DecisionAnswer struct {
	OptionID       *string  `json:"option_id"`
	OptionIDs      []string `json:"option_ids,omitempty"`
	Text           *string  `json:"text"`
	Responder      string   `json:"responder"`
	AnsweredUnixMS int64    `json:"answered_unix_ms"`
}
type DecisionDelivery struct {
	Status string `json:"status"`
	Text   string `json:"text"`
	Reason string `json:"reason,omitempty"`
}
type Decision struct {
	GuardSpace    *GuardSpaceDecision `json:"guard_space,omitempty"`
	DecisionID    string              `json:"decision_id"`
	Kind          string              `json:"kind"`
	Title         string              `json:"title"`
	Body          *string             `json:"body"`
	Attachments   []string            `json:"attachments,omitempty"`
	Options       []DecisionOption    `json:"options"`
	AllowText     bool                `json:"allow_text"`
	MultiSelect   bool                `json:"multi_select"`
	QuestionLabel *string             `json:"question_label,omitempty"`
	Origin        *DecisionOrigin     `json:"origin"`
	CreatedUnixMS int64               `json:"created_unix_ms"`
	ExpiresUnixMS *int64              `json:"expires_unix_ms"`
	Status        string              `json:"status"`
	Answer        *DecisionAnswer     `json:"answer"`
	Delivery      *DecisionDelivery   `json:"delivery,omitempty"`
	LateAnswer    bool                `json:"late_answer,omitempty"`
	// Reach は送り先ごとの「届いた」記録（channel は mac-panel・android・slack）。
	Reach map[string]DecisionReach `json:"reach,omitempty"`
}

// DecisionReach は1つの送り先の到達状態。State は "shown"（通知を出した）か
// "no_client"（送り先の端末がつながっていない）。AtUnixMS は最初に記録した時刻。
type DecisionReach struct {
	State    string `json:"state"`
	AtUnixMS int64  `json:"at_unix_ms"`
}

// ReachChannelIDs は decision.reach と [notify] の channel に使える id。
var ReachChannelIDs = map[string]bool{"mac-panel": true, "android": true, "slack": true}

const (
	ReachShown    = "shown"
	ReachNoClient = "no_client"
)

type DecisionReachParams struct {
	DecisionID string `json:"decision_id"`
	Channel    string `json:"channel"`
	State      string `json:"state"`
}

// GuardLineApprovedRule は、行の承認が通す claim の規則名。
const GuardLineApprovedRule = "line-approved"

// GuardLineApprovalLimit は、1つの判断待ちに付けられる行の claim の上限。
const GuardLineApprovalLimit = 64

type GuardExecutionClaim struct {
	CommandHash string `json:"command_hash"`
	Rule        string `json:"rule"`
}
type GuardApprovedParams struct {
	GuardExecutionClaim
	PaneID string `json:"pane_id"`
}
type GuardApprovedResult struct {
	Approved bool `json:"approved"`
}

// GuardRevokeParams は、承認を無効にする判断待ち。
type GuardRevokeParams struct {
	DecisionID string `json:"decision_id"`
	PaneID     string `json:"pane_id"`
}
type GuardRevokeResult struct {
	Revoked bool `json:"revoked"`
}

type DecisionCreateParams struct {
	GuardGrantClasses []string              `json:"guard_grant_classes,omitempty"`
	GuardSpace        *GuardSpaceDecision   `json:"-"`
	GuardContext      *GuardIdentityContext `json:"guard_context,omitempty"`
	GuardExecution    *GuardExecutionClaim  `json:"guard_execution,omitempty"`
	// 行の承認が通す、行の中の ask のコマンドごとの claim（規則名は GuardLineApprovedRule）。
	GuardExecutions []GuardExecutionClaim `json:"guard_executions,omitempty"`
	Kind            string                `json:"kind"`
	Title           string                `json:"title"`
	Body            *string               `json:"body,omitempty"`
	Attachments     []string              `json:"attachments,omitempty"`
	Options         []DecisionOption      `json:"options"`
	AllowText       bool                  `json:"allow_text"`
	MultiSelect     bool                  `json:"multi_select"`
	QuestionLabel   *string               `json:"-"`
	Origin          *DecisionOrigin       `json:"origin,omitempty"`
	TimeoutMS       *uint64               `json:"timeout_ms,omitempty"`
}
type DecisionTargetParams struct {
	DecisionID string `json:"decision_id"`
}
type DecisionListParams struct {
	Status string `json:"status,omitempty"`
	// Brief asks, without a Status, for the records of the pending decisions and
	// those with a delivery only, and for the rest as Resolved. A server that
	// does not know it lists every record.
	Brief bool `json:"brief,omitempty"`
}
type DecisionWaitParams struct {
	DecisionID string  `json:"decision_id"`
	TimeoutMS  *uint64 `json:"timeout_ms,omitempty"`
}
type DecisionAnswerParams struct {
	DecisionID string   `json:"decision_id"`
	OptionID   *string  `json:"option_id,omitempty"`
	OptionIDs  []string `json:"option_ids,omitempty"`
	Text       *string  `json:"text,omitempty"`
	Responder  string   `json:"responder"`
	// Signed は、ほかのマシンの登録済みブリッジが署名した承認（internal/approver）。command_guard の
	// 判断待ちでは、署名が確かめられたときだけ、端末の無いプロセスからの承認を人の窓口と見なす。
	Signed string `json:"signed,omitempty"`
}
type DecisionResult struct {
	Type     string   `json:"type"`
	Decision Decision `json:"decision"`
}
type DecisionListResult struct {
	Type      string     `json:"type"`
	Decisions []Decision `json:"decisions"`
	// Resolved is the status by id of the decisions a Brief list leaves out.
	Resolved map[string]string `json:"resolved,omitempty"`
}

// DecisionOptionSlots splits options into the controls an answering UI shows:
// each slot lists option indices. An ungrouped option is a slot of its own; the
// options sharing a Group form one slot at the place of the first of them, in
// their order (the first is the default choice).
func DecisionOptionSlots(options []DecisionOption) [][]int {
	var slots [][]int
	at := map[string]int{}
	for i, o := range options {
		if o.Group != "" {
			if slot, ok := at[o.Group]; ok {
				slots[slot] = append(slots[slot], i)
				continue
			}
			at[o.Group] = len(slots)
		}
		slots = append(slots, []int{i})
	}
	return slots
}
