package dispatch

import (
	"fmt"
	"strings"
	"testing"
)

func TestPendingForAgentQueriesUsePendingIndex(t *testing.T) {
	s := testStore(t)

	// Populate historical delivered messages across multiple recipients plus one
	// queued message so both default planning (without ANALYZE) and post-ANALYZE
	// statistics exercise idx_dispatch_pending.
	for i := 0; i < 200; i++ {
		to := fmt.Sprintf("p%d", (i%20)+1)
		m, err := s.InsertMessage(DefaultRoom, "", "alice", to, "old message", nil, false)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := s.MarkMessageDelivered(m.ID); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := s.InsertMessage(DefaultRoom, "", "alice", "p1", "queued message", nil, false); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	cases := []struct {
		name string
		sql  string
		args []any
	}{
		{name: "PendingMessagesForAgent", sql: pendingMessagesForAgentSQL(), args: []any{"p1", DefaultRoom}},
		{name: "PendingForAgentCreationOrder", sql: pendingForAgentCreationOrderSQL(), args: []any{"p1", JobsRoom}},
		{name: "PendingNudgesForAgent", sql: pendingNudgesForAgentSQL(), args: []any{"p1"}},
		{name: "pendingNudgeLocked", sql: pendingNudgeForRoomSQL(), args: []any{"p1", DefaultRoom}},
	}
	checkPlans := func(stage string) {
		t.Helper()
		for _, tc := range cases {
			st, err := s.queryLocked("EXPLAIN QUERY PLAN "+tc.sql, tc.args...)
			if err != nil {
				s.mu.Unlock()
				t.Fatalf("%s (%s): EXPLAIN failed: %v", tc.name, stage, err)
			}
			var planLines []string
			for st.Step() {
				planLines = append(planLines, st.ColumnText(3))
			}
			serr := st.Err()
			st.Close()
			if serr != nil {
				s.mu.Unlock()
				t.Fatalf("%s (%s): EXPLAIN step error: %v", tc.name, stage, serr)
			}
			plan := strings.Join(planLines, "\n")
			if !strings.Contains(plan, "idx_dispatch_pending") {
				s.mu.Unlock()
				t.Fatalf("%s (%s): query plan did not use idx_dispatch_pending:\n%s", tc.name, stage, plan)
			}
			if strings.Contains(plan, "idx_dispatch_kind_id") {
				s.mu.Unlock()
				t.Fatalf("%s (%s): query plan still uses idx_dispatch_kind_id:\n%s", tc.name, stage, plan)
			}
		}
	}
	checkPlans("before ANALYZE")
	if err := s.execLocked("ANALYZE"); err != nil {
		s.mu.Unlock()
		t.Fatal(err)
	}
	checkPlans("after ANALYZE")
	s.mu.Unlock()
}

func TestPendingForAgentMultipleActorsWithSameNameKeepOrderAndResults(t *testing.T) {
	s := testStore(t)

	// Create three distinct actors that share the same name "p1" across kinds
	// (actors has UNIQUE(kind, name)), plus senders and an unrelated recipient.
	s.mu.Lock()
	insertActor := func(kind, name string) int64 {
		t.Helper()
		st, err := s.queryLocked(
			`INSERT INTO actors (kind, name, first_seen_at, last_seen_at) VALUES (?, ?, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z') RETURNING id`,
			kind, name,
		)
		if err != nil {
			t.Fatalf("insert actor (%s, %s): %v", kind, name, err)
		}
		defer st.Close()
		if !st.Step() {
			t.Fatalf("insert actor (%s, %s): no id returned (%v)", kind, name, st.Err())
		}
		return st.ColumnInt64(0)
	}
	fromA := insertActor("agent", "sender-a")
	fromB := insertActor("human", "sender-b")
	toAgent := insertActor("agent", "p1")
	toShell := insertActor("shell", "p1")
	toHuman := insertActor("human", "p1")
	toOther := insertActor("agent", "p2")

	insertMsg := func(room string, fromID, toID int64, body, createdAt, status string) int64 {
		t.Helper()
		st, err := s.queryLocked(
			`INSERT INTO dispatches (kind, room, project, from_actor, to_actor, body, created_at, status)
			 VALUES ('message', ?, '', ?, ?, ?, ?, ?) RETURNING id`,
			room, fromID, toID, body, createdAt, status,
		)
		if err != nil {
			t.Fatalf("insert msg %q: %v", body, err)
		}
		defer st.Close()
		if !st.Step() {
			t.Fatalf("insert msg %q: no id (%v)", body, st.Err())
		}
		return st.ColumnInt64(0)
	}

	// Interleave created_at vs id order across kinds and rooms, plus delivered & other-actor noise.
	idDef1 := insertMsg(DefaultRoom, fromA, toShell, "def-shell-t2", "2026-01-01T00:00:02Z", "queued")
	idRev1 := insertMsg("review", fromB, toHuman, "rev-human-t1", "2026-01-01T00:00:01Z", "queued")
	idDef2 := insertMsg(DefaultRoom, fromB, toAgent, "def-agent-t3", "2026-01-01T00:00:03Z", "queued")
	idJob1 := insertMsg(JobsRoom, fromA, toShell, "job-shell-t0", "2026-01-01T00:00:00Z", "queued")
	_ = insertMsg(DefaultRoom, fromA, toAgent, "already-delivered", "2026-01-01T00:00:00Z", "delivered")
	_ = insertMsg(DefaultRoom, fromA, toOther, "other-recipient", "2026-01-01T00:00:00Z", "queued")
	s.mu.Unlock()

	// 1. PendingMessagesForAgent: one room, all actor kinds sharing name "p1", ordered by id.
	defMsgs, err := s.PendingMessagesForAgent(DefaultRoom, "p1")
	if err != nil {
		t.Fatal(err)
	}
	if len(defMsgs) != 2 || defMsgs[0].ID != idDef1 || defMsgs[1].ID != idDef2 {
		t.Fatalf("PendingMessagesForAgent(default, p1) = %+v, want IDs [%d, %d]", defMsgs, idDef1, idDef2)
	}
	jobMsgs, err := s.PendingMessagesForAgent(JobsRoom, "p1")
	if err != nil {
		t.Fatal(err)
	}
	if len(jobMsgs) != 1 || jobMsgs[0].ID != idJob1 {
		t.Fatalf("PendingMessagesForAgent(jobs, p1) = %+v, want ID [%d]", jobMsgs, idJob1)
	}

	// 2. PendingForAgentCreationOrder: all rooms except jobs, ordered by (created_at, id).
	createdMsgs, err := s.PendingForAgentCreationOrder("p1")
	if err != nil {
		t.Fatal(err)
	}
	if len(createdMsgs) != 3 || createdMsgs[0].ID != idRev1 || createdMsgs[1].ID != idDef1 || createdMsgs[2].ID != idDef2 {
		t.Fatalf("PendingForAgentCreationOrder(p1) = %+v, want IDs [%d, %d, %d]", createdMsgs, idRev1, idDef1, idDef2)
	}

	// 3. PendingNudgesForAgent: grouped by room, ordered by MIN(id), with latest sender across kinds.
	nudges, err := s.PendingNudgesForAgent("p1")
	if err != nil {
		t.Fatal(err)
	}
	if len(nudges) != 3 {
		t.Fatalf("PendingNudgesForAgent(p1) len = %d, want 3: %+v", len(nudges), nudges)
	}
	if nudges[0].Room != DefaultRoom || nudges[0].Count != 2 || nudges[0].LatestFrom != "sender-b" {
		t.Fatalf("nudges[0] = %+v, want default count=2 latest=sender-b", nudges[0])
	}
	if nudges[1].Room != "review" || nudges[1].Count != 1 || nudges[1].LatestFrom != "sender-b" {
		t.Fatalf("nudges[1] = %+v, want review count=1 latest=sender-b", nudges[1])
	}
	if nudges[2].Room != JobsRoom || nudges[2].Count != 1 || nudges[2].LatestFrom != "sender-a" {
		t.Fatalf("nudges[2] = %+v, want jobs count=1 latest=sender-a", nudges[2])
	}

	// 4. PendingNudgeFor: direct single-room summary across all actor kinds.
	nudge, err := s.PendingNudgeFor(DefaultRoom, "p1")
	if err != nil {
		t.Fatal(err)
	}
	if nudge.Count != 2 || nudge.LatestFrom != "sender-b" {
		t.Fatalf("PendingNudgeFor(default, p1) = %+v, want count=2 latest=sender-b", nudge)
	}
}
