package runtime

import (
	"context"
	"errors"
	"fmt"
	"image/color"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/charmbracelet/x/vt"
	"github.com/kazuph/ikesu/internal/teststate"
)

// echoPanes prints "pane N" with some history in each pane and then answers
// every line it is sent.
func echoPanes(t *testing.T, s *Supervisor, count int) {
	t.Helper()
	for id := 1; id <= count; id++ {
		script := fmt.Sprintf(`i=0; while [ $i -lt %d ]; do echo "row $i of %d"; i=$((i+1)); done; echo "pane %d"; while read line; do echo "got $line"; done`, 20*id, id, id)
		if _, err := s.SpawnWith(id, t.TempDir(), 40, 10, nil, []string{"/bin/sh", "-c", script}); err != nil {
			t.Fatal(err)
		}
	}
	for id := 1; id <= count; id++ {
		waitPaneText(t, s.Get(id), fmt.Sprintf("pane %d", id))
	}
}

func waitPaneText(t *testing.T, p *Pane, text string) {
	t.Helper()
	for until := time.Now().Add(5 * time.Second); !strings.Contains(p.ScreenText(), text); time.Sleep(time.Millisecond) {
		if time.Now().After(until) {
			t.Fatalf("pane %d does not show %q:\n%s", p.ID, text, p.ScreenText())
		}
	}
}

func history(p *Pane) (rows []string) {
	p.WithEmu(func(e *vt.Emulator) {
		for i := range e.Scrollback().Len() {
			rows = append(rows, strings.TrimRight(e.Scrollback().Line(i).String(), " "))
		}
	})
	return rows
}

func TestHandoffPacksEveryPaneInOrder(t *testing.T) {
	teststate.Lock(t)
	s, next := NewSupervisor(), NewSupervisor()
	defer s.KillAll()
	defer next.KillAll()
	const count = 3*handoffPanesAtOnce + 1
	echoPanes(t, s, count)
	var stages []string
	s.OnHandoffStage(func(stage string) { stages = append(stages, stage) })
	states, files, err := s.PauseHandoff()
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(stages, []string{"pause panes", "pack panes"}) {
		t.Errorf("stages %q", stages)
	}
	if len(states) != count || len(files) != count {
		t.Fatalf("%d states, %d files", len(states), len(files))
	}
	screens, rows := map[int]string{}, map[int][]string{}
	for i, state := range states {
		p := s.Get(i + 1)
		if state.ID != p.ID || state.PID != p.ShellPID() {
			t.Errorf("place %d holds pane %d", i, state.ID)
		}
		alone, err := p.emu.MarshalHandoff()
		if err != nil || len(alone) != len(state.Terminal) {
			t.Errorf("pane %d: %d bytes together, %d alone, %v", p.ID, len(state.Terminal), len(alone), err)
		}
		screens[p.ID], rows[p.ID] = p.ScreenText(), history(p)
	}
	if err := next.ImportHandoff(states, files); err != nil {
		t.Fatal(err)
	}
	s.ReleaseHandoff()
	for id := 1; id <= count; id++ {
		p := next.Get(id)
		if got := p.ScreenText(); got != screens[id] {
			t.Errorf("pane %d shows\n%s\nwant\n%s", id, got, screens[id])
		}
		if got := history(p); len(got) < 5 || !slices.Equal(got, rows[id]) {
			t.Errorf("pane %d has %d rows of history, want %d", id, len(got), len(rows[id]))
		}
	}
	next.StartImported()
	for id := 1; id <= count; id++ {
		next.Input(id, fmt.Appendf(nil, "key %d\n", id))
		waitPaneText(t, next.Get(id), fmt.Sprintf("got key %d", id)) // its own PTY
	}
}

// unknownColor cannot be packed: gob does not know the type.
type unknownColor struct{}

func (unknownColor) RGBA() (r, g, b, a uint32) { return 0, 0, 0, 0 }

func openFiles(t *testing.T) int {
	t.Helper()
	entries, err := os.ReadDir("/dev/fd")
	if err != nil {
		t.Fatal(err)
	}
	return len(entries)
}

