package client

import (
	"maps"
	"os"
	"path/filepath"
	"testing"
)

func TestBrowserPlaybackFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "playing")
	if got := browserPlayback(path); len(got) != 0 {
		t.Fatal(got)
	}
	for data, want := range map[string]map[int]bool{
		`["s12","s5","s5","s0","s9::t2","s-1","other"]`: {12: true, 5: true},
		`[]`: nil, `invalid`: nil,
	} {
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		if got := browserPlayback(path); !maps.Equal(got, want) {
			t.Fatalf("%s: got %v, want %v", data, got, want)
		}
	}
}

func TestBrowserOpenFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "ikesu-browser-open-window")
	if spaces, tabs := browserOpen(path); len(spaces)+len(tabs) != 0 {
		t.Fatal(spaces, tabs)
	}
	for _, tc := range []struct {
		data   string
		spaces map[int]bool
		tabs   map[string]bool
	}{
		{`{"scope":"space","workspaces":["s2","s2","s0","s01","w1","s3::t4"],"tabs":["s2:t1"]}`, map[int]bool{2: true}, nil},
		{`{"scope":"tab","workspaces":["s1","s2"],"tabs":["s1:t5","s1:t6","s1:t6","w2:t3","s3:4","s2:t0"]}`, map[int]bool{1: true}, map[string]bool{"s1:t5": true, "s1:t6": true}},
		{`{"scope":"other","workspaces":["s1"]}`, nil, nil},
		{`{"scope":"tab","tabs":[]}`, nil, nil},
		{"invalid", nil, nil},
	} {
		if err := os.WriteFile(path, []byte(tc.data), 0600); err != nil {
			t.Fatal(err)
		}
		if spaces, tabs := browserOpen(path); !maps.Equal(spaces, tc.spaces) || !maps.Equal(tabs, tc.tabs) {
			t.Fatalf("%s: spaces=%v tabs=%v", tc.data, spaces, tabs)
		}
	}
}
