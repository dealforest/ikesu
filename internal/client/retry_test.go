package client

import (
	"errors"
	"testing"
	"time"
)

func TestEndpointRetryBackoffCapsAndOnlyStableConnectionsReset(t *testing.T) {
	now := time.Unix(1, 0)
	for _, local := range []bool{false, true} {
		var policy retryPolicy
		want := 500 * time.Millisecond
		limit := 120 * time.Second
		if local {
			limit = 30 * time.Second
		}
		for attempt := 0; attempt < 12; attempt++ {
			policy.failed(now, local, false)
			if got := policy.next.Sub(now); got != want {
				t.Fatalf("local=%v attempt=%d got %s want %s", local, attempt, got, want)
			}
			if retry, _ := policy.due(policy.next.Add(-time.Nanosecond)); retry {
				t.Fatal("retry happened before the specified interval")
			}
			if retry, notify := policy.due(policy.next); !retry || notify {
				t.Fatal("ordinary reconnect notified or failed to retry")
			}
			policy.connected(now)
			policy.failed(now.Add(stableConnection-time.Nanosecond), local, false)
			want = min(limit, want*2)
			if policy.delay != want {
				t.Fatal("short connection reset backoff")
			}
			want = min(limit, want*2)
		}
		policy.connected(now)
		policy.failed(now.Add(stableConnection), local, false)
		if policy.delay != initialRetryDelay {
			t.Fatal("stable connection did not reset backoff")
		}
	}
}

func TestEndpointAttentionRetryNotifiesOnceAndApprovalExpiryRequiresClick(t *testing.T) {
	now := time.Unix(1, 0)
	var policy retryPolicy
	policy.failed(now, false, true)
	if policy.next.Sub(now) != 30*time.Second {
		t.Fatal("needs-action retry interval changed")
	}
	if retry, notify := policy.due(now); retry || notify {
		t.Fatal("initial failure produced a retry notification")
	}
	if retry, notify := policy.due(now.Add(30 * time.Second)); !retry || !notify {
		t.Fatal("needs-action retry did not notify")
	}
	if retry, notify := policy.due(now.Add(time.Minute)); retry || notify {
		t.Fatal("retry notification repeated")
	}
	policy.approvalExpired()
	if retry, _ := policy.due(now.Add(time.Hour)); retry {
		t.Fatal("expired approval retried without a header click")
	}
	policy.retryNow(now)
	if retry, _ := policy.due(now); !retry {
		t.Fatal("header click did not retry")
	}
}

// A server that announces its restart did not fail: the client comes back as
// fast after the sixth replacement in a row as after the first. What fails
// after that waits longer each time.
func TestAnnouncedRestartsDoNotSlowReconnectsDown(t *testing.T) {
	m, e, message := holdFixture(t)
	for n := range 6 {
		reconnected(e)
		e.retry.connected(time.Now())
		e.snapshotAttempt = e.attempt // its screen came
		before := time.Now()
		message(msg{Type: "restart", InputHeld: true})
		if next := e.retry.next; next.Before(before.Add(initialRetryDelay)) || next.After(time.Now().Add(initialRetryDelay)) {
			t.Fatalf("replacement %d: the client comes back after %v", n+1, next.Sub(before))
		}
	}
	for _, want := range []time.Duration{2 * initialRetryDelay, 4 * initialRetryDelay} {
		m.fail("local", errors.New("connection refused"))
		if e.retry.delay != want {
			t.Fatalf("after a failed connection: %v, want %v", e.retry.delay, want)
		}
	}
	// So is a server that never gets as far as a screen, whatever it announces.
	reconnected(e)
	e.retry.connected(time.Now())
	message(msg{Type: "restart", InputHeld: true})
	if e.retry.delay != 8*initialRetryDelay {
		t.Fatalf("after a restart without a screen: %v", e.retry.delay)
	}
	// A connection that ends without a word is a failure, however short.
	reconnected(e)
	e.retry.connected(time.Now())
	e.snapshotAttempt = e.attempt
	m.fail("local", errors.New("EOF"))
	if e.retry.delay != 16*initialRetryDelay {
		t.Fatalf("after a lost connection: %v", e.retry.delay)
	}
}
