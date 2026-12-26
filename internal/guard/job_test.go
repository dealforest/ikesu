package guard

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// BUG-1（2026-12-14）: job の argv は、ペインで打った行と同じ規則で判定する（入れ子の sh -c も）。
func TestJobVerdictJudgesArgvLikeAPaneLine(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	for _, tc := range []struct {
		argv []string
		want string
	}{
		{[]string{"git", "push", "-f", "origin", "main"}, "block"},
		{[]string{"/bin/sh", "-c", "git push --force origin main"}, "block"},
		{[]string{"ikesu", "decision", "answer", "d1", "approve"}, "ask"},
		{[]string{"/bin/sh", "-c", "ikesu decision answer d1 approve"}, "ask"},
		{[]string{"npm", "publish", "--env", "dev"}, "ask"},
		{[]string{"/bin/echo", "ok"}, "allow"},
		{nil, "ask"},
	} {
		if v := JobVerdict(Config{}, dir, tc.argv); v.Decision != tc.want {
			t.Errorf("%q: %+v, want %s", tc.argv, v, tc.want)
		}
	}
}

func TestJobEnvPutsThePaneShimFirst(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	marker := filepath.Join(root, "guard", "agent-panes", "p_3.json")
	enforce := Config{Mode: "enforce"}
	env := JobEnv([]string{"PATH=/usr/bin:/bin", "HOME=/x"}, root, marker, Marker{Pane: "p3", Cwd: root, Socket: "/s.sock", Policy: &enforce})
	m := EnvMap(env)
	bin := filepath.Join(root, "guard", "bin", "p_3")
	if m["IKESU_PANE_ID"] != "p3" || m["IKESU_GUARD_MARKER"] != marker || m["IKESU_GUARD_BIN"] != bin ||
		m["PATH"] != bin+string(os.PathListSeparator)+"/usr/bin:/bin" || m["IKESU_GUARD_ENFORCING"] != "1" ||
		!strings.HasSuffix(m["IKESU_GUARD_EXECUTABLE"], filepath.Join("guard", "shell", "p_3", "ikesu")) || m["HOME"] != "/x" {
		t.Fatalf("job env: %v", m)
	}
}
