package cli

import (
	"context"
	"encoding/json"
	"github.com/kazuph/ikesu/internal/api"
	"os"
	"os/exec"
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

func TestWatchEndsWithItsSession(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name  string
		pid   int
		later string // the identity of pid at later looks; "" if it cannot be read, "ended" once it has
		looks int32  // before that
		end   bool
	}{
		{"it goes on", 100, "first", 0, false},
		{"it ends", 100, "ended", 3, true},
		{"it cannot be read for a while", 100, "", 3, false},
		{"it can never be read", 100, "", 0, false},
		{"its pid is another process", 100, "second", 3, true},
		{"it had ended before the watch began", 100, "ended", 0, true},
		{"it had ended and pid 1 took over", 1, "first", 0, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			var looks atomic.Int32
			many := make(chan struct{})
			go endWithProcess(ctx, tc.pid, func(pid int) (string, bool) {
				n := looks.Add(1)
				if n == 10 {
					close(many)
				}
				if pid != tc.pid {
					t.Errorf("looked at %d", pid)
				}
				if n <= tc.looks {
					return "first", false
				}
				if tc.later == "ended" {
					return "", true
				}
				return tc.later, false
			}, time.Millisecond, cancel)
			if tc.end {
				many = nil
			}
			select {
			case <-ctx.Done():
				if !tc.end || looks.Load() < tc.looks {
					t.Fatalf("ended after %d looks", looks.Load())
				}
			case <-many:
			case <-time.After(5 * time.Second):
				t.Fatal("did not end")
			}
		})
	}
}

func TestLookAtProcess(t *testing.T) {
	t.Parallel()
	if identity, ended := lookAtProcess(os.Getpid()); identity == "" || ended {
		t.Fatalf("this process: %q %v", identity, ended)
	}
	if _, ended := lookAtProcess(1); ended { // of another user
		t.Fatal("pid 1 has not ended")
	}
	cmd := exec.Command("true")
	if err := cmd.Run(); err != nil {
		t.Fatal(err)
	}
	if identity, ended := lookAtProcess(cmd.Process.Pid); identity != "" || !ended {
		t.Fatalf("an ended process: %q %v", identity, ended)
	}
}
