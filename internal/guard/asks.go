package guard

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"golang.org/x/sys/unix"
)

// AskRecord は「聞かれた1件とその結果」。<root>/guard/asks.jsonl に1行ずつ追記し、
// 見直し（ikesu guard audit）の材料にする。
type AskRecord struct {
	SpaceGrants     []api.GuardSpaceGrant `json:"space_grants,omitempty"`
	SpaceGrantHours int                   `json:"space_grant_hours,omitempty"`
	// 1時間より短い許可の長さ（分）。
	SpaceGrantMinutes int       `json:"space_grant_minutes,omitempty"`
	Impact            string    `json:"impact,omitempty"`
	TS                string    `json:"ts"`
	TSEpoch           int64     `json:"ts_epoch"`
	DecisionID        string    `json:"decision_id,omitempty"`
	Rule              string    `json:"rule"`
	Reason            string    `json:"reason,omitempty"`
	Command           string    `json:"command"`
	Units             []AskUnit `json:"units,omitempty"`
	Cwd               string    `json:"cwd,omitempty"`
	// Repo は cwd を含むリポジトリ。リポジトリの外なら空で、この版からは空でも項目を書く。
	Repo       string `json:"repo"`
	PaneID     string `json:"pane_id,omitempty"`
	Workspace  string `json:"workspace_id,omitempty"` // 分析用。許可の判断には使わない
	Agent      string `json:"agent,omitempty"`
	Via        string `json:"via,omitempty"`
	Outcome    string `json:"outcome"`
	WaitMS     int64  `json:"wait_ms"`
	AnswerText string `json:"answer_text,omitempty"`
	Tier       int    `json:"tier,omitempty"`
	Dest       string `json:"dest,omitempty"`
	TierRule   string `json:"tier_rule,omitempty"`
	AllowedBy  string `json:"allowed_by,omitempty"`
	// RequestReason はエージェントが書いた申請文（AI_GUARD_REQUEST_REASON）。伏せ字済み。
	RequestReason string `json:"request_reason,omitempty"`
	// AskedHuman は人に判断待ちを出したか。false は、人に聞かずに通した・止めたもの。
	// この版より前の行には無い（nil）。
	AskedHuman *bool `json:"asked_human,omitempty"`
	// DecisionLatencyMS は、判断待ちが最初に画面に出てから答えるまでの時間。
	// 画面に出た記録がないときは、判断待ちを作ってから答えるまでの時間。
	DecisionLatencyMS int64    `json:"decision_latency_ms,omitempty"`
	ShownOn           []string `json:"shown_on,omitempty"`
	// Detail は止めたときにエージェントへ返した理由の補足（通信の失敗の内容など）。伏せ字済み。
	Detail string `json:"detail,omitempty"`
	// Truncated は1件のサイズ上限に合わせて項目を切り詰めたとき true。
	Truncated bool `json:"truncated,omitempty"`
}

// AskUnit は command_units のうち ask・block の行だけを残したもの。
type AskUnit struct {
	Label  string `json:"label"`
	Rule   string `json:"rule,omitempty"`
	Target string `json:"target,omitempty"`
}

// 結果の名前。
const (
	OutcomeApprove         = "approve"
	OutcomeDayAllow        = "day_allow"
	OutcomeSpaceGrant      = "space_grant"
	OutcomeSpaceGrantAllow = "space_grant_allow"
	OutcomeReject          = "reject"
	OutcomeExpired         = "expired"
	OutcomeCancelled       = "cancelled"
	OutcomeNoReason        = "no_reason"
	OutcomeNoServer        = "no_server"
	OutcomeL1Allow         = "l1_allow" // L1 でペインの中だったので、聞かずに通した
	OutcomeBlocked         = "blocked"  // block 判定。人に聞かずに止めた
	OutcomeDenied          = "denied"   // deny 判定。人に聞かずに止めた
	// OutcomeWaitFailed は、判断待ちを作った後、返事を待つ間にサーバーとの通信が切れたもの。
	// 人の画面に出た可能性があるので asked_human は true。
	OutcomeWaitFailed = "wait_failed"
	// OutcomeChangedAfterApproval は、人が承認したが、承認画面で見せた rm・mv の対象が
	// 承認のあとで変わっていた（作り直し・中身の変更・消えた）ので止めたもの。
	OutcomeChangedAfterApproval = "changed_after_approval"
)

