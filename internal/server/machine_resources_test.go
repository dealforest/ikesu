package server

import (
	"bufio"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"testing/synctest"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/machinestat"
	"github.com/kazuph/ikesu/internal/sidebarplugin"
	"github.com/kazuph/ikesu/internal/teststate"
)

const resourcesTestConfig = "onboarding=false\n[session]\nresume_agents_on_restore=false\n"

// startResourcesServer runs a server whose machine has the given script, if any.
func startResourcesServer(t *testing.T, script string) (dir, cfg string) {
	t.Helper()
	cfg = filepath.Join(t.TempDir(), "config.toml")
	if err := os.WriteFile(cfg, []byte(resourcesTestConfig), 0o600); err != nil {
		t.Fatal(err)
	}
	if script != "" {
		scripts := sidebarplugin.MachineDir(cfg)
		if err := os.MkdirAll(scripts, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(scripts, "queue.30s.sh"), []byte(script), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	teststate.Setenv(t, config.EnvVar, cfg)
	dir, done := startTestServer(t)
	t.Cleanup(func() { stopServer(t, dir, done) })
	return dir, cfg
}

// attachResources connects a display; one that draws the rows asks for them.
func attachResources(t *testing.T, dir string, draws bool) *testConn {
	t.Helper()
	c := dialClient(t, dir)
	t.Cleanup(func() { c.conn.Close() })
	c.send(t, clientMsg{Type: "hello", Peer: endpoint.Current(), Cols: 120, Rows: 30})
	if draws {
		c.send(t, clientMsg{Type: endpoint.MachineResources, WantResources: &draws})
	}
	return c
}

// nextResources reads until a measurement that is ready.
func nextResources(t *testing.T, c *testConn, what string, ready func(machinestat.Report) bool) {
	t.Helper()
	found := false
	c.readUntil(t, 10*time.Second, func(m clientMsg) bool {
		found = m.Type == endpoint.MachineResources && m.MachineResources != nil && ready(*m.MachineResources)
		return found
	})
	if !found {
		t.Fatalf("no message with %s", what)
	}
}

// A display that draws the rows gets this machine's numbers, one that does
// not gets none, and the config turns them off.
func TestMachineResourcesReachDisplays(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	dir, cfg := startResourcesServer(t, "")
	modern := attachResources(t, dir, true)
	nextResources(t, modern, "the numbers", func(r machinestat.Report) bool {
		return r.Load != nil && r.CPU != nil && r.Memory != nil && r.Disk != nil && !r.Off && len(r.Script) == 0
	})

	// A display that asked would now be sent the last measurement at once.
	single := attachResources(t, dir, false)
	single.send(t, clientMsg{Type: "oyagoi_check"})
	single.readUntil(t, 5*time.Second, func(m clientMsg) bool {
		if m.Type == endpoint.MachineResources {
			t.Fatal("a display that does not draw the numbers got them")
		}
		return m.Type == "oyagoi_check_result"
	})

	if err := os.WriteFile(cfg, []byte(resourcesTestConfig+"[ui]\nmachine_resources=false\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	apiOK(t, dir, api.MethodServerReloadConfig, api.EmptyParams{}, nil)
	off := func(r machinestat.Report) bool { return r.Off }
	nextResources(t, modern, "off", off)
	nextResources(t, attachResources(t, dir, true), "off for a later display", off)
}

// The machine's own script replaces the numbers from the first message on.
func TestMachineScriptReplacesResources(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	dir, _ := startResourcesServer(t, "#!/bin/sh\necho 'queue 3'\n")
	c := attachResources(t, dir, true)
	nextResources(t, c, "the script's line", func(r machinestat.Report) bool {
		if r.CPU != nil {
			t.Fatal("the numbers came before the script's line")
		}
		return slices.Equal(r.Script, []string{"queue 3"})
	})
}

func TestScriptReport(t *testing.T) {
	ran := sidebarplugin.Item{Name: "queue", Ran: true, Lines: []string{"a", "b"}}
	failed := sidebarplugin.Item{Name: "power", Ran: true, Lines: []string{"old"}, Err: "exit status 1"}
	for _, tc := range []struct {
		name  string
		items []sidebarplugin.Item
		want  []string
		off   bool
		ready bool
	}{
		{"waits for the first run", []sidebarplugin.Item{ran, {Name: "slow"}}, nil, false, false},
		{"joins the scripts", []sidebarplugin.Item{ran, ran}, []string{"a", "b", "a", "b"}, false, true},
		{"keeps four lines", []sidebarplugin.Item{ran, ran, ran}, []string{"a", "b", "a", "b"}, false, true},
		{"shows the failure, not the old line", []sidebarplugin.Item{failed}, []string{"power: exit status 1"}, false, true},
		{"no output hides the row", []sidebarplugin.Item{{Name: "quiet", Ran: true}}, nil, true, true},
	} {
		got, ready := scriptReport(tc.items)
		if ready != tc.ready || got.Off != tc.off || !slices.Equal(got.Script, tc.want) {
			t.Errorf("%s: got %+v, %v", tc.name, got, ready)
		}
	}
}

// Nothing is measured without a display, and turning the numbers off is the
// last message a display gets.
func TestResourceStateFollowsDisplays(t *testing.T) {
	r := resourceState{wake: make(chan struct{}, 1)}
	if wanted, _ := r.state(); wanted {
		t.Fatal("measures without a display")
	}
	c := &clientConn{}
	r.clients = map[*clientConn]bool{c: true}
	r.last, r.lastAt = &machinestat.Report{}, time.Now()
	if wanted, measured := r.state(); !wanted || !measured {
		t.Fatalf("with a display: wanted %v, measured %v", wanted, measured)
	}
	r.unsubscribe(c)
	if wanted, measured := r.state(); wanted || measured {
		t.Fatalf("after the display left: wanted %v, measured %v", wanted, measured)
	}
	r.configure(false)
	r.publish(machinestat.Report{})
	if _, measured := r.state(); measured {
		t.Fatal("a measurement that was under way is kept after they were turned off")
	}
}

// A script folder that does not answer is asked by one goroutine only, never
// lets the machine's numbers take the place of its scripts, and is used as
// soon as it answers again.
func TestScriptFolderThatHangs(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		dir := t.TempDir()
		p := newResourceProbes(filepath.Join(dir, "config.toml"))
		release := make(chan struct{})
		if _, ok := p.scan.Get(t.Context(), time.Second, func() []sidebarplugin.Item { <-release; return nil }); ok {
			t.Fatal("the hanging search answered")
		}
		for range 3 {
			if r, ready := p.measure(t.Context(), true); !ready || r.CPU != nil || r.Script != nil {
				t.Fatalf("while the folder hangs: %+v, %v; want unknown values", r, ready)
			}
		}
		close(release)
		synctest.Wait()
		if r, ready := p.measure(t.Context(), false); !ready || r.Memory == nil {
			t.Fatalf("after it answered without scripts: %+v, %v; want the numbers", r, ready)
		}
	})
}

// After a pause, a script that is due again is not shown with its old line.
func TestOldScriptOutputIsNotShownFirst(t *testing.T) {
	cfg := filepath.Join(t.TempDir(), "config.toml")
	scripts := sidebarplugin.MachineDir(cfg)
	if err := os.MkdirAll(scripts, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(scripts, "queue.10s.sh"), []byte("#!/bin/sh\necho 'queue 3'\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	p := newResourceProbes(cfg)
	if _, ready := p.measure(t.Context(), true); ready {
		t.Fatal("a script that has not run yet is shown")
	}
	for deadline := time.Now().Add(10 * time.Second); ; {
		if r, ready := p.measure(t.Context(), false); ready && slices.Equal(r.Script, []string{"queue 3"}) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the script's line did not come")
		}
		<-p.changed
	}
	if r, ready := p.measure(t.Context(), true); !ready || len(r.Script) != 1 {
		t.Fatalf("a line within its interval: %+v, %v; want it at once", r, ready)
	}
}

// A display that connects later learns how old the measurement is.
func TestResentMeasurementKeepsItsAge(t *testing.T) {
	r := resourceState{wake: make(chan struct{}, 1), last: &machinestat.Report{}, lastAt: time.Now().Add(-12 * time.Second)}
	server, client := net.Pipe()
	defer client.Close()
	c := &clientConn{conn: server}
	defer c.close()
	r.subscribe(c)
	line, err := bufio.NewReader(client).ReadBytes('\n')
	if err != nil {
		t.Fatal(err)
	}
	var m clientMsg
	if err := json.Unmarshal(line, &m); err != nil {
		t.Fatal(err)
	}
	if m.MachineResources == nil || m.MachineResources.Age < 12*time.Second || m.MachineResources.Age > 20*time.Second {
		t.Fatalf("sent %+v, want an age of about 12s", m.MachineResources)
	}
}
