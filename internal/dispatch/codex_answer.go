package dispatch

import (
	"encoding/json"
	"fmt"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	sqlite3 "github.com/ncruces/go-sqlite3"
)

// CodexQuestionSession returns the original session even after a live handoff.
func (s *Store) CodexQuestionSession(id string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	st, err := s.queryLocked(`SELECT c.session_id,q.identity FROM decisions d
 LEFT JOIN codex_question_mail c USING(decision_id)
 LEFT JOIN screen_question_identities q USING(decision_id) WHERE d.decision_id=?`, id)
	if err != nil {
		return "", err
	}
	defer st.Close()
	if !st.Step() {
		return "", st.Err()
	}
	saved := st.ColumnText(0)
	if raw := st.ColumnText(1); raw != "" {
		var identity []string
		if json.Unmarshal([]byte(raw), &identity) != nil || len(identity) != 3 || identity[0] == "" || saved != "" && identity[0] != saved {
			return "", fmt.Errorf("inconsistent Codex session")
		}
		saved = identity[0]
	}
	return saved, nil
}

// QueueCodexAnswer uses the same durable default-room message as ikesu send.
// A nil answer recovers an already accepted screen answer that lost its prompt.
// Commit the answer, message and session constraint together or none of them.
func (s *Store) QueueCodexAnswer(id string, answer *api.DecisionAnswerParams, now time.Time, sessionID, generation, body string) (api.Decision, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var d api.Decision
	if sessionID == "" || generation == "" || body == "" {
		return d, fmt.Errorf("missing Codex answer destination or body")
	}
	if err := s.execLocked("BEGIN IMMEDIATE"); err != nil {
		return d, err
	}
	committed := false
	defer func() {
		if !committed {
			_ = s.execLocked("ROLLBACK")
		}
	}()
	var err error
	if answer != nil {
		d, err = s.resolveDecisionLocked(id, "answered", answer, now)
	} else {
		d, err = s.decisionLocked(id)
	}
	if err != nil {
		return d, err
	}
	if d.Kind != "agent_prompt" || d.Status != "answered" || d.Answer == nil || d.Origin == nil || d.Origin.Agent != "codex" || d.Origin.Reason != "screen_prompt" || d.Origin.Tool != "" || !IsGlobalPaneID(d.Origin.PaneID) {
		return d, fmt.Errorf("not a Codex screen answer")
	}
	m, err := s.insertMessageLocked(DefaultRoom, "", "ikesu", d.Origin.PaneID, body, nil, false, generation)
	if err != nil {
		return d, err
	}
	if err = s.execLocked(`INSERT INTO codex_question_mail(decision_id,session_id,dispatch_id) VALUES(?,?,?)
 ON CONFLICT(decision_id) DO UPDATE SET dispatch_id=excluded.dispatch_id
 WHERE session_id=excluded.session_id AND dispatch_id IS NULL`, id, sessionID, m.ID); err != nil {
		return d, err
	}
	if s.db.Changes() != 1 {
		return d, fmt.Errorf("Codex session changed or answer already queued")
	}
	if err = s.execLocked("COMMIT"); err != nil {
		return d, err
	}
	committed = true
	d.Delivery = &api.DecisionDelivery{Status: "pending", Text: body}
	return d, nil
}

// Read delivery state together with the decision, including after a restart.
const decisionSelect = `SELECT d.record,m.status,m.body,m.completion FROM decisions d
 LEFT JOIN codex_question_mail c ON c.decision_id=d.decision_id
 LEFT JOIN dispatches m ON m.id=c.dispatch_id`

// decisionRow is a row of decisionSelect, copied so that it can be decoded
// after the store is unlocked.
type decisionRow struct{ record, status, body, completion string }

func scanDecisionRow(st *sqlite3.Stmt) decisionRow {
	return decisionRow{st.ColumnText(0), st.ColumnText(1), st.ColumnText(2), st.ColumnText(3)}
}

var decodeDecision = decisionRow.decode // replaced by tests, which look at the lock meanwhile

func (r decisionRow) decode() (api.Decision, error) {
	var d api.Decision
	if err := json.Unmarshal([]byte(r.record), &d); err != nil {
		return d, err
	}
	if status := r.status; status != "" {
		if status == "queued" {
			status = "pending"
		}
		d.Delivery = &api.DecisionDelivery{Status: status, Text: r.body, Reason: r.completion}
	}
	return d, nil
}