// askedHumanOutcome は、その結果が人の判断（または判断待ちの期限切れ・取り消し）によるものか。
func askedHumanOutcome(outcome string) bool {
	switch outcome {
	case OutcomeApprove, OutcomeDayAllow, OutcomeSpaceGrant, OutcomeReject, OutcomeExpired, OutcomeCancelled, OutcomeWaitFailed, OutcomeChangedAfterApproval:
		return true
	}
	return false
}

const answerTextLimit = 500

func AsksPath(root string) string { return filepath.Join(root, "guard", "asks.jsonl") }

const (
	askLogMaxBytes     = 64 << 20 // これを超えたら asks.jsonl.1 へ回す（1世代だけ残す）
	askRecordMaxBytes  = 16 << 10 // 1件の上限。超えたら長い項目から切り詰める
	requestReasonLimit = 2000     // 申請文を残す長さ（文字数）
)

// AppendAsk は asks.jsonl へ1行追記する（0600、フォルダの排他ロック、上限を超えたら1世代だけ回す）。
func AppendAsk(root string, r AskRecord) error {
	return appendAskWithLimit(root, r, askLogMaxBytes)
}

func appendAskWithLimit(root string, r AskRecord, limit int64) error {
	d := filepath.Join(root, "guard")
	if e := os.MkdirAll(d, 0700); e != nil {
		return e
	}
	// decisions.jsonl と同じく、回しても場所の変わらないフォルダでロックする。
	lock, e := lockDecisionLogDirectory(d, unix.LOCK_EX)
	if e != nil {
		return e
	}
	defer lock.Close()
	path := AsksPath(root)
	if info, e := os.Lstat(path); e == nil && info.Mode().IsRegular() && info.Size() > limit {
		if e = os.Rename(path, path+".1"); e != nil && !os.IsNotExist(e) {
			return e
		}
	}
	f, e := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
	if e != nil {
		return e
	}
	defer f.Close()
	b, e := marshalAskRecord(r)
	if e != nil {
		return e
	}
	_, e = f.Write(append(b, '\n'))
	return e
}

// marshalAskRecord は1件を askRecordMaxBytes 以内の JSON にする。長い項目から順に切り詰める。
func marshalAskRecord(r AskRecord) ([]byte, error) {
	b, e := json.Marshal(r)
	if e != nil || len(b) <= askRecordMaxBytes {
		return b, e
	}
	r.Truncated = true
	if len(r.Units) > 16 {
		r.Units = r.Units[:16]
	}
	for n := range r.Units {
		r.Units[n].Label = truncateRunes(r.Units[n].Label, 200)
		r.Units[n].Target = truncateRunes(r.Units[n].Target, 200)
	}
	r.Command = truncateRunes(r.Command, 1000)
	r.RequestReason = truncateRunes(r.RequestReason, 500)
	r.Reason = truncateRunes(r.Reason, 500)
	r.Detail = truncateRunes(r.Detail, 500)
	r.AnswerText = truncateRunes(r.AnswerText, 200)
	if b, e = json.Marshal(r); e != nil || len(b) <= askRecordMaxBytes {
		return b, e
	}
	r.Units = nil
	r.Command = truncateRunes(r.Command, 200)
	r.Cwd = truncateRunes(r.Cwd, 200)
	r.Repo = truncateRunes(r.Repo, 200)
	if b, e = json.Marshal(r); e != nil || len(b) <= askRecordMaxBytes {
		return b, e
	}
	// それでも大きければ、時刻・結果・規則・コマンドの頭だけを残す。
	return json.Marshal(AskRecord{TS: r.TS, TSEpoch: r.TSEpoch, DecisionID: truncateRunes(r.DecisionID, 100), Rule: truncateRunes(r.Rule, 100),
		Command: truncateRunes(r.Command, 200), Outcome: truncateRunes(r.Outcome, 50), WaitMS: r.WaitMS, AskedHuman: r.AskedHuman, Truncated: true})
}

