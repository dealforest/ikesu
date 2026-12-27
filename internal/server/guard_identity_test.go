package server

import (
	"errors"
	"maps"
	"strings"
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

func TestAncestryToBridge(t *testing.T) {
	t.Parallel()
	const before, supervisor, bridge, child, grand, stranger = 40, 50, 60, 70, 80, 90
	bridges := map[int]guardBridgeProcess{
		bridge: {Kind: "android", Start: "3", Binary: "/bin/ikesu"},
	}
	type table struct {
		moves  int            // gets parent=1 after first look
		start  map[int]string // overrides start time
		parent map[int]int    // overrides parent
		blind  int            // returns ESRCH
		swaps  int            // changes start time after first look
	}
	look := func(c table) func(int) (int, string, error) {
		parent := map[int]int{before: 1, supervisor: before, bridge: supervisor, child: bridge, grand: child, stranger: 1}
		start := map[int]string{before: "1", supervisor: "2", bridge: "3", child: "4", grand: "5", stranger: "6"}
		maps.Copy(parent, c.parent)
		maps.Copy(start, c.start)
		return func(pid int) (int, string, error) {
			if pid == c.blind {
				return 0, "", syscall.ESRCH
			}
			is, was := parent[pid], start[pid]
			if pid == c.swaps {
				start[pid] = "99"
			}
			if pid == c.moves {
				parent[pid] = 1
			}
			return is, was, nil
		}
	}

	// Succeeds when processes above the bridge (or the bridge's own parent link)
	// change or exit right after a handoff, for both the bridge itself and its descendants.
	for _, tc := range []struct {
		name      string
		peer      int
		peerStart string
		table     table
	}{
		{"bridge itself while supervisor reparents", bridge, "3", table{moves: supervisor}},
		{"bridge itself while bridge reparents", bridge, "3", table{moves: bridge}},
		{"bridge itself while old server is gone", bridge, "3", table{blind: before}},
		{"bridge itself while supervisor is gone", bridge, "", table{blind: supervisor}},
		{"bridge child while supervisor reparents", child, "4", table{moves: supervisor}},
		{"bridge child while bridge reparents", child, "4", table{moves: bridge}},
		{"bridge child while old server is gone", child, "4", table{blind: before}},
		{"bridge grandchild while old server is gone", grand, "5", table{blind: before}},
	} {
		t.Run("ok/"+tc.name, func(t *testing.T) {
			got, pid, err := ancestryToBridge(tc.peer, tc.peerStart, bridges, look(tc.table))
			if err != nil || pid != bridge || got.Kind != "android" {
				t.Fatalf("got (%+v, %d, %v), want android pid %d", got, pid, err, bridge)
			}
		})
	}

	// Verify the old whole-chain walk indeed fails under the same handoff reparenting.
	if chain, err := readAncestry(bridge, processIdentity{}, look(table{moves: supervisor})); err == nil {
		t.Fatalf("readAncestry unexpectedly accepted changing supervisor: %+v", chain)
	}

	// Fail-closed cases: anything at or below the bridge changing, unreadable,
	// out of generation order, cyclic, mismatched peerStart, or outside the registered bridge set.
	for _, tc := range []struct {
		name      string
		peer      int
		peerStart string
		bridges   map[int]guardBridgeProcess
		table     table
		wantSub   string
		wantErr   error
	}{
		{"bridge swapped on second look", bridge, "3", bridges, table{swaps: bridge}, "", nil},
		{"bridge unreadable", bridge, "3", bridges, table{blind: bridge}, "", nil},
		{"bridge start mismatch", bridge, "", bridges, table{start: map[int]string{bridge: "9"}}, "", nil},
		{"bridge peerStart mismatch after pid reuse", bridge, "2", bridges, table{}, "", errNotPeer},
		{"child peerStart mismatch after pid reuse", child, "2", bridges, table{}, "", errNotPeer},
		{"bridge empty registered start", bridge, "", map[int]guardBridgeProcess{bridge: {Kind: "android", Start: ""}}, table{}, "", nil},
		{"child reparents during check", child, "4", bridges, table{moves: child}, "", nil},
		{"child swapped during check", child, "4", bridges, table{swaps: child}, "", nil},
		{"child unreadable", child, "4", bridges, table{blind: child}, "", nil},
		{"grandchild parent reparents", grand, "5", bridges, table{moves: child}, "", nil},
		{"generation order inverted", child, "4", bridges, table{start: map[int]string{bridge: "5", child: "4"}}, "generation order", nil},
		{"cyclic ancestry", child, "4", bridges, table{parent: map[int]int{child: grand, grand: child}, start: map[int]string{child: "4", grand: "4"}}, "cyclic", nil},
		{"process above bridge", supervisor, "2", bridges, table{}, "", errNotUnder},
		{"unrelated process", stranger, "6", bridges, table{}, "", errNotUnder},
		{"empty bridge map", bridge, "3", nil, table{}, "", errNotUnder},
		{"invalid peer pid", 1, "", bridges, table{}, "", errNotUnder},
	} {
		t.Run("fail/"+tc.name, func(t *testing.T) {
			got, pid, err := ancestryToBridge(tc.peer, tc.peerStart, tc.bridges, look(tc.table))
			if err == nil {
				t.Fatalf("expected failure, got (%+v, %d)", got, pid)
			}
			if tc.wantSub != "" && !strings.Contains(err.Error(), tc.wantSub) {
				t.Fatalf("err = %q, want substring %q", err.Error(), tc.wantSub)
			}
			if tc.wantErr != nil && !errors.Is(err, tc.wantErr) {
				t.Fatalf("err = %v, want %v", err, tc.wantErr)
			}
		})
	}
}
