package dispatch

import (
	"cmp"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math"
	"slices"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	sqlite3 "github.com/ncruces/go-sqlite3"
)

const decisionSchema = `CREATE TABLE IF NOT EXISTS decisions (
 decision_id TEXT PRIMARY KEY,
 status TEXT NOT NULL CHECK(status IN ('pending','answered','expired','cancelled')),
 created_unix_ms INTEGER NOT NULL,
 expires_unix_ms INTEGER,
 record TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_decisions_pending_deadline ON decisions(status, expires_unix_ms);
CREATE TABLE IF NOT EXISTS screen_question_identities (
 decision_id TEXT PRIMARY KEY,
 pane_id TEXT NOT NULL,
 identity TEXT NOT NULL,
 UNIQUE(pane_id, identity)
);
CREATE TABLE IF NOT EXISTS codex_question_mail (
 decision_id TEXT PRIMARY KEY,
 session_id TEXT NOT NULL,
 dispatch_id INTEGER UNIQUE
);
CREATE TABLE IF NOT EXISTS claude_screen_contexts (
 decision_id TEXT PRIMARY KEY,
 pane_id TEXT NOT NULL,
 session_id TEXT NOT NULL,
 process_start_ms INTEGER NOT NULL
);`

func decisionError(code, message string) error { return &api.Error{Code: code, Message: message} }
func ValidDecisionStatus(status string) bool {
	switch status {
	case "pending", "answered", "expired", "cancelled":
		return true
	}
	return false
}
func (s *Store) CreateDecision(p api.DecisionCreateParams, now time.Time) (api.Decision, error) {
	return s.createDecision(p, now, "", "", "")
}

func (s *Store) CreateScreenDecision(p api.DecisionCreateParams, now time.Time, paneID, identity string) (api.Decision, error) {
	if paneID == "" || identity == "" || p.Origin == nil || p.Origin.PaneID != paneID {
		return api.Decision{}, decisionError(api.ErrInvalidRequest, "screen identity requires its pane")
	}
	return s.createDecision(p, now, paneID, identity, "")
}

// A timed question can disappear without a request_user_input transcript entry.
// Keep its session even if there is no call ID to bind.
func (s *Store) CreateUnboundCodexQuestion(p api.DecisionCreateParams, now time.Time, sessionID string) (api.Decision, error) {
	return s.createDecision(p, now, "", "", sessionID)
}

