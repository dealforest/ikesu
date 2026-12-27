package server

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/cli"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/teststate"
)

const watchUpgradeTestExec = "IKESU_WATCH_UPGRADE_TEST_EXEC"

func runWatchUpgradeTestChild() int {
	exe, err := os.Executable()
	if err != nil {
		return 1
	}
	version := filepath.Base(filepath.Dir(exe))
	args := os.Args[1:]
	if len(args) == 1 && args[0] == "--version" {
		fmt.Println("ikesu", version)
		return 0
	}
	opts := cli.Options{Version: version}
	if len(args) >= 2 && args[0] == "--session" {
		opts.Session, opts.Explicit = args[1], true
		args = args[2:]
	}
	return cli.Run(args, opts)
}

type watchedUpgradeLine struct {
	Event    string
	Reason   string
	Machine  struct{ ID string }
	Decision *api.Decision
}

// This uses the real decision API and the production CLI. It seeds the
// server's in-memory late-delivery queue so pending persists deterministically.
func TestDecisionWatchUpgradeWithPendingDelivery(t *testing.T) {
	teststate.Lock(t)
	for _, scenario := range []string{"pending-local", "removed-remote"} {
		t.Run(scenario, func(t *testing.T) {
			home, err := os.MkdirTemp("/tmp", "ikesu-watch-cutover-")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { os.RemoveAll(home) })
			state := filepath.Join(home, "state")
			local := newTestServer(t, "default")
			remote := newTestServer(t, "peer")
			teststate.Setenv(t, "IKESU_STATE_DIR", state)
			answers := new(atomic.Int32)
			serveWatchUpgradeAPI(t, local, state, answers)
			target, origin := local, "local"
			var profile machine.Profile
			if scenario == "removed-remote" {
				serveWatchUpgradeAPI(t, remote, state, answers)
				target = remote
			}
			var created, answered api.DecisionResult
			apiOK(t, target.dir, api.MethodDecisionCreate, api.DecisionCreateParams{
				Kind: "agent_prompt", Title: "Wait for delivery", AllowText: true,
				Options: []api.DecisionOption{{ID: "yes", Label: "Yes", Role: "other"}},
			}, &created)
			id := created.Decision.DecisionID
			target.app.Do(func() {
				// Model a server-side delivery check still in flight.
				target.screenPrompts.late = map[string]*lateCodexQuestion{id: {checking: true}}
			})
			text := "once only"
			apiOK(t, target.dir, api.MethodDecisionAnswer, api.DecisionAnswerParams{
				DecisionID: id, Text: &text, Responder: "fixture",
			}, &answered)
			expectPendingWatchDelivery(t, answered.Decision, id)

			old, newer, entry := installWatchUpgradeTestBinaries(t, home)
			env := append(os.Environ(), "HOME="+home, "IKESU_STATE_DIR="+state,
				"IKESU_SOCKET_PATH=", watchUpgradeTestExec+"=1")
			args := []string{"decision", "watch"}
			catalog := machine.Catalog{Path: filepath.Join(local.dir, "machines.json")}
			if scenario == "removed-remote" {
				profile, err = catalog.AddVerified("isolated-peer", "Peer", "peer")
				if err != nil {
					t.Fatal(err)
				}
				origin = profile.ID
				// Only the hop is replaced. The peer is the real watch command
				// connected to its own Unix API socket and decision store.
				// exec keeps the peer the process that a cancel kills, as a
				// closed SSH connection would; dash does not exec a lone
				// command by itself, so its child would hold the pipe open.
				ssh := "#!/bin/sh\nwhile [ \"$1\" != -- ]; do shift; done\nshift 2\nexec /bin/sh -c \"exec $*\"\n"
				if err := os.WriteFile(filepath.Join(home, "ssh"), []byte(ssh), 0700); err != nil {
					t.Fatal(err)
				}
				env = append(env, "PATH="+home+":"+os.Getenv("PATH"), "IKESU_MACHINE_REMOTE_BINARY="+old)
				args = append(args, "--all-machines")
			}
			read, done := startWatchUpgradeProcess(t, old, env, args)
			line := read("resolved", origin)
			if line.Decision == nil {
				t.Fatal("missing initial delivery", line)
			}
			expectPendingWatchDelivery(t, *line.Decision, id)
			if scenario == "removed-remote" {
				if _, err := catalog.Change(profile.ID, "remove", "", nil); err != nil {
					t.Fatal(err)
				}
				if gone := read("machine_down", origin); gone.Reason != "machine was removed" {
					t.Fatal("unexpected disconnect", gone)
				}
			}
			if err := os.Symlink(newer, entry+".new"); err != nil {
				t.Fatal(err)
			}
			if err := os.Rename(entry+".new", entry); err != nil {
				t.Fatal(err)
			}
			select {
			case err := <-done:
				if err != nil {
					t.Fatal(err)
				}
			case <-time.After(5 * time.Second):
				t.Fatal("old watch did not exit with pending delivery")
			}

			if scenario == "removed-remote" {
				env = append(env, "IKESU_MACHINE_REMOTE_BINARY="+newer)
			}
			successorRead, _ := startWatchUpgradeProcess(t, entry, env, args)
			successorRead("machine_up", "local")
			if scenario == "removed-remote" {
				// Prove removal and restart can coexist, then make the same
				// peer reachable again to observe its still-pending delivery.
				restored, err := catalog.AddVerified("isolated-peer", "Peer", "peer")
				if err != nil {
					t.Fatal(err)
				}
				origin = restored.ID
			}
			line = successorRead("resolved", origin)
			if line.Decision == nil {
				t.Fatal("successor lost delivery", line)
			}
			expectPendingWatchDelivery(t, *line.Decision, id)
			// Observe the delivery changing too, so the test waits for the
			// successor's live stream before checking the request counter.
			target.app.Do(func() {
				target.screenPrompts.late[id].delivery.Status = "delivered"
			})
			updated := successorRead("updated", origin)
			if updated.Decision == nil || updated.Decision.DecisionID != id ||
				updated.Decision.Delivery == nil || updated.Decision.Delivery.Status != "delivered" {
				t.Fatal("successor lost delivery completion", updated)
			}
			if got := answers.Load(); got != 1 {
				t.Fatalf("decision.answer requests = %d, want the original one only", got)
			}
		})
	}
}

