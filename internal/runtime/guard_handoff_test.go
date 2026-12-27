package runtime

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/kazuph/ikesu/internal/guard"
)

func TestHandoffRebindsEveryGuardMarker(t *testing.T) {
	s := NewSupervisor()
	root := t.TempDir()
	socket := filepath.Join(root, "live.sock")
	for id := 1; id <= 2; id++ {
		a := guard.NewAssets(root, fmt.Sprintf("p_%d", id), "/usr/bin/true", guard.Config{})
		_, e := a.Prepare([]string{"HOME=" + root, "PATH=/bin", fmt.Sprintf("IKESU_PANE_ID=p%d", id), "IKESU_SOCKET_PATH=" + root + "/stale.sock"}, root)
		if e != nil {
			t.Fatal(e)
		}
		if e = a.Sync("codex"); e != nil {
			t.Fatal(e)
		}
		s.panes[id] = &Pane{ID: id, guard: guard.Import(a.Transfer())}
	}
	if e := s.RebindGuardSocket(socket); e != nil {
		t.Fatal(e)
	}
	for id, p := range s.panes {
		meta, active, e := guard.ReadMarker(guard.Input{Env: map[string]string{"IKESU_GUARD_MARKER": p.GuardMarkerPath(), "IKESU_PANE_ID": fmt.Sprintf("p%d", id), "IKESU_SOCKET_PATH": root + "/stale.sock"}})
		if e != nil || !active || meta.Socket != socket {
			t.Fatal(meta, active, e)
		}
	}
}

func TestHandoffDoesNotInjectDisabledGuard(t *testing.T) {
	s := NewSupervisor()
	root := t.TempDir()
	disabled := false
	a := guard.NewAssets(root, "p_1", "/usr/bin/true", guard.Config{Enabled: &disabled})
	if _, err := a.Prepare([]string{"IKESU_PANE_ID=p1", "PATH=/bin"}, root); err != nil {
		t.Fatal(err)
	}
	s.panes[1] = &Pane{ID: 1, guard: guard.Import(a.Transfer())}
	if err := s.RebindGuardSocket(filepath.Join(root, "next.sock")); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(filepath.Join(root, "guard")); !os.IsNotExist(err) {
		t.Fatalf("disabled pane gained assets: %v", err)
	}
}

func TestHandoffRestoresEarlierPanesWhenLaterGenerationFails(t *testing.T) {
	s := NewSupervisor()
	root := t.TempDir()
	old := map[int]string{}
	for id := 1; id <= 2; id++ {
		a := guard.NewAssets(root, fmt.Sprintf("p_%d", id), "/usr/bin/true", guard.Config{})
		if _, err := a.Prepare([]string{fmt.Sprintf("IKESU_PANE_ID=p%d", id), "PATH=/usr/bin:/bin", "IKESU_SOCKET_PATH=" + root + "/old.sock"}, root); err != nil {
			t.Fatal(err)
		}
		if err := a.Sync("codex"); err != nil {
			t.Fatal(err)
		}
		name, err := os.Readlink(filepath.Join(root, "guard", "shell", fmt.Sprintf("p_%d", id), "current"))
		if err != nil {
			t.Fatal(err)
		}
		old[id] = name
		s.panes[id] = &Pane{ID: id, guard: guard.Import(a.Transfer())}
	}
	bad := filepath.Join(root, "guard", "shell", "p_2", "bash-env.current")
	if err := os.Remove(bad); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(bad, 0700); err != nil {
		t.Fatal(err)
	}
	if err := s.RebindGuardSocket(filepath.Join(root, "next.sock")); err == nil {
		t.Fatal("later pane publication unexpectedly succeeded")
	}
	for id, p := range s.panes {
		current, err := os.Readlink(filepath.Join(root, "guard", "shell", fmt.Sprintf("p_%d", id), "current"))
		if err != nil || current != old[id] {
			t.Fatalf("pane %d retained new generation %s: %v", id, current, err)
		}
		state := p.guard.Transfer()
		if state.Executable != "/usr/bin/true" || state.Meta.Socket != root+"/old.sock" {
			t.Fatalf("pane %d retained new binding: %+v", id, state)
		}
	}
}