func (s *Store) createDecision(p api.DecisionCreateParams, now time.Time, paneID, identity, sessionID string) (api.Decision, error) {
	var d api.Decision
	switch p.Kind {
	case "command_guard", "tool_permission", "agent_prompt", "ask":
	default:
		return d, decisionError(api.ErrInvalidRequest, "invalid decision kind")
	}
	if strings.TrimSpace(p.Title) == "" || len(p.Options) == 0 {
		return d, decisionError(api.ErrInvalidRequest, "title and at least one option are required")
	}
	ids := map[string]bool{}
	for _, o := range p.Options {
		if strings.TrimSpace(o.ID) == "" || strings.TrimSpace(o.Label) == "" || ids[o.ID] {
			return d, decisionError(api.ErrInvalidRequest, "option ids and labels must be nonempty, ids must be unique")
		}
		switch o.Role {
		case "approve", "reject", "other":
		default:
			return d, decisionError(api.ErrInvalidRequest, "invalid option role")
		}
		ids[o.ID] = true
	}
	ms := now.UnixMilli()
	if p.TimeoutMS != nil && (*p.TimeoutMS > uint64(math.MaxInt64) || int64(*p.TimeoutMS) > math.MaxInt64-ms) {
		return d, decisionError(api.ErrInvalidRequest, "timeout_ms is too large")
	}
	var id [16]byte
	if _, err := rand.Read(id[:]); err != nil {
		return d, err
	}
	var attachments []string
	if len(p.Attachments) > 0 {
		seenAtt := make(map[string]bool, len(p.Attachments))
		for _, a := range p.Attachments {
			a = strings.TrimSpace(a)
			if a == "" || seenAtt[a] {
				continue
			}
			seenAtt[a] = true
			attachments = append(attachments, a)
			if len(attachments) >= 4 {
				break
			}
		}
	}
	d = api.Decision{GuardSpace: p.GuardSpace, DecisionID: "dec-" + hex.EncodeToString(id[:]), Kind: p.Kind, Title: p.Title, Body: p.Body, Attachments: attachments, Options: p.Options, AllowText: p.AllowText, MultiSelect: p.MultiSelect, QuestionLabel: p.QuestionLabel, Origin: p.Origin, CreatedUnixMS: ms, Status: "pending"}
	if p.TimeoutMS != nil {
		expiry := ms + int64(*p.TimeoutMS)
		d.ExpiresUnixMS = &expiry
	}
	raw, err := json.Marshal(d)
	if err != nil {
		return d, err
	}
	insert := `INSERT INTO decisions(decision_id,status,created_unix_ms,expires_unix_ms,record) VALUES(?,?,?,?,?)`
	if identity == "" && sessionID == "" {
		err = s.exec(insert, d.DecisionID, d.Status, ms, d.ExpiresUnixMS, string(raw))
		return d, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err = s.execLocked("BEGIN IMMEDIATE"); err != nil {
		return d, err
	}
	committed := false
	defer func() {
		if !committed {
			_ = s.execLocked("ROLLBACK")
		}
	}()
	if err = s.execLocked(insert, d.DecisionID, d.Status, ms, d.ExpiresUnixMS, string(raw)); err != nil {
		return d, err
	}
	if sessionID != "" {
		if err = s.execLocked(`INSERT INTO codex_question_mail(decision_id,session_id) VALUES(?,?)`, d.DecisionID, sessionID); err != nil {
			return d, err
		}
	} else {
		if err = s.execLocked(`DELETE FROM screen_question_identities WHERE pane_id=? AND identity=? AND decision_id IN (SELECT decision_id FROM decisions WHERE status='cancelled')`, paneID, identity); err != nil {
			return d, err
		}
		if err = s.execLocked(`INSERT INTO screen_question_identities(decision_id,pane_id,identity) VALUES(?,?,?)`, d.DecisionID, paneID, identity); err != nil {
			return d, err
		}
	}
	if err = s.execLocked("COMMIT"); err != nil {
		return d, err
	}
	committed = true
	return d, err
}

// ScreenQuestionDecision finds the pending decision for a verified transcript identity.
func (s *Store) ScreenQuestionDecision(paneID, identity string) (api.Decision, bool, error) {
	return s.screenQuestionDecision(paneID, identity, true)
}

// ScreenQuestionDecisionAny also finds resolved identities to prevent recreating them.
func (s *Store) ScreenQuestionDecisionAny(paneID, identity string) (api.Decision, bool, error) {
	return s.screenQuestionDecision(paneID, identity, false)
}

// ScreenQuestionIdentity returns the recorded identity for a decision, if any.
func (s *Store) ScreenQuestionIdentity(decisionID string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	st, err := s.queryLocked(`SELECT identity FROM screen_question_identities WHERE decision_id=?`, decisionID)
	if err != nil {
		return "", err
	}
	defer st.Close()
	if !st.Step() {
		return "", st.Err()
	}
	return st.ColumnText(0), nil
}

func (s *Store) BindClaudeScreenContext(decisionID, paneID, sessionID string, processStart time.Time) error {
	if decisionID == "" || paneID == "" || sessionID == "" || processStart.IsZero() {
		return decisionError(api.ErrInvalidRequest, "Claude screen context is incomplete")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	d, err := s.decisionLocked(decisionID)
	if err != nil {
		return err
	}
	if d.Status != "pending" || d.Kind != "agent_prompt" || d.Origin == nil || d.Origin.PaneID != paneID || d.Origin.Agent != "claude" || d.Origin.Reason != "screen_prompt" || d.Origin.Tool != "" || processStart.UnixMilli() > d.CreatedUnixMS {
		return decisionError(api.ErrDecisionStale, "Claude screen context no longer matches")
	}
	if err := s.execLocked(`INSERT INTO claude_screen_contexts(decision_id,pane_id,session_id,process_start_ms) VALUES(?,?,?,?) ON CONFLICT(decision_id) DO UPDATE SET session_id=excluded.session_id WHERE pane_id=excluded.pane_id AND session_id=excluded.session_id AND process_start_ms=excluded.process_start_ms`, decisionID, paneID, sessionID, processStart.UnixMilli()); err != nil {
		return err
	}
	if s.db.Changes() == 0 {
		return decisionError(api.ErrDecisionStale, "Claude screen context belongs to another session")
	}
	return nil
}

func (s *Store) ClaudeScreenContext(decisionID string) (string, string, time.Time, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	st, err := s.queryLocked(`SELECT pane_id,session_id,process_start_ms FROM claude_screen_contexts WHERE decision_id=?`, decisionID)
	if err != nil {
		return "", "", time.Time{}, false, err
	}
	defer st.Close()
	if !st.Step() {
		return "", "", time.Time{}, false, st.Err()
	}
	return st.ColumnText(0), st.ColumnText(1), time.UnixMilli(st.ColumnInt64(2)), true, nil
}

func (s *Store) screenQuestionDecision(paneID, identity string, pendingOnly bool) (api.Decision, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	query := `SELECT d.record FROM decisions d JOIN screen_question_identities i ON i.decision_id=d.decision_id WHERE i.pane_id=? AND i.identity=?`
	if pendingOnly {
		query += ` AND d.status='pending'`
	}
	st, err := s.queryLocked(query, paneID, identity)
	if err != nil {
		return api.Decision{}, false, err
	}
	defer st.Close()
	if !st.Step() {
		return api.Decision{}, false, st.Err()
	}
	var d api.Decision
	err = json.Unmarshal([]byte(st.ColumnText(0)), &d)
	return d, err == nil, err
}

func (s *Store) BindScreenQuestion(decisionID, paneID, identity string) error {
	if decisionID == "" || paneID == "" || identity == "" {
		return decisionError(api.ErrInvalidRequest, "screen identity is incomplete")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	d, err := s.decisionLocked(decisionID)
	if err != nil {
		return err
	}
	if d.Status != "pending" || d.Origin == nil || d.Origin.PaneID != paneID {
		return decisionError(api.ErrDecisionStale, "screen decision is no longer pending for this pane")
	}
	if err = s.execLocked("BEGIN IMMEDIATE"); err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_ = s.execLocked("ROLLBACK")
		}
	}()
	if err = s.execLocked(`DELETE FROM screen_question_identities WHERE pane_id=? AND identity=? AND decision_id IN (SELECT decision_id FROM decisions WHERE status='cancelled')`, paneID, identity); err != nil {
		return err
	}
	if err = s.execLocked(`INSERT INTO screen_question_identities(decision_id,pane_id,identity) VALUES(?,?,?) ON CONFLICT(decision_id) DO UPDATE SET identity=excluded.identity WHERE pane_id=excluded.pane_id AND identity=excluded.identity`, decisionID, paneID, identity); err != nil {
		return err
	}
	if s.db.Changes() == 0 {
		return decisionError(api.ErrDecisionStale, "screen decision belongs to another question")
	}
	if err = s.execLocked("COMMIT"); err != nil {
		return err
	}
	committed = true
	return nil
}

func (s *Store) decisionLocked(id string) (api.Decision, error) {
	var d api.Decision
	st, err := s.queryLocked(decisionSelect+` WHERE d.decision_id=?`, id)
	if err != nil {
		return d, err
	}
	defer st.Close()
	if !st.Step() {
		if err := st.Err(); err != nil {
			return d, err
		}
		return d, decisionError(api.ErrDecisionNotFound, "decision not found: "+id)
	}
	return scanDecisionRow(st).decode()
}
func (s *Store) Decision(id string) (api.Decision, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.decisionLocked(id)
}

// decisionBatch is how many decisions are read before the lock is let go.
const decisionBatch = 100

// Decisions reads the records in batches and decodes them with the store
// unlocked: every record ever kept takes seconds, and the app loop waits for
// the lock to start a job. A list of one batch is of one moment; in a longer
// one, a decision resolved meanwhile shows its answer, or is left out when
// another status is asked for.
func (s *Store) Decisions(status string) ([]api.Decision, error) {
	ids, rows, err := s.firstDecisionRows(status)
	if err != nil {
		return nil, err
	}
	return s.decodeDecisions(ids, rows, status)
}

// statusBatch is how many statuses are read before the lock is let go.
const statusBatch = 500

// BriefDecisions reads the records of the pending decisions and those with a
// delivery, and only the status of the others, which are most of them. Like
// Decisions, it lets the lock go between batches.
func (s *Store) BriefDecisions() ([]api.Decision, map[string]string, error) {
	type row struct {
		id, status string
		created    int64
	}
	var all []row
	last := int64(math.MinInt64)
	for more := true; more; {
		n := 0
		err := s.each(func(st *sqlite3.Stmt) {
			n++
			last = st.ColumnInt64(0)
			all = append(all, row{st.ColumnText(1), st.ColumnText(2), st.ColumnInt64(3)})
		}, `SELECT rowid,decision_id,status,created_unix_ms FROM decisions WHERE rowid>? ORDER BY rowid LIMIT ?`, last, statusBatch)
		if err != nil {
			return nil, nil, err
		}
		more = n == statusBatch
	}
	mailed := map[string]bool{}
	err := s.each(func(st *sqlite3.Stmt) { mailed[st.ColumnText(0)] = true },
		`SELECT c.decision_id FROM codex_question_mail c JOIN dispatches m ON m.id=c.dispatch_id`)
	if err != nil {
		return nil, nil, err
	}
	slices.SortFunc(all, func(a, b row) int { // as Decisions does
		return cmp.Or(cmp.Compare(a.created, b.created), cmp.Compare(a.id, b.id))
	})
	var ids []string
	resolved := map[string]string{}
	for _, r := range all {
		if r.status == "pending" || mailed[r.id] {
			ids = append(ids, r.id)
		} else {
			resolved[r.id] = r.status
		}
	}
	s.mu.Lock()
	rows, err := s.decisionRowsLocked(ids, "")
	s.mu.Unlock()
	if err != nil {
		return nil, nil, err
	}
	decisions, err := s.decodeDecisions(ids, rows, "")
	return decisions, resolved, err
}

// each passes the rows of a query to row, with the store locked.
func (s *Store) each(row func(*sqlite3.Stmt), query string, args ...any) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	st, err := s.queryLocked(query, args...)
	if err != nil {
		return err
	}
	defer st.Close()
	for st.Step() {
		row(st)
	}
	return st.Err()
}