func expectPendingWatchDelivery(t *testing.T, decision api.Decision, id string) {
	t.Helper()
	if decision.DecisionID != id || decision.Status != "answered" ||
		decision.Delivery == nil || decision.Delivery.Status != "pending" || decision.Delivery.Text != "さっきの質問『Wait for delivery』への回答：once only" {
		t.Fatalf("missing current pending delivery: id=%s status=%s delivery=%+v", decision.DecisionID, decision.Status, decision.Delivery)
	}
}

type watchUpgradeAPIConn struct {
	*net.UnixConn
	reader io.Reader
}

func (c watchUpgradeAPIConn) Read(p []byte) (int, error) { return c.reader.Read(p) }

func serveWatchUpgradeAPI(t *testing.T, s *Server, state string, answers *atomic.Int32) {
	t.Helper()
	serveWatchUpgradeAPIWith(t, s, state, func(request *api.Request) {
		if request.Method == api.MethodDecisionAnswer {
			answers.Add(1)
		}
	})
}

// serveWatchUpgradeAPIWith passes every request through change before the
// server reads it.
func serveWatchUpgradeAPIWith(t *testing.T, s *Server, state string, change func(*api.Request)) {
	t.Helper()
	s.dir = filepath.Join(state, s.session)
	if err := os.MkdirAll(s.dir, 0700); err != nil {
		t.Fatal(err)
	}
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: api.APISocketPath(s.dir), Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	s.initDecisionHub()
	appDone, acceptDone := make(chan struct{}), make(chan struct{})
	go func() { s.app.Run(); close(appDone) }()
	go func() {
		defer close(acceptDone)
		for {
			conn, err := ln.AcceptUnix()
			if err != nil {
				return
			}
			s.apiWG.Add(1)
			go func() {
				buf := bufio.NewReader(conn)
				line, err := buf.ReadBytes('\n')
				if err != nil {
					conn.Close()
					s.apiWG.Done()
					return
				}
				line = rewriteRequest(line, change)
				s.serveAPI(watchUpgradeAPIConn{conn, io.MultiReader(bytes.NewReader(line), buf)})
			}()
		}
	}()
	t.Cleanup(func() {
		ln.Close()
		<-acceptDone
		s.stopDecisions()
		s.apiWG.Wait()
		s.app.Stop()
		<-appDone
		if s.store != nil {
			_ = s.store.Close()
		}
	})
}

func installWatchUpgradeTestBinaries(t *testing.T, home string) (old, newer, entry string) {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(exe)
	if err != nil {
		t.Fatal(err)
	}
	install := func(version string) string {
		t.Helper()
		path := filepath.Join(home, ".local/lib/ikesu/releases", version, "ikesu")
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, data, 0555); err != nil {
			t.Fatal(err)
		}
		return path
	}
	old, newer = install("0.4.212"), install("0.4.213")
	entry = filepath.Join(home, ".local/bin/ikesu")
	if err := os.MkdirAll(filepath.Dir(entry), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(old, entry); err != nil {
		t.Fatal(err)
	}
	return old, newer, entry
}

func startWatchUpgradeProcess(t *testing.T, binary string, env, args []string) (func(string, string) watchedUpgradeLine, <-chan error) {
	t.Helper()
	cmd := exec.Command(binary, args...)
	cmd.Env = env
	input, output, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stdout, cmd.Stderr = output, os.Stderr
	if err := cmd.Start(); err != nil {
		input.Close()
		output.Close()
		t.Fatal(err)
	}
	output.Close()
	done := make(chan error, 1)
	ended := make(chan struct{})
	go func() { done <- cmd.Wait(); close(ended) }()
	t.Cleanup(func() { input.Close(); _ = cmd.Process.Kill(); <-ended })
	decoder := json.NewDecoder(input)
	return func(wantEvent, wantMachine string) watchedUpgradeLine {
		t.Helper()
		if err := input.SetReadDeadline(time.Now().Add(5 * time.Second)); err != nil {
			t.Fatal(err)
		}
		for {
			var line watchedUpgradeLine
			if err := decoder.Decode(&line); err != nil {
				t.Fatalf("waiting for %s on %s: %v", wantEvent, wantMachine, err)
			}
			if line.Event == wantEvent && line.Machine.ID == wantMachine {
				return line
			}
		}
	}, done
}
