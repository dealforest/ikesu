package runtime

import (
	"testing"
	"time"

	"github.com/charmbracelet/x/vt"
	"github.com/kazuph/ikesu/internal/teststate"
)

func TestScrollbackGrows(t *testing.T) {
	teststate.Lock(t)
	teststate.Setenv(t, "SHELL", "/bin/sh")
	s := NewSupervisor()
	p, err := s.Spawn(1, t.TempDir(), 60, 20)
	if err != nil {
		t.Fatal(err)
	}
	defer s.KillAll()
	// wait for shell to be ready
	time.Sleep(800 * time.Millisecond)
	s.Input(1, []byte("seq 1 80\n"))
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if p.Snapshot().ScrollbackLen > 10 {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("scrollback=%d after seq", p.Snapshot().ScrollbackLen)
}

func TestScrollbackRetainsWideLineEndFromPTY(t *testing.T) {
	teststate.Lock(t)
	s := NewSupervisor()
	p, err := s.SpawnWith(1, t.TempDir(), 60, 5, nil, []string{"/bin/sh", "-c", "i=0; while [ $i -lt 20 ]; do printf '日本語あいう\\n'; i=$((i+1)); done; printf DONE; exec sleep 60"})
	if err != nil {
		t.Fatal(err)
	}
	defer s.KillAll()
	deadline := time.Now().Add(3 * time.Second)
	for p.Snapshot().ScrollbackLen < 10 {
		if time.Now().After(deadline) {
			t.Fatal("real PTY did not produce scrollback")
		}
		time.Sleep(10 * time.Millisecond)
	}
	row := p.BufferLines()[0]
	if row[10].Content != "う" || row[10].Width != 2 || row[11].Width != 0 {
		t.Fatalf("wide line end lost its continuation: %+v %+v", row[10], row[11])
	}
}

func TestForegroundAgentPreservesScrollbackOnED3WhileShellClears(t *testing.T) {
	newPane := func(agentID string) *Pane {
		e := vt.NewEmulator(40, 5)
		e.SetScrollbackSize(ScrollbackSize)
		p := &Pane{ID: 1, emu: e, agentID: agentID}
		p.writeRecorded([]byte("line1\r\nline2\r\nline3\r\nline4\r\nline5\r\nline6\r\nline7\r\n"))
		return p
	}

	// Foreground agent (e.g. agy/Ink sending ESC[2J ESC[3J ESC[H on Ask or resize) keeps scrollback.
	agentPane := newPane("agy")
	before := agentPane.emu.ScrollbackLen()
	if before == 0 {
		t.Fatal("expected scrollback before agent ED 2 + ED 3")
	}
	agentPane.writeRecorded([]byte("\x1b[2J\x1b[3J\x1b[HQuestion 1/1:\r\n"))
	if got := agentPane.emu.ScrollbackLen(); got < before {
		t.Fatalf("agent ED 3 dropped scrollback: got=%d before=%d", got, before)
	}
	if agentPane.read.historyLen() != agentPane.emu.ScrollbackLen() {
		t.Fatalf("readBuffer/emu history mismatch: read=%d emu=%d", agentPane.read.historyLen(), agentPane.emu.ScrollbackLen())
	}

	// Plain shell (agentID == "") still clears scrollback on ED 3 as expected by clear/parity tests.
	shellPane := newPane("")
	if shellPane.emu.ScrollbackLen() == 0 {
		t.Fatal("expected scrollback before shell ED 3")
	}
	shellPane.writeRecorded([]byte("\x1b[3J\x1b[H\x1b[2J"))
	if got := shellPane.emu.ScrollbackLen(); got != 0 {
		t.Fatalf("shell ED 3 did not clear scrollback: got=%d", got)
	}
	if shellPane.read.historyLen() != 0 {
		t.Fatalf("shell readBuffer history not cleared: got=%d", shellPane.read.historyLen())
	}
}
