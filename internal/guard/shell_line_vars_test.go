package guard

import (
	"strings"
	"testing"
)

// A plain assignment earlier in the line is expanded in later commands,
// like the shell does, so "R=/repo; git -C $R push" is judged on /repo.
// Anything that could set the variable another way keeps it unresolved.
func TestLineAssignmentsExpandInLaterCommands(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	i := Input{Cwd: root, LaunchCwd: root, Env: map[string]string{"HOME": root, "PATH": "/usr/bin:/bin"}}
	gitArgs := func(line string) ([]string, bool) {
		t.Helper()
		commands, _ := lineCommands(i, line)
		for _, c := range commands {
			if c.Command == "git" && len(c.Args) > 2 && c.Args[0] == "-C" {
				return c.Args, c.Unresolved
			}
		}
		t.Fatalf("no git -C command in %q", line)
		return nil, false
	}
	for _, line := range []string{
		"R='/repo'; git -C $R push origin x:y",
		"R=/repo; git -C $R push origin x:y",
		"R=/repo && git -C $R push origin x:y",
		"R=/repo; git -C $R fetch -q origin; AI_GUARD_REQUEST_REASON='why' git -C $R push origin x:y 2>&1 | tail -1",
	} {
		args, unresolved := gitArgs(line)
		if args[1] != "/repo" || unresolved {
			t.Errorf("%q: args=%v unresolved=%v", line, args, unresolved)
		}
	}
	for _, line := range []string{
		"git -C $R push origin x:y; R=/repo",                         // used before it is set
		"false || R=/repo; git -C $R push origin x:y",                // set only when false fails
		"R=/repo | cat; git -C $R push origin x:y",                   // a pipeline runs it in a subshell
		"(R=/repo); git -C $R push origin x:y",                       // subshell
		"R=/repo; for R in /other; do :; done; git -C $R push",       // the loop sets it again
		"R=/repo; read R; git -C $R push origin x:y",                 // read sets it again
		"R=/repo; eval \"$X\"; git -C $R push origin x:y",            // eval may set anything
		"R=/repo; f() { R=/x; }; f; git -C $R push origin x:y",       // a function may set it
		"R=$(pwd); git -C $R push origin x:y",                        // not a literal value
		"R=/repo; : \"${R:=/x}\"; git -C $R push origin x:y",         // ${R:=} may set it
		"R=/a; git -C $R status; R=/repo; git -C $R push origin x:y", // set twice
		"R='/re po'; git -C $R push origin x:y",                      // would split into two words
		"R='/repo/*'; git -C $R push origin x:y",                     // file-name expansion
		"HOME=/repo; git -C $HOME push origin x:y",                   // the shell already has HOME
		"R=/a; R=/b; git -C ${R:-/repo} push origin x:y",             // a default does not make it known
		"IFS=/; R=/repo; git -C $R push origin x:y",                  // IFS changed in the line
	} {
		args, unresolved := gitArgs(line)
		if !unresolved && !strings.Contains(args[1], "$") {
			t.Errorf("%q: resolved to %v", line, args)
		}
	}
}