func TestHandoffThreePaneMidFailureRollsBackAllPanes(t *testing.T) {
	s := NewSupervisor()
	root := t.TempDir()
	oldSock := filepath.Join(root, "old.sock")
	newSock := filepath.Join(root, "new.sock")
	type paneSnap struct {
		gen    string
		prefix []byte
		marker []byte
		shims  map[string][]byte
	}
	before := map[int]paneSnap{}
	cfg := guard.Config{}
	for id := 1; id <= 3; id++ {
		paneName := fmt.Sprintf("p_%d", id)
		a := guard.NewAssets(root, paneName, "/usr/bin/true", cfg)
		if _, err := a.Prepare([]string{
			"HOME=" + root,
			"PATH=/usr/bin:/bin",
			fmt.Sprintf("IKESU_PANE_ID=p%d", id),
			"IKESU_SOCKET_PATH=" + oldSock,
		}, root); err != nil {
			t.Fatal(err)
		}
		if err := a.Sync("codex"); err != nil {
			t.Fatal(err)
		}
		shellDir := filepath.Join(root, "guard", "shell", paneName)
		gen, err := os.Readlink(filepath.Join(shellDir, "current"))
		if err != nil {
			t.Fatal(err)
		}
		prefix, err := os.ReadFile(filepath.Join(shellDir, "claude-prefix"))
		if err != nil {
			t.Fatal(err)
		}
		marker, err := os.ReadFile(a.MarkerPath)
		if err != nil {
			t.Fatal(err)
		}
		shims := make(map[string][]byte, len(cfg.Commands()))
		for _, cmd := range cfg.Commands() {
			b, err := os.ReadFile(filepath.Join(a.Bin, cmd))
			if err != nil {
				t.Fatal(err)
			}
			shims[cmd] = b
		}
		before[id] = paneSnap{gen: gen, prefix: prefix, marker: marker, shims: shims}
		s.panes[id] = &Pane{ID: id, guard: guard.Import(a.Transfer())}
	}
	// Fail on pane 2 (middle of 3 panes) so pane 1 must roll back via returned
	// checkpoint, pane 2 via internal rollback, and pane 3 stays untouched.
	bad := filepath.Join(root, "guard", "shell", "p_2", "bash-env.current")
	if err := os.Remove(bad); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(bad, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := s.RebindGuardSocket(newSock); err == nil {
		t.Fatal("mid-pane failure unexpectedly succeeded")
	}
	wantExe, err := os.Stat("/usr/bin/true")
	if err != nil {
		t.Fatal(err)
	}
	for id := 1; id <= 3; id++ {
		paneName := fmt.Sprintf("p_%d", id)
		p := s.panes[id]
		snap := before[id]
		shellDir := filepath.Join(root, "guard", "shell", paneName)
		if gen, err := os.Readlink(filepath.Join(shellDir, "current")); err != nil || gen != snap.gen {
			t.Fatalf("pane %d generation=%q want %q err=%v", id, gen, snap.gen, err)
		}
		if exeInfo, err := os.Stat(filepath.Join(shellDir, "ikesu")); err != nil || !os.SameFile(exeInfo, wantExe) {
			t.Fatalf("pane %d runtime executable not restored: info=%v err=%v", id, exeInfo, err)
		}
		if prefix, err := os.ReadFile(filepath.Join(shellDir, "claude-prefix")); err != nil || !bytes.Equal(prefix, snap.prefix) {
			t.Fatalf("pane %d claude-prefix changed: err=%v", id, err)
		}
		if marker, err := os.ReadFile(p.GuardMarkerPath()); err != nil || !bytes.Equal(marker, snap.marker) {
			t.Fatalf("pane %d marker changed: err=%v", id, err)
		}
		meta, active, err := guard.ReadMarker(guard.Input{Env: map[string]string{
			"IKESU_GUARD_MARKER": p.GuardMarkerPath(),
			"IKESU_PANE_ID":      fmt.Sprintf("p%d", id),
			"IKESU_SOCKET_PATH":  newSock,
		}})
		if err != nil || !active || meta.Socket != oldSock {
			t.Fatalf("pane %d marker socket not restored: meta=%+v active=%v err=%v", id, meta, active, err)
		}
		binDir := filepath.Join(root, "guard", "bin", paneName)
		for cmd, wantBody := range snap.shims {
			path := filepath.Join(binDir, cmd)
			info, err := os.Lstat(path)
			if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0o700 {
				t.Fatalf("pane %d shim %s mode=%v err=%v", id, cmd, info, err)
			}
			gotBody, err := os.ReadFile(path)
			if err != nil || !bytes.Equal(gotBody, wantBody) {
				t.Fatalf("pane %d shim %s content changed: err=%v", id, cmd, err)
			}
		}
		state := p.guard.Transfer()
		if state.Executable != "/usr/bin/true" || state.Meta.Socket != oldSock {
			t.Fatalf("pane %d transfer state retained new binding: %+v", id, state)
		}
	}
}

func TestHandoffReboundGuardAllowsSafeAndBlocksUnauthorized(t *testing.T) {
	s := NewSupervisor()
	root := t.TempDir()
	oldSock := filepath.Join(root, "old.sock")
	newSock := filepath.Join(root, "new.sock")
	a := guard.NewAssets(root, "p_1", "/usr/bin/true", guard.Config{})
	env, err := a.Prepare([]string{
		"HOME=" + root,
		"PATH=/usr/bin:/bin",
		"IKESU_PANE_ID=p1",
		"IKESU_SOCKET_PATH=" + oldSock,
	}, root)
	if err != nil {
		t.Fatal(err)
	}
	if err := a.Sync("codex"); err != nil {
		t.Fatal(err)
	}
	s.panes[1] = &Pane{ID: 1, guard: guard.Import(a.Transfer())}
	if err := s.RebindGuardSocket(newSock); err != nil {
		t.Fatal(err)
	}

	// Marker must point at the new socket.
	meta, active, err := guard.ReadMarker(guard.Input{Env: guard.EnvMap(env)})
	if err != nil || !active || meta.Socket != newSock {
		t.Fatalf("rebound marker=%+v active=%v err=%v", meta, active, err)
	}

	// Safe (allowed) command passes after rebind.
	var allowOut bytes.Buffer
	if !guard.Authorize(guard.Config{}, root, guard.Input{
		Command: "git",
		Args:    []string{"status"},
		Cwd:     root,
		Env:     guard.EnvMap(env),
	}, "shim", &allowOut, nil) {
		t.Fatalf("allowed command was blocked after rebind: %s", allowOut.String())
	}

	// Unauthorized dangerous command is still blocked after rebind.
	var blockOut bytes.Buffer
	if guard.Authorize(guard.Config{}, root, guard.Input{
		Command: "dd",
		Cwd:     root,
		Env:     guard.EnvMap(env),
	}, "shim", &blockOut, nil) {
		t.Fatal("unauthorized command was allowed after rebind")
	}
}

func TestHandoffRelativeSocketFailsWithoutPanic(t *testing.T) {
	s := NewSupervisor()
	root := t.TempDir()
	oldSock := filepath.Join(root, "old.sock")
	for id := 1; id <= 2; id++ {
		a := guard.NewAssets(root, fmt.Sprintf("p_%d", id), "/usr/bin/true", guard.Config{})
		if _, err := a.Prepare([]string{
			"HOME=" + root,
			"PATH=/usr/bin:/bin",
			fmt.Sprintf("IKESU_PANE_ID=p%d", id),
			"IKESU_SOCKET_PATH=" + oldSock,
		}, root); err != nil {
			t.Fatal(err)
		}
		if err := a.Sync("codex"); err != nil {
			t.Fatal(err)
		}
		s.panes[id] = &Pane{ID: id, guard: guard.Import(a.Transfer())}
	}
	if err := s.RebindGuardSocket("relative.sock"); err == nil {
		t.Fatal("relative socket unexpectedly succeeded")
	}
	for id := 1; id <= 2; id++ {
		if got := s.panes[id].guard.Transfer().Meta.Socket; got != oldSock {
			t.Fatalf("pane %d socket=%q want %q", id, got, oldSock)
		}
	}
}
