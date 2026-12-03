package android

import (
	"context"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
)

func TestAnswerClearsResolvedEntriesWithoutWaitingForWatchEvent(t *testing.T) {
	t.Parallel()
	ctx := context.Background()

	makeDecision := func(id, status, responder string) api.Decision {
		d := api.Decision{
			DecisionID: id,
			Kind:       "ask",
			Status:     status,
			Title:      "確認 " + id,
			Options:    []api.DecisionOption{{ID: "yes", Label: "はい", Role: "approve"}},
		}
		if status == "answered" {
			d.Answer = &api.DecisionAnswer{Responder: responder, OptionIDs: []string{"yes"}}
		}
		return d
	}

	// 1. Already answered by another responder -> returns answered_elsewhere AND removes entry from Snapshot.
	r1 := NewDecisionRegistry("ikesu", 10*time.Minute, nil, nil, func(string) {})
	r1.HasClients = func() bool { return true }
	r1.GetDecisionFn = func(context.Context, string, string) (api.Decision, error) {
		return makeDecision("d-other", "answered", "mac-dialog"), nil
	}
	d1 := makeDecision("d-other", "pending", "")
	r1.OnWatchEvent(ctx, core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local", Label: "local"}, Decision: &d1})
	snap := r1.Snapshot(ctx)
	if len(snap) != 1 {
		t.Fatalf("expected 1 snapshot entry, got %d", len(snap))
	}
	pub1 := snap[0]["id"].(string)
	res1, err := r1.Answer(ctx, AnswerMessage{ID: pub1, Sequence: "seq-1", Options: []string{"yes"}})
	if err != nil {
		t.Fatalf("Answer failed: %v", err)
	}
	if res1["status"] != "answered_elsewhere" {
		t.Fatalf("expected answered_elsewhere, got %v", res1)
	}
	if after := r1.Snapshot(ctx); len(after) != 0 {
		t.Fatalf("resolved entry leaked in Snapshot after answered_elsewhere: %d", len(after))
	}

	// 2. Already answered prior to a new sequence submission -> returns answered_elsewhere AND removes entry.
	r2 := NewDecisionRegistry("ikesu", 10*time.Minute, nil, nil, func(string) {})
	r2.HasClients = func() bool { return true }
	r2.GetDecisionFn = func(context.Context, string, string) (api.Decision, error) {
		return makeDecision("d-self", "answered", "android"), nil
	}
	d2 := makeDecision("d-self", "pending", "")
	r2.OnWatchEvent(ctx, core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local", Label: "local"}, Decision: &d2})
	pub2 := r2.Snapshot(ctx)[0]["id"].(string)
	res2, err := r2.Answer(ctx, AnswerMessage{ID: pub2, Sequence: "seq-2", Options: []string{"yes"}})
	if err != nil {
		t.Fatalf("Answer failed: %v", err)
	}
	if res2["status"] != "answered_elsewhere" {
		t.Fatalf("expected answered_elsewhere when already answered before new sequence, got %v", res2)
	}
	if after := r2.Snapshot(ctx); len(after) != 0 {
		t.Fatalf("resolved entry leaked in Snapshot after self-answered: %d", len(after))
	}

	// 3. Normal answer succeeds -> removes entry from Snapshot immediately even before watch resolved arrives.
	r3 := NewDecisionRegistry("ikesu", 10*time.Minute, nil, nil, func(string) {})
	r3.HasClients = func() bool { return true }
	calls := 0
	r3.GetDecisionFn = func(context.Context, string, string) (api.Decision, error) {
		calls++
		if calls == 1 {
			return makeDecision("d-ok", "pending", ""), nil
		}
		return makeDecision("d-ok", "answered", "android"), nil
	}
	r3.RunAnswerFn = func(context.Context, ...string) core.CommandResult {
		return core.CommandResult{Code: 0}
	}
	d3 := makeDecision("d-ok", "pending", "")
	r3.OnWatchEvent(ctx, core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local", Label: "local"}, Decision: &d3})
	pub3 := r3.Snapshot(ctx)[0]["id"].(string)
	res3, err := r3.Answer(ctx, AnswerMessage{ID: pub3, Sequence: "seq-3", Options: []string{"yes"}})
	if err != nil {
		t.Fatalf("Answer failed: %v", err)
	}
	if res3["status"] != "answered" {
		t.Fatalf("expected answered, got %v", res3)
	}
	if after := r3.Snapshot(ctx); len(after) != 0 {
		t.Fatalf("answered entry leaked in Snapshot before watch resolved: %d", len(after))
	}
}
