package client

import (
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/render"
)

func TestMachineConnectionBlinkDeadline(t *testing.T) {
	t.Parallel()
	start := time.Unix(100, int64(100*time.Millisecond))
	boundary := time.Unix(100, int64(500*time.Millisecond))
	snapshot := &render.Input{}
	m := &machineClient{
		active:    "local",
		order:     []string{"local"},
		sidebar:   render.MachineSidebar{ConnectionBlinkTime: start},
		endpoints: map[string]*managedEndpoint{"local": {status: "connecting", snapshot: snapshot}},
	}
	if got := m.nextDeadline(); !got.IsZero() {
		t.Fatalf("deadline for Local alone = %v, want zero", got)
	}
	m.order = append(m.order, "remote")
	cases := []struct {
		name            string
		status          string
		snapshot        *render.Input
		snapshotAttempt uint64
		want            time.Time
	}{
		{name: "connecting", status: "connecting", want: boundary},
		{name: "retrying", status: "reconnecting", snapshot: snapshot, want: boundary},
		{name: "waiting for first snapshot", status: "online", want: boundary},
		{name: "stale snapshot", status: "online", snapshot: snapshot, want: boundary},
		{name: "current snapshot", status: "online", snapshot: snapshot, snapshotAttempt: 1},
		{name: "disconnected", status: "disconnected"},
		{name: "approval", status: "awaiting approval"},
		{name: "attention", status: "needs attention"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			m.endpoints["remote"] = &managedEndpoint{
				profile: machine.Profile{Enabled: true}, status: tc.status,
				snapshot: tc.snapshot, snapshotAttempt: tc.snapshotAttempt, attempt: 1,
			}
			if got := m.nextDeadline(); !got.Equal(tc.want) {
				t.Fatalf("next deadline = %v, want %v", got, tc.want)
			}
		})
	}

	m.endpoints["remote"].status = "reconnecting"
	m.sidebar.ConnectionBlinkTime = boundary
	next := time.Unix(101, 0)
	if got := m.nextDeadline(); !got.Equal(next) {
		t.Fatalf("deadline after painting the dim phase = %v, want %v", got, next)
	}
	m.paintQueued = true
	if !m.outputFence.Written([]byte("\x1b_Ga=p,i=1;\x1b\\"), boundary) {
		t.Fatal("image fence missing")
	}
	if got := m.nextDeadline(); !got.Equal(m.outputFence.Deadline()) {
		t.Fatalf("deadline with a queued paint = %v, want fence expiry %v", got, m.outputFence.Deadline())
	}
}