// repoOf は cwd から上へたどって最初の .git のあるフォルダ。git は呼ばず、ファイルの有無で見る。
func repoOf(cwd string) string {
	if cwd == "" || !filepath.IsAbs(cwd) {
		return ""
	}
	dir := filepath.Clean(cwd)
	for {
		if _, err := os.Lstat(filepath.Join(dir, ".git")); err == nil {
			return dir
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return ""
		}
		dir = parent
	}
}

func askUnits(units []api.CommandUnit) []AskUnit {
	var out []AskUnit
	for _, u := range units {
		if u.Verdict == "ask" || u.Verdict == "block" {
			out = append(out, AskUnit{Label: u.Label, Rule: u.Rule, Target: u.Target})
		}
	}
	return out
}

// recordAsk は判定の結果を asks.jsonl に残す。失敗しても判定は変えず、stderr に1行だけ出す。
// detail は止めたときにエージェントへ返した理由の補足（無ければ空）。
func recordAsk(root string, i Input, m Marker, v Verdict, via, command, outcome string, d *api.Decision, started time.Time, detail string, errOut io.Writer) error {
	now := time.Now()
	r := AskRecord{
		TS: now.UTC().Format(time.RFC3339), TSEpoch: now.Unix(),
		Rule: v.Rule, Reason: i.redact(i.hideSecretVariables(v.Reason)), Command: truncateRunes(i.redact(command), 4000),
		Units: askUnits(i.commandUnits(command)),
		Cwd:   i.redact(i.Cwd), Repo: i.redact(repoOf(i.Cwd)),
		PaneID: m.Pane, Workspace: m.Workspace, Agent: m.Agent, Via: via, Outcome: outcome,
		WaitMS: now.Sub(started).Milliseconds(),
		Tier:   v.Tier, Dest: v.Dest, TierRule: v.TierRule,
		RequestReason: truncateRunes(i.redact(requestReason(i)), requestReasonLimit),
		AskedHuman:    boolPtr(askedHumanOutcome(outcome) && d != nil && d.DecisionID != ""),
		Detail:        truncateRunes(i.redact(i.hideSecretVariables(detail)), 1000),
	}
	switch outcome {
	case OutcomeSpaceGrantAllow:
		r.AllowedBy, r.SpaceGrants, r.Impact = v.AllowedBy, v.spaceGrants, truncateRunes(i.redact(i.hideSecretLines(v.spaceImpact)), 2000)
	case OutcomeL1Allow:
		r.AllowedBy = "l1-default"
	case OutcomeApprove, OutcomeDayAllow:
		r.AllowedBy = "approve"
	}
	if d != nil {
		r.DecisionID = d.DecisionID
		if d.Answer != nil && d.Answer.Text != nil && strings.TrimSpace(*d.Answer.Text) != "" {
			r.AnswerText = truncateRunes(i.redact(*d.Answer.Text), answerTextLimit)
		}
		r.ShownOn, r.DecisionLatencyMS = decisionLatency(*d)
	}
	err := AppendAsk(root, r)
	if err != nil {
		_, _ = errOut.Write([]byte("guard asks log: " + err.Error() + "\n"))
	}
	return err
}

func boolPtr(b bool) *bool { return &b }

// decisionLatency は、判断待ちが出た送り先と、最初に画面に出てから答えるまでのミリ秒。
// 答えがなければ 0。画面に出た記録がなければ、判断待ちを作った時刻から数える。
func decisionLatency(d api.Decision) ([]string, int64) {
	var shown []string
	first := int64(0)
	for channel, reach := range d.Reach {
		if reach.State != api.ReachShown {
			continue
		}
		shown = append(shown, channel)
		if first == 0 || reach.AtUnixMS > 0 && reach.AtUnixMS < first {
			first = reach.AtUnixMS
		}
	}
	slices.Sort(shown)
	if d.Answer == nil || d.Answer.AnsweredUnixMS <= 0 {
		return shown, 0
	}
	if first <= 0 {
		first = d.CreatedUnixMS
	}
	if first <= 0 || d.Answer.AnsweredUnixMS < first {
		// 画面に出た記録が答えより後に付いたときは、作った時刻から数える。
		first = d.CreatedUnixMS
	}
	if first <= 0 || d.Answer.AnsweredUnixMS < first {
		return shown, 0
	}
	return shown, d.Answer.AnsweredUnixMS - first
}