// decodeDecisions decodes rows, the first batch of ids, and reads the others.
func (s *Store) decodeDecisions(ids []string, rows []decisionRow, status string) ([]api.Decision, error) {
	var err error
	result := make([]api.Decision, 0, len(ids))
	for {
		for _, row := range rows {
			d, err := decodeDecision(row)
			if err != nil {
				return nil, err
			}
			result = append(result, d)
		}
		ids = ids[min(decisionBatch, len(ids)):]
		if len(ids) == 0 {
			return result, nil
		}
		s.mu.Lock()
		rows, err = s.decisionRowsLocked(ids, status)
		s.mu.Unlock()
		if err != nil {
			return nil, err
		}
	}
}

func (s *Store) firstDecisionRows(status string) ([]string, []decisionRow, error) {
	if status != "" && !ValidDecisionStatus(status) {
		return nil, nil, decisionError(api.ErrInvalidRequest, "invalid decision status")
	}
	q := `SELECT decision_id FROM decisions`
	var args []any
	if status != "" {
		q += ` WHERE status=?`
		args = append(args, status)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	st, err := s.queryLocked(q+` ORDER BY created_unix_ms,decision_id`, args...)
	if err != nil {
		return nil, nil, err
	}
	defer st.Close()
	var ids []string
	for st.Step() {
		ids = append(ids, st.ColumnText(0))
	}
	if err := st.Err(); err != nil {
		return nil, nil, err
	}
	rows, err := s.decisionRowsLocked(ids, status)
	return ids, rows, err
}

// decisionRowsLocked reads the first batch of ids, without those that have
// left the status asked for.
func (s *Store) decisionRowsLocked(ids []string, status string) ([]decisionRow, error) {
	if len(ids) == 0 {
		return nil, nil
	}
	var args []any
	for _, id := range ids[:min(decisionBatch, len(ids))] {
		args = append(args, id)
	}
	q := decisionSelect + ` WHERE d.decision_id IN (?` + strings.Repeat(",?", len(args)-1) + `)`
	if status != "" {
		q += ` AND d.status=?`
		args = append(args, status)
	}
	st, err := s.queryLocked(q+` ORDER BY d.created_unix_ms,d.decision_id`, args...)
	if err != nil {
		return nil, err
	}
	defer st.Close()
	var rows []decisionRow
	for st.Step() {
		rows = append(rows, scanDecisionRow(st))
	}
	return rows, st.Err()
}
func (s *Store) resolveDecision(id, status string, p *api.DecisionAnswerParams, now time.Time) (api.Decision, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.resolveDecisionLocked(id, status, p, now)
}

func (s *Store) resolveDecisionLocked(id, status string, p *api.DecisionAnswerParams, now time.Time) (api.Decision, error) {
	d, err := s.decisionLocked(id)
	if err != nil {
		return d, err
	}
	if d.Status != "pending" {
		return d, decisionError(api.ErrDecisionResolved, "decision already resolved: "+id)
	}
	if status == "expired" && (d.ExpiresUnixMS == nil || *d.ExpiresUnixMS > now.UnixMilli()) {
		return d, fmt.Errorf("decision deadline has not passed")
	}
	if p != nil {
		answer, err := ValidateDecisionAnswer(d, *p)
		if err != nil {
			return d, err
		}
		answer.AnsweredUnixMS = now.UnixMilli()
		d.Answer = &answer
	}
	d.Status = status
	raw, err := json.Marshal(d)
	if err != nil {
		return d, err
	}
	if err = s.execLocked(`UPDATE decisions SET status=?,record=? WHERE decision_id=? AND status='pending'`, status, string(raw), id); err != nil {
		return d, err
	}
	if s.db.Changes() == 0 {
		return api.Decision{}, decisionError(api.ErrDecisionResolved, "decision already resolved: "+id)
	}
	return d, nil
}

// ValidateDecisionAnswer also lets screen answers reject invalid choices before PTY input.
func ValidateDecisionAnswer(d api.Decision, p api.DecisionAnswerParams) (api.DecisionAnswer, error) {
	answer := api.DecisionAnswer{Text: p.Text, Responder: p.Responder}
	ids := []string{}
	seen := map[string]bool{}
	choices := append([]string{}, p.OptionIDs...)
	if p.OptionID != nil {
		choices = append(choices, *p.OptionID)
	}
	for _, id := range choices {
		if seen[id] {
			continue
		}
		found := false
		for _, o := range d.Options {
			found = found || o.ID == id
		}
		if !found {
			return answer, decisionError(api.ErrInvalidRequest, "unknown decision option")
		}
		seen[id] = true
		ids = append(ids, id)
	}
	if len(ids) == 0 && p.Text == nil {
		return answer, decisionError(api.ErrInvalidRequest, "option_id or text is required")
	}
	if p.Text != nil && !d.AllowText {
		return answer, decisionError(api.ErrInvalidRequest, "text is not allowed")
	}
	if len(ids) > 0 {
		answer.OptionID = &ids[0]
	}
	if len(ids) > 1 {
		answer.OptionIDs = ids
	}
	return answer, nil
}
func (s *Store) AnswerDecision(p api.DecisionAnswerParams, now time.Time) (api.Decision, error) {
	return s.resolveDecision(p.DecisionID, "answered", &p, now)
}

// RevokeGuardSpaceDecision prevents an invalidated grant from being
// restored even if rewriting the grant file fails.
func (s *Store) RevokeGuardSpaceDecision(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	d, err := s.decisionLocked(id)
	if err != nil || d.GuardSpace == nil || d.GuardSpace.Revoked {
		return err
	}
	d.GuardSpace.Revoked = true
	raw, err := json.Marshal(d)
	if err != nil {
		return err
	}
	return s.execLocked(`UPDATE decisions SET record=? WHERE decision_id=? AND status='answered'`, string(raw), id)
}

func (s *Store) CancelDecision(id string, now time.Time) (api.Decision, error) {
	return s.resolveDecision(id, "cancelled", nil, now)
}
func (s *Store) ExpireDecision(id string, now time.Time) (api.Decision, error) {
	return s.resolveDecision(id, "expired", nil, now)
}

// UpdatePendingScreenDecision refreshes content without changing identity, deadlines or resolution.
func (s *Store) UpdatePendingScreenDecision(id string, p api.DecisionCreateParams) (api.Decision, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	d, err := s.decisionLocked(id)
	if err != nil || d.Status != "pending" {
		return d, false, err
	}
	updated := d
	updated.Kind = p.Kind
	updated.Title, updated.Body, updated.Options = p.Title, p.Body, p.Options
	updated.AllowText, updated.MultiSelect, updated.QuestionLabel = p.AllowText, p.MultiSelect, p.QuestionLabel
	old, err := json.Marshal(d)
	if err != nil {
		return d, false, err
	}
	raw, err := json.Marshal(updated)
	if err != nil {
		return d, false, err
	}
	if string(raw) == string(old) {
		return d, false, nil
	}
	err = s.execLocked(`UPDATE decisions SET record=? WHERE decision_id=? AND status='pending'`, string(raw), id)
	return updated, err == nil && s.db.Changes() > 0, err
}

// RecordDecisionReach は送り先ごとの到達状態を判断待ちの記録に残す。pending でないときは何もしない。
// 同じ送り先へ何度来てもよく、最初の時刻を残し、状態は shown を優先する。
func (s *Store) RecordDecisionReach(id, channel, state string, now time.Time) (api.Decision, bool, error) {
	if state != api.ReachShown && state != api.ReachNoClient {
		return api.Decision{}, false, decisionError(api.ErrInvalidRequest, "invalid reach state")
	}
	if !api.ReachChannelIDs[channel] {
		return api.Decision{}, false, decisionError(api.ErrInvalidRequest, "unknown reach channel")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	d, err := s.decisionLocked(id)
	if err != nil || d.Status != "pending" {
		return d, false, err
	}
	cur, had := d.Reach[channel]
	if had && (cur.State == state || cur.State == api.ReachShown) {
		return d, false, nil
	}
	reach := map[string]api.DecisionReach{}
	for k, v := range d.Reach {
		reach[k] = v
	}
	at := now.UnixMilli()
	if had {
		at = cur.AtUnixMS
	}
	reach[channel] = api.DecisionReach{State: state, AtUnixMS: at}
	d.Reach = reach
	raw, err := json.Marshal(d)
	if err != nil {
		return d, false, err
	}
	if err = s.execLocked(`UPDATE decisions SET record=? WHERE decision_id=? AND status='pending'`, string(raw), id); err != nil {
		return d, false, err
	}
	return d, s.db.Changes() > 0, nil
}
