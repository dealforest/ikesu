package server

import (
	"errors"
	"maps"
	"syscall"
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
func TestAncestryUnderTheServer(t *testing.T) {
	t.Parallel()
	const before, server, ensure, run, stranger, late = 40, 50, 60, 70, 80, 90
	top := processIdentity{pid: server, start: "2"}
	type table struct {
		moves int            // gets another parent once it was looked at
		start map[int]string // instead of the usual
		blind int            // cannot be read
		swaps int            // is another process once it was looked at
	}
	look := func(c table) func(int) (int, string, error) {
		parent := map[int]int{before: 1, server: before, ensure: server, run: ensure, stranger: 1, late: 30, 30: 1}
		start := map[int]string{before: "1", server: "2", ensure: "3", run: "4", stranger: "5", late: "6", 30: "1"}
		maps.Copy(start, c.start)
		return func(pid int) (int, string, error) {
			if pid == c.blind {
				return 0, "", syscall.ESRCH
			}
			is, was := parent[pid], start[pid]
			if pid == c.swaps {
				start[pid] = "7"
			}
			if pid == c.moves {
				parent[pid] = 1
			}
			return is, was, nil
		}
	}
	chain, err := ancestryUnder(processIdentity{pid: run, start: "4"}, top, look(table{moves: server}))
	if err != nil || len(chain) != 2 || chain[0].pid != run || chain[1].pid != ensure {
		t.Fatalf("got %+v, %v", chain, err)
	}
	for _, tc := range []struct {
		name  string
		peer  int
		top   processIdentity
		table table
		final bool
	}{
		{"the ensure gets another parent", run, top, table{moves: ensure}, false},
		{"the ensure is another process at the second look", run, top, table{swaps: ensure}, false},
		{"the server is another process at the second look", run, top, table{swaps: server}, false},
		{"the ensure cannot be read", run, top, table{blind: ensure}, false},
		{"the server cannot be read", run, top, table{blind: server}, false},
		{"the peer cannot be read", run, top, table{blind: run}, false},
		{"another process has the server's pid", run, top, table{start: map[int]string{server: "1"}}, true},
		{"a process of pid 1", stranger, top, table{}, true},
		{"a process of another program", late, top, table{}, true},
		{"the server before this one", before, top, table{}, true},
		{"the server itself", server, top, table{}, false},
		{"the server does not know itself", run, processIdentity{pid: server}, table{}, false},
	} {
		chain, err := ancestryUnder(processIdentity{pid: tc.peer, start: map[int]string{before: "1", server: "2", run: "4", stranger: "5", late: "6"}[tc.peer]}, tc.top, look(tc.table))
		if err == nil || errors.Is(err, errNotUnder) != tc.final {
			t.Errorf("%s: got %+v, %v", tc.name, chain, err)
		}
	}
	for _, start := range []string{"", "3", "5"} {
		if chain, err := ancestryUnder(processIdentity{pid: run, start: start}, top, look(table{})); !errors.Is(err, errNotPeer) {
			t.Errorf("a process that started at %q was taken for the peer: %+v, %v", start, chain, err)
		}
	}
	if chain, err := readAncestry(run, processIdentity{}, look(table{moves: server})); err == nil {
		t.Errorf("a whole ancestry that changed was accepted: %+v", chain)
	}
}
