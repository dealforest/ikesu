package server

import (
	"testing"
)

func TestGuardProcessStartOrder(t *testing.T) {
	for _, tc := range []struct {
		parent, child string
		want          bool
	}{
		{"100:200", "100:201", true}, {"100:200", "101:0", true},
		{"101:0", "100:999999", false}, {"12", "13", true},
		{"13", "12", false}, {"broken", "12", false}, {"12", "broken", false},
	} {
		if got := guardStartBefore(tc.parent, tc.child); got != tc.want {
			t.Errorf("parent %q child %q: got %v want %v", tc.parent, tc.child, got, tc.want)
		}
	}
}

// Right after a handoff the server is still the child of the one before it,
// which ends at any moment.
func TestAncestryDoesNotDependOnWhatIsAboveTheServer(t *testing.T) {
	t.Parallel()
	const before, server, ensure, run = 40, 50, 60, 70
	start := map[int]string{before: "1", server: "2", ensure: "3", run: "4"}
	// changing is the process that gets another parent once it was looked at.
	table := func(changing int) func(int) (int, string, error) {
		parent := map[int]int{before: 1, server: before, ensure: server, run: ensure}
		return func(pid int) (int, string, error) {
			is := parent[pid]
			if pid == changing {
				parent[pid] = 1
			}
			return is, start[pid], nil
		}
	}
	chain, err := ancestryWithin(run, server, table(server))
	if err != nil || len(chain) != 2 || chain[0].pid != run || chain[1].pid != ensure {
		t.Fatalf("got %+v, %v", chain, err)
	}
	if chain, err := ancestryWithin(run, server, table(ensure)); err == nil {
		t.Fatalf("a changed ensure was accepted: %+v", chain)
	}
	if chain, err := ancestryWithin(run, 0, table(server)); err == nil {
		t.Fatalf("a whole ancestry that changed was accepted: %+v", chain)
	}
}
