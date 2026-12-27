package guard

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

func TestWriteGeneratedEnforcesModeAcrossUmasks(t *testing.T) {
	for _, mask := range []int{0o177, 0o077, 0o000} {
		dir := t.TempDir()
		oldMask := syscall.Umask(mask)
		func() {
			defer syscall.Umask(oldMask)

			// 1. Fresh file under restrictive or permissive umask.
			fresh := filepath.Join(dir, "fresh")
			want := []byte("#!/bin/sh\necho fresh\n")
			if err := writeGenerated(fresh, want, 0o700); err != nil {
				t.Fatalf("umask %04o fresh: %v", mask, err)
			}
			assertRegularModeAndData(t, fresh, 0o700, want)

			// 2. Existing file with matching content but wrong permissions (0600, 0755, and sticky 01700).
			for _, badMode := range []os.FileMode{0o600, 0o755, os.ModeSticky | 0o700} {
				sameContent := filepath.Join(dir, "same-"+badMode.String())
				if err := os.WriteFile(sameContent, want, 0o600); err != nil {
					t.Fatal(err)
				}
				if err := os.Chmod(sameContent, badMode); err != nil {
					t.Fatal(err)
				}
				if err := writeGenerated(sameContent, want, 0o700); err != nil {
					t.Fatalf("umask %04o same content mode %v: %v", mask, badMode, err)
				}
				assertRegularModeAndData(t, sameContent, 0o700, want)
			}

			// 3. Existing file with different content and wrong permissions.
			changed := filepath.Join(dir, "changed")
			if err := os.WriteFile(changed, []byte("old"), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := os.Chmod(changed, 0o644); err != nil {
				t.Fatal(err)
			}
			next := []byte("#!/bin/sh\necho next\n")
			if err := writeGenerated(changed, next, 0o700); err != nil {
				t.Fatalf("umask %04o changed: %v", mask, err)
			}
			assertRegularModeAndData(t, changed, 0o700, next)
		}()
	}
}

func assertRegularModeAndData(t *testing.T, path string, wantMode os.FileMode, wantData []byte) {
	t.Helper()
	info, err := os.Lstat(path)
	if err != nil {
		t.Fatalf("lstat %s: %v", path, err)
	}
	if info.Mode() != wantMode {
		t.Fatalf("%s mode=%v want %v", path, info.Mode(), wantMode)
	}
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	if !bytes.Equal(got, wantData) {
		t.Fatalf("%s content=%q want %q", path, got, wantData)
	}
}

func TestRebindSocketFailureLeavesNoHalfUpdatedState(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name    string
		corrupt func(t *testing.T, a *Assets)
	}{
		{
			name: "coverage_reason_fails_after_runtime_publish",
			corrupt: func(t *testing.T, a *Assets) {
				t.Helper()
				a.prompt = true
				if err := os.Remove(filepath.Join(a.Root, "guard", "shell", a.Pane, "ready")); err != nil && !os.IsNotExist(err) {
					t.Fatal(err)
				}
			},
		},
		{
			name: "shim_write_fails_after_runtime_publish",
			corrupt: func(t *testing.T, a *Assets) {
				t.Helper()
				target := filepath.Join(a.Bin, a.Config.Commands()[0])
				if err := os.Remove(target); err != nil {
					t.Fatal(err)
				}
				if err := os.Mkdir(target, 0o700); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(target, "keep"), []byte("x"), 0o600); err != nil {
					t.Fatal(err)
				}
			},
		},
		{
			name: "shim_write_fails_on_empty_dir_after_runtime_publish",
			corrupt: func(t *testing.T, a *Assets) {
				t.Helper()
				target := filepath.Join(a.Bin, a.Config.Commands()[0])
				if err := os.Remove(target); err != nil {
					t.Fatal(err)
				}
				if err := os.Mkdir(target, 0o700); err != nil {
					t.Fatal(err)
				}
			},
		},
		{
			name: "marker_rename_fails_after_runtime_publish",
			corrupt: func(t *testing.T, a *Assets) {
				t.Helper()
				if err := os.Remove(a.MarkerPath); err != nil {
					t.Fatal(err)
				}
				if err := os.Mkdir(a.MarkerPath, 0o700); err != nil {
					t.Fatal(err)
				}
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			root := t.TempDir()
			oldSock := filepath.Join(root, "old.sock")
			newSock := filepath.Join(root, "new.sock")
			a := NewAssets(root, "p_1", "/usr/bin/true", Config{})
			if _, err := a.Prepare([]string{"HOME=" + root, "PATH=/usr/bin:/bin", "IKESU_PANE_ID=p1", "IKESU_SOCKET_PATH=" + oldSock}, root); err != nil {
				t.Fatal(err)
			}
			if err := a.Sync("codex"); err != nil {
				t.Fatal(err)
			}
			imported := Import(a.Transfer())
			shellDir := filepath.Dir(imported.RuntimePath())
			oldGen, err := os.Readlink(filepath.Join(shellDir, "current"))
			if err != nil {
				t.Fatal(err)
			}
			oldPrefix, err := os.ReadFile(filepath.Join(shellDir, "claude-prefix"))
			if err != nil {
				t.Fatal(err)
			}
			oldShim, err := os.ReadFile(filepath.Join(imported.Bin, imported.Config.Commands()[0]))
			if err != nil {
				t.Fatal(err)
			}

			tc.corrupt(t, imported)

			cp, err := imported.RebindSocketWithCheckpoint(newSock)
			if err == nil || cp != nil {
				t.Fatalf("expected rebind failure and nil checkpoint, got cp=%v err=%v", cp, err)
			}

			gotGen, err := os.Readlink(filepath.Join(shellDir, "current"))
			if err != nil || gotGen != oldGen {
				t.Fatalf("generation changed after failed rebind: got=%q want=%q err=%v", gotGen, oldGen, err)
			}
			actualExe, err := os.Stat(imported.RuntimePath())
			if err != nil {
				t.Fatal(err)
			}
			wantExe, err := os.Stat("/usr/bin/true")
			if err != nil {
				t.Fatal(err)
			}
			if !os.SameFile(actualExe, wantExe) {
				t.Fatalf("runtime executable not restored to /usr/bin/true: actual=%v", actualExe)
			}
			gotPrefix, err := os.ReadFile(filepath.Join(shellDir, "claude-prefix"))
			if err != nil || !bytes.Equal(gotPrefix, oldPrefix) || strings.Contains(string(gotPrefix), newSock) {
				t.Fatalf("claude-prefix not restored: got=%q err=%v", gotPrefix, err)
			}
			if imported.Executable != "/usr/bin/true" || imported.meta.Socket != oldSock || imported.active != "codex" || imported.Issue() != "" {
				t.Fatalf("in-memory state not restored: exe=%q sock=%q active=%q issue=%q", imported.Executable, imported.meta.Socket, imported.active, imported.Issue())
			}
			if tc.name == "coverage_reason_fails_after_runtime_publish" {
				// Shims and marker were removed by sync before rollback; rollback must restore them with mode 0700.
				assertRegularModeAndData(t, filepath.Join(imported.Bin, imported.Config.Commands()[0]), 0o700, oldShim)
				meta, active, err := ReadMarker(Input{Env: map[string]string{
					"IKESU_GUARD_MARKER": imported.MarkerPath,
					"IKESU_PANE_ID":      "p1",
					"IKESU_SOCKET_PATH":  newSock,
				}})
				if err != nil || !active || meta.Socket != oldSock {
					t.Fatalf("marker not restored: meta=%+v active=%v err=%v", meta, active, err)
				}
			}
		})
	}
}

func TestRebindSocketRejectsRelativeSocket(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	oldSock := filepath.Join(root, "old.sock")
	a := NewAssets(root, "p_1", "/usr/bin/true", Config{})
	if _, err := a.Prepare([]string{"HOME=" + root, "PATH=/usr/bin:/bin", "IKESU_PANE_ID=p1", "IKESU_SOCKET_PATH=" + oldSock}, root); err != nil {
		t.Fatal(err)
	}
	if err := a.Sync("codex"); err != nil {
		t.Fatal(err)
	}
	imported := Import(a.Transfer())
	cp, err := imported.RebindSocketWithCheckpoint("relative.sock")
	if err == nil || cp != nil {
		t.Fatalf("relative socket must fail with nil checkpoint, got cp=%v err=%v", cp, err)
	}
	if imported.meta.Socket != oldSock {
		t.Fatalf("socket changed on relative socket error: got=%q want=%q", imported.meta.Socket, oldSock)
	}
	if imported.Issue() == "" {
		t.Fatal("expected coverage issue to be recorded on relative socket")
	}
}
