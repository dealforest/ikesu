package tui

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/session"
	"github.com/kazuph/ikesu/internal/teststate"
)

// Without a server too, a Claude pane takes the session its own process records,
// also when that record appears, or changes, after a session was found.
func TestLocalClaudeSessionFollowsItsOwnRecord(t *testing.T) {
	teststate.Lock(t)
	a := specRuntimeApp(t)
	home, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	pane, err := a.sup.SpawnWith(1, home, 80, 24, []string{"HOME=" + home, "CLAUDE_CONFIG_DIR="}, []string{"/bin/sh", "-c", "read line"})
	if err != nil {
		t.Fatal(err)
	}
	pane.SetAgent("claude")
	job := pane.LiveForegroundJob()
	start, ok := session.ProcessStart(job)
	if !ok {
		t.Fatal("no process")
	}
	write := func(path string, value map[string]any) {
		t.Helper()
		data, err := json.Marshal(value)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, append(data, '\n'), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	want := func(id string) {
		t.Helper()
		for range 2 {
			a.observeLocalSessions()
			if rec, _ := a.SessionRecord(1); rec.Value != id {
				t.Fatalf("session = %q, want %q", rec.Value, id)
			}
		}
	}
	cwd := pane.Snapshot().Cwd
	write(filepath.Join(home, ".claude", "projects", "project", "near.jsonl"), map[string]any{"sessionId": "near", "cwd": cwd, "timestamp": start.Format("2006-01-02T15:04:05.000Z07:00")})
	want("near")
	// A second Claude in the folder: the conversation can be of either.
	a.ExecCmd(model.CmdSplitFocused{Dir: layout.Vertical})
	ids := a.st.Workspaces[0].Tabs[0].Layout.PaneIDs()
	if len(ids) != 2 || a.sup.Get(ids[1]) == nil {
		t.Fatal("second pane was not started", ids)
	}
	other := a.sup.Get(ids[1])
	other.SetAgent("claude")
	if got := other.Snapshot().Cwd; got != cwd {
		t.Fatalf("second pane is in %q, not %q", got, cwd)
	}
	want("")
	for _, id := range []string{"mine", "after-clear"} {
		write(filepath.Join(home, ".claude", "sessions", fmt.Sprint(job.ProcessGroupID)+".json"), map[string]any{"pid": job.ProcessGroupID, "sessionId": id, "cwd": cwd, "startedAt": start.UnixMilli()})
		want(id)
	}
}