func TestHandoffFailureOfOnePaneKeepsAllRunning(t *testing.T) {
	teststate.Lock(t)
	s := NewSupervisor()
	defer s.KillAll()
	const count = 2*handoffPanesAtOnce + 1
	echoPanes(t, s, count)
	const broken = handoffPanesAtOnce
	s.Get(broken).WithEmu(func(e *vt.Emulator) { e.SetForegroundColor(unknownColor{}) })
	want := func() error { _, err := s.Get(broken).emu.MarshalHandoff(); return err }()
	if want == nil {
		t.Fatal("the broken pane can be packed")
	}
	before := openFiles(t)
	states, files, err := s.PauseHandoff()
	if err == nil || err.Error() != want.Error() || states != nil || files != nil {
		t.Fatalf("got %d states, %d files, %v; want %v", len(states), len(files), err, want)
	}
	if after := openFiles(t); after != before {
		t.Errorf("%d open files, %d before", after, before)
	}
	for id := 1; id <= count; id++ {
		s.Input(id, fmt.Appendf(nil, "still %d\n", id))
		waitPaneText(t, s.Get(id), fmt.Sprintf("got still %d", id))
	}
	// The next try goes through once the pane is fine again.
	s.Get(broken).WithEmu(func(e *vt.Emulator) { e.SetForegroundColor(color.RGBA{A: 255}) })
	states, files, err = s.PauseHandoff()
	if err != nil || len(states) != count {
		t.Fatalf("%d states, %v", len(states), err)
	}
	for _, f := range files {
		f.Close()
	}
	s.ResumeHandoff()
}

func TestEachPaneAtOnceIsBoundedAndReportsTheFirstFailure(t *testing.T) {
	giveUp, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	var running, most, ran atomic.Int64
	full := make(chan struct{})
	var once sync.Once
	if err := eachPaneAtOnce(50, func(int) error {
		now := running.Add(1)
		defer running.Add(-1)
		for old := most.Load(); now > old && !most.CompareAndSwap(old, now); old = most.Load() {
		}
		if now == handoffPanesAtOnce {
			once.Do(func() { close(full) })
		}
		select {
		case <-full: // everyone waits until as many as allowed run
		case <-giveUp.Done():
		}
		if ran.Add(1) <= handoffPanesAtOnce {
			time.Sleep(50 * time.Millisecond) // one too many would start by now
		}
		return nil
	}); err != nil || ran.Load() != 50 || most.Load() != handoffPanesAtOnce {
		t.Errorf("ran %d, %d at once, %v", ran.Load(), most.Load(), err)
	}
	first, later := errors.New("first"), errors.New("later")
	laterDone := make(chan struct{})
	err := eachPaneAtOnce(50, func(i int) error {
		switch i {
		case 1:
			select {
			case <-laterDone: // fails last, but stands first
			case <-giveUp.Done():
			}
			return first
		case 2:
			close(laterDone)
			return later
		}
		return nil
	})
	if !errors.Is(err, first) {
		t.Errorf("reported %v", err)
	}
	if err := eachPaneAtOnce(0, func(int) error { return first }); err != nil {
		t.Error(err)
	}
}

func TestHandoffImportFailureClosesWhatItOpened(t *testing.T) {
	teststate.Lock(t)
	s, next := NewSupervisor(), NewSupervisor()
	defer s.KillAll()
	defer next.KillAll()
	const count = handoffPanesAtOnce + 1
	echoPanes(t, s, count)
	before := openFiles(t)
	states, files, err := s.PauseHandoff()
	if err != nil {
		t.Fatal(err)
	}
	states[1].Terminal = []byte("not a terminal")
	if err := next.ImportHandoff(states, files); err == nil {
		t.Fatal("restored a broken pane")
	}
	if after := openFiles(t); after != before {
		t.Errorf("%d open files, %d before", after, before)
	}
	s.ResumeHandoff() // the next server failed: this one goes on
	for id := 1; id <= count; id++ {
		s.Input(id, fmt.Appendf(nil, "still %d\n", id))
		waitPaneText(t, s.Get(id), fmt.Sprintf("got still %d", id))
	}
}

func TestHandoffCanceledWhilePackingTheLastPanes(t *testing.T) {
	teststate.Lock(t)
	s := NewSupervisor()
	defer s.KillAll()
	echoPanes(t, s, 2)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s.OnHandoffStage(func(stage string) {
		if stage != "pause panes" {
			return
		}
		// Both panes are held while they are packed, until the cancel.
		s.Get(1).mu.Lock()
		s.Get(2).mu.Lock()
		time.AfterFunc(100*time.Millisecond, func() {
			cancel()
			s.Get(1).mu.Unlock()
			s.Get(2).mu.Unlock()
		})
	})
	states, files, err := s.PauseHandoffContext(ctx)
	if !errors.Is(err, context.Canceled) || states != nil || files != nil {
		t.Fatalf("%d states, %d files, %v", len(states), len(files), err)
	}
	for id := 1; id <= 2; id++ {
		s.Input(id, []byte("on\n"))
		waitPaneText(t, s.Get(id), "got on")
	}
}
