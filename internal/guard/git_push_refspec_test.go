package guard

import (
	"path/filepath"
	"testing"
)

func TestGitPushExplicitNonMainRefspecFromMainCheckoutNotBlockedAsMain(t *testing.T) {
	t.Parallel()
	const remote = "git@github.com:org/app.git"
	_, i, bin := ownerFixture(t, remote)
	// Make the fixture's git stub report HEAD -> main, matching a post-merge checkout.
	gitStub := `#!/bin/sh
case "$*" in
*"symbolic-ref"*) echo main;;
*"remote get-url --push --all origin"*) echo "` + remote + `";;
*) exit 1;;
esac
`
	if err := WriteExecutableForTest(filepath.Join(bin, "git"), []byte(gitStub), 0o755); err != nil {
		t.Fatal(err)
	}

	cases := []struct {
		line         string
		wantDecision string
		wantRule     string
	}{
		// Deleting a feature branch while standing on main must NOT be misclassified as pushing to main.
		{"git push origin --delete feat/replace-aeonik-font", "allow", ""},
		{"git push origin -d feat/replace-aeonik-font", "allow", ""},
		{"git push origin :feat/replace-aeonik-font", "allow", ""},
		// Pushing an explicit non-main branch or tag while standing on main is also not a push to main.
		{"git push origin feat/other", "allow", ""},
		{"git push origin HEAD:feat/other", "allow", ""},
		{"git push origin v0.4.239", "allow", ""},
		// Pushing to or deleting main/master (explicit or implicit) MUST still be blocked.
		{"git push", "block", "git-main"},
		{"git push origin", "block", "git-main"},
		{"git push origin HEAD", "block", "git-main"},
		{"git push origin main", "block", "git-main"},
		{"git push origin feat/other:main", "block", "git-main"},
		{"git push origin --delete main", "block", "git-main"},
		{"git push origin --delete HEAD", "block", "git-main"},
		{"git push origin :main", "block", "git-main"},
		{"git push origin --all", "block", "git-main"},
	}
	for _, tc := range cases {
		_, v, _ := lineVerdict(Config{}, i, tc.line)
		if v.Decision != tc.wantDecision || (tc.wantRule != "" && v.Rule != tc.wantRule) {
			t.Fatalf("%q: got (%s, %s, %q), want decision=%s rule=%s", tc.line, v.Decision, v.Rule, v.Reason, tc.wantDecision, tc.wantRule)
		}
	}
}
