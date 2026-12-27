package cli

import (
	"context"
	"encoding/json"
	"github.com/kazuph/ikesu/internal/api"
	"os"
	"sync/atomic"
	"testing"
	"time"
)

func TestDecisionWatchLineContractAndRetry(t *testing.T) {
	record := api.Decision{DecisionID: "dec-test", Kind: "ask", Title: "Whole", Status: "pending", Options: []api.DecisionOption{{ID: "yes", Label: "Yes", Role: "approve"}}}
	owner := decisionMachine{"saved", "Mini"}
	for _, event := range []string{"created", "resolved", "machine_up", "machine_down"} {
		row := decisionWatchLine{Event: event, Machine: owner}
		if event == "created" || event == "resolved" {
			row.Decision = &record
		}
		if event == "machine_down" {
			row.Reason = "disconnected"
		}
		raw, err := json.Marshal(row)
		if err != nil {
			t.Fatal(err)
		}
		var obj map[string]json.RawMessage
		if json.Unmarshal(raw, &obj) != nil {
			t.Fatal(string(raw))
		}
		if len(obj) != map[string]int{"created": 3, "resolved": 3, "machine_up": 2, "machine_down": 3}[event] {
			t.Fatal(string(raw))
		}
		var got decisionWatchLine
		if json.Unmarshal(raw, &got) != nil || got.Machine != owner {
			t.Fatal(string(raw))
		}
		if row.Decision != nil && (got.Decision.Title != record.Title || len(got.Decision.Options) != 1) {
			t.Fatal(string(raw))
		}
	}
	if watchRetry(0, false) != decisionRetryInitial || watchRetry(decisionRetryInitial, false) != 2*decisionRetryInitial || watchRetry(decisionRetryLimit, false) != decisionRetryLimit || watchRetry(time.Second, true) != 10*time.Minute {
		t.Fatal("retry contract")
	}
	reason, auth := decisionAuthReason("To authenticate, visit: https://login.example/test\n")
	if !auth || reason != "SSH authentication required: https://login.example/test" {
		t.Fatal(reason, auth)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if waitDecisionRetry(ctx, 10*time.Minute) {
		t.Fatal("retry ignored cancellation")
	}
}
func TestDecisionWatchIdlePipeClose(t *testing.T) {
	read, write, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer write.Close()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	stop := watchOutputClosed(write, cancel)
	defer stop()
	read.Close()
	select {
	case <-ctx.Done():
	case <-time.After(time.Second):
		t.Fatal("idle pipe close did not cancel")
	}
}

func TestDeliveryRecoveryUsesExistingWatchUpdatedLine(t *testing.T) {
	previous := api.Decision{DecisionID: "dec-test", Status: "answered", Delivery: &api.DecisionDelivery{Status: "pending", Text: "回答文"}}
	d := recoverDelivery(previous, api.Decision{DecisionID: "dec-test", Status: "answered"})
	if d.Delivery == nil || d.Delivery.Status != "failed" || d.Delivery.Text != "回答文" || d.Delivery.Reason != "サーバーの再起動" {
		t.Fatal(d)
	}
	row := decisionWatchLine{Event: "updated", Machine: decisionMachine{ID: "local"}, Decision: &d}
	raw, err := json.Marshal(row)
	if err != nil {
		t.Fatal(err)
	}
	var legacy struct {
		Event    string `json:"event"`
		Decision struct {
			Status string `json:"status"`
		} `json:"decision"`
	}
	if err := json.Unmarshal(raw, &legacy); err != nil || legacy.Event != "updated" || legacy.Decision.Status != "answered" {
		t.Fatal(string(raw), err)
	}
}

func TestWatchEndsWithItsParent(t *testing.T) {
	t.Parallel()
	var parent atomic.Int32
	parent.Store(100)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	looks := make(chan struct{}, 100)
	go watchParentEnded(ctx, func() int { looks <- struct{}{}; return int(parent.Load()) }, time.Millisecond, cancel)
	for range 3 {
		<-looks
	}
	if ctx.Err() != nil {
		t.Fatal("ended while its parent was there")
	}
	parent.Store(1)
	select {
	case <-ctx.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("did not end with its parent")
	}
}
