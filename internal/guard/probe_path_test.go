package guard

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestTrustedProbePathAppendsHomebrewOnlyForSystemPath(t *testing.T) {
	t.Parallel()
	guiPath := "/usr/bin:/bin:/usr/sbin:/sbin:/Applications/Ikesu.app/Contents/MacOS"
	got := trustedProbePath(guiPath)
	parts := filepath.SplitList(got)
	for _, want := range []string{"/usr/bin", "/opt/homebrew/bin", "/usr/local/bin", "/home/linuxbrew/.linuxbrew/bin"} {
		found := false
		for _, p := range parts {
			if p == want {
				found = true
				break
			}
		}
		if !found {
			t.Fatalf("expected %s in trustedProbePath(%q), got %q", want, guiPath, got)
		}
	}
	// Existing order is preserved (standard dirs are appended, never prepended).
	if !strings.HasPrefix(got, guiPath+":") {
		t.Fatalf("expected original prefix preserved, got %q", got)
	}

	// Already-present Homebrew dir is not duplicated.
	withBrew := "/opt/homebrew/bin:/usr/bin:/bin"
	gotBrew := trustedProbePath(withBrew)
	count := 0
	for _, p := range filepath.SplitList(gotBrew) {
		if p == "/opt/homebrew/bin" {
			count++
		}
	}
	if count != 1 {
		t.Fatalf("expected /opt/homebrew/bin once, got %d in %q", count, gotBrew)
	}

	// Isolated test PATH without /usr/bin is untouched.
	isolated := t.TempDir()
	if gotIso := trustedProbePath(isolated); gotIso != isolated {
		t.Fatalf("isolated path should stay unchanged: got %q want %q", gotIso, isolated)
	}
}
