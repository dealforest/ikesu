package guard

import (
	"os"
	"path/filepath"
	"testing"
)

func TestBlackholeRemovalAutoAllowedOnlyStrictlyInsideBlackhole(t *testing.T) {
	t.Parallel()
	// Use a realistic non-tmp HOME so /tmp and /var/folders temp-removal rules do not mask assertions.
	home := "/Users/blackhole-guard-test"
	bh := filepath.Join(home, ".claude", "blackhole")
	item1 := filepath.Join(bh, "00000000-0000-4000-8000-000000000004")
	item2 := filepath.Join(bh, "00000000-0000-4000-8000-000000000005")
	other := filepath.Join(home, ".claude", "projects", "keep")
	env := map[string]string{"HOME": home}
	cwd := filepath.Join(home, "work")

	judge := func(cmd string, args ...string) Verdict {
		return commandRules(Config{}, Input{Cwd: cwd, LaunchCwd: cwd, Env: env}, cmd, args)
	}

	// Multiple children under ~/.claude/blackhole/ with -- separator: allowed.
	if v := judge("rm", "-rf", "--", item1, item2); v.Decision != "allow" {
		t.Fatalf("blackhole children should be allowed, got %+v", v)
	}

	// Deleting ~/.claude/blackhole itself: must still ask.
	if v := judge("rm", "-rf", bh); v.Decision != "ask" || v.Rule != "rm-paths" {
		t.Fatalf("blackhole root itself must ask, got %+v", v)
	}

	// Path traversal out of blackhole: must still ask.
	if v := judge("rm", "-rf", bh+"/../projects/keep"); v.Decision != "ask" || v.Rule != "rm-paths" {
		t.Fatalf("traversal out of blackhole must ask, got %+v", v)
	}

	// Sibling ~/.claude/projects: must still ask.
	if v := judge("rm", "-rf", other); v.Decision != "ask" || v.Rule != "rm-paths" {
		t.Fatalf("non-blackhole ~/.claude path must ask, got %+v", v)
	}
}

func TestBlackholeChildRejectsSymlinkEscape(t *testing.T) {
	t.Parallel()
	home := t.TempDir()
	bh := filepath.Join(home, ".claude", "blackhole")
	inside := filepath.Join(bh, "entry1")
	outside := filepath.Join(home, "outside-secret")
	for _, d := range []string{inside, outside} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	escapeLink := filepath.Join(bh, "escape")
	if err := os.Symlink(outside, escapeLink); err != nil {
		t.Fatal(err)
	}

	if !isClaudeBlackholeChild(home, inside) {
		t.Fatal("real child inside blackhole should return true")
	}
	if isClaudeBlackholeChild(home, bh) {
		t.Fatal("blackhole directory itself should return false")
	}
	if isClaudeBlackholeChild(home, escapeLink) {
		t.Fatal("symlink escaping blackhole should return false")
	}
}
