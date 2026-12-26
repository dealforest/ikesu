package cli_test

import (
	"encoding/json"
	"fmt"
	"github.com/kazuph/ikesu/internal/teststate"
	"net"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/machine"
)

// The live watch exercises each transition across the production two-second catalog ticks.
func TestDecisionWatchAllMachinesFollowsCatalogOverSSH(t *testing.T) {
	sshd, err := exec.LookPath("sshd")
	if err != nil {
		t.Skip("OpenSSH server is required")
	}
	ssh, err := exec.LookPath("ssh")
	if err != nil {
		t.Fatal(err)
	}
	account, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	dir, err := os.MkdirTemp("/tmp", "ikesu-watch-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	write := func(name, text string, mode os.FileMode) string {
		t.Helper()
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(text), mode); err != nil {
			t.Fatal(err)
		}
		return path
	}
	for _, name := range []string{"host", "client"} {
		if log, err := exec.Command("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", filepath.Join(dir, name)).CombinedOutput(); err != nil {
			t.Fatalf("ssh-keygen: %v: %s", err, log)
		}
	}
	bound, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := bound.Addr().String()
	port := teststate.RequireType[*net.TCPAddr](t, bound.Addr()).Port
	bound.Close()
	hostKey, err := os.ReadFile(filepath.Join(dir, "host.pub"))
	if err != nil {
		t.Fatal(err)
	}
	knownHosts := write("known_hosts", fmt.Sprintf("[127.0.0.1]:%d %s", port, hostKey), 0600)
	sshdConfig := write("sshd.conf", fmt.Sprintf(
		"ListenAddress 127.0.0.1\nPort %d\nHostKey %s/host\nAuthorizedKeysFile %s/client.pub\nPidFile %s/sshd.pid\nStrictModes no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n", port, dir, dir, dir), 0600)
	daemon := exec.Command(sshd, "-D", "-e", "-f", sshdConfig)
	daemonLog, err := os.Create(filepath.Join(dir, "sshd.log"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { daemonLog.Close() })
	daemon.Stderr = daemonLog
	if err := daemon.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = daemon.Process.Signal(os.Interrupt); _ = daemon.Wait() })
	if !waitDecisionTestSocket("tcp4", addr) {
		log, _ := os.ReadFile(daemonLog.Name())
		t.Fatalf("isolated SSH server did not start: %s", log)
	}

	// Retain real OpenSSH authentication and host verification using isolated facts.
	write("ssh", "#!/bin/sh\nexec "+machine.Command([]string{
		ssh, "-F", "/dev/null", "-o", "StrictHostKeyChecking=yes",
		"-o", "UserKnownHostsFile=" + knownHosts, "-o", "IdentitiesOnly=yes",
		"-i", filepath.Join(dir, "client"), "-p", fmt.Sprint(port),
	})+" \"$@\"\n", 0700)
	config := write("config.toml", "onboarding=false\n[ui.sound]\nenabled=false\n", 0600)
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	stateEnv := []string{"IKESU_STATE_DIR=" + dir, "IKESU_CONFIG=" + config, "SHELL=/bin/sh"}
	remoteArgs := append([]string{"env"}, stateEnv...)
	remoteArgs = append(remoteArgs, self, "--snapshot-cli-test-child")
	remoteBin := write("remote", "#!/bin/sh\nexec "+machine.Command(remoteArgs)+" \"$@\"\n", 0700)
	const session = "watch"
	startDecisionServer := func(session string) string {
		t.Helper()
		socket := api.APISocketPath(filepath.Join(dir, session))
		server := exec.Command(self, "--snapshot-cli-test-child", "server", session)
		server.Dir = dir
		server.Env = append(apiEnvWithoutIKESU(), stateEnv...)
		serverLog, err := os.Create(filepath.Join(dir, session+".log"))
		if err != nil {
			t.Fatal(err)
		}
		server.Stderr = serverLog
		err = server.Start()
		serverLog.Close()
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			if conn, err := net.DialTimeout("unix", socket, time.Second); err == nil {
				_, _ = snapshotRPC(conn, api.MethodServerStop, api.EmptyParams{})
			} else {
				_ = server.Process.Kill()
			}
			if err := server.Wait(); err != nil {
				t.Errorf("server %s stopped: %v", session, err)
			}
			if t.Failed() {
				// The server's own words are the only record of why it stopped.
				log, err := os.ReadFile(serverLog.Name())
				t.Logf("server %s stderr (%v): %s", session, err, log)
			}
		})
		if !waitDecisionTestSocket("unix", socket) {
			t.Fatal("isolated ikesu server did not start")
		}
		return socket
	}
	socket := startDecisionServer(session)
	const otherSession = "watch-new"
	otherSocket := startDecisionServer(otherSession)
	catalog := machine.Catalog{Path: filepath.Join(dir, session, "machines.json")}
	profile, err := catalog.AddVerified(account.Username+"@127.0.0.1", "Loopback", session)
	if err != nil {
		t.Fatal(err)
	}
	change := func(action string) {
		t.Helper()
		if _, err := catalog.Change(profile.ID, action, "", nil); err != nil {
			t.Fatal(err)
		}
	}

	createDecision := func(socket, title string) api.Decision {
		t.Helper()
		conn, err := net.Dial("unix", socket)
		if err != nil {
			t.Fatal(err)
		}
		row, err := snapshotRPC(conn, api.MethodDecisionCreate, api.DecisionCreateParams{
			Kind: "ask", Title: title, Options: []api.DecisionOption{{ID: "yes", Label: "Yes", Role: "approve"}},
		})
		var created api.DecisionResult
		if err != nil || row.Err != nil || json.Unmarshal(row.Result, &created) != nil || created.Decision.DecisionID == "" {
			t.Fatalf("decision create: %+v, %v", row, err)
		}
		return created.Decision
	}
	created := createDecision(socket, "Remote pending")

	change("disable")
	watch := exec.Command(self, "--snapshot-cli-test-child", "decision", "watch", "--all-machines")
	watch.Env = append(append(apiEnvWithoutIKESU(), stateEnv...),
		"IKESU_MACHINE_REMOTE_BINARY="+remoteBin, "PATH="+dir+":"+os.Getenv("PATH"), "IKESU_SOCKET_PATH="+socket)
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	watch.Stdout = writer
	if err := watch.Start(); err != nil {
		reader.Close()
		writer.Close()
		t.Fatal(err)
	}
	writer.Close()
	t.Cleanup(func() {
		// Interrupt before closing the read end. A closed stdout also makes the
		// watch exit, and an interrupt sent while it is already exiting (after
		// it stops handling signals) kills it with "signal: interrupt".
		_ = watch.Process.Signal(os.Interrupt)
		err := watch.Wait()
		reader.Close()
		if err != nil {
			t.Errorf("watch did not exit cleanly: %v", err)
		}
	})
	stream := json.NewDecoder(reader)
	type watchLine struct {
		Event    string
		Machine  struct{ ID, Label string }
		Reason   string
		Decision *api.Decision
	}
	// One event can need a two-second catalog tick, an SSH login and the start of
	// a remote command, which took over five seconds together on a busy machine.
	// A passing run never waits for the limit.
	const eventLimit = 30 * time.Second
	read := func(id, wantEvent string) watchLine {
		t.Helper()
		_ = reader.SetReadDeadline(time.Now().Add(eventLimit))
		for {
			var line watchLine
			if err := stream.Decode(&line); err != nil {
				t.Fatalf("waiting for %s %s: %v", id, wantEvent, err)
			}
			if line.Machine.ID != id {
				if line.Machine.ID != "local" {
					t.Fatalf("unexpected machine while waiting for %s: %+v", id, line)
				}
				continue
			}
			if line.Event != wantEvent {
				t.Fatalf("event = %+v, want %s", line, wantEvent)
			}
			return line
		}
	}
	read("local", "machine_up")
	checkPending := func() {
		t.Helper()
		read(profile.ID, "machine_up")
		line := read(profile.ID, "created")
		if line.Decision == nil || line.Decision.Status != "pending" || line.Decision.DecisionID != created.DecisionID {
			t.Fatalf("remote pending decision = %+v", line)
		}
	}
	change("enable")
	checkPending()
	change("disable")
	if line := read(profile.ID, "machine_down"); line.Reason != "machine is disconnected" {
		t.Fatalf("disconnect reason = %q", line.Reason)
	}
	change("enable")
	checkPending() // A second machine_down would arrive before machine_up and fail this check.

	saved, err := os.ReadFile(catalog.Path)
	if err != nil {
		t.Fatal(err)
	}
	replaceCatalog := func(data []byte) {
		t.Helper()
		if err := os.Rename(write("replacement.json", string(data), 0600), catalog.Path); err != nil {
			t.Fatal(err)
		}
	}
	checkCreated := func(decision api.Decision, label string) {
		t.Helper()
		line := read(profile.ID, "created")
		if line.Machine.Label != label || line.Decision == nil || line.Decision.DecisionID != decision.DecisionID {
			t.Fatalf("decision %s for %q was delivered as %+v", decision.DecisionID, label, line)
		}
	}
	// The absence of a restart is observable only after the watcher has had
	// time to see each on-disk variant. A fresh decision then gives an output barrier.
	const catalogObservation = 2200 * time.Millisecond
	replaceCatalog([]byte("{"))
	time.Sleep(catalogObservation)
	checkCreated(createDecision(socket, "While catalog is unreadable"), profile.Label)
	replaceCatalog(saved)
	time.Sleep(catalogObservation)
	checkCreated(createDecision(socket, "After catalog is repaired"), profile.Label)

	const renamed = "Renamed loopback"
	if _, err := catalog.Change(profile.ID, "rename", renamed, nil); err != nil {
		t.Fatal(err)
	}
	time.Sleep(catalogObservation)
	checkCreated(createDecision(socket, "After rename without restart"), renamed)

	current := catalog.Load()[0]
	current.Session = otherSession
	changed, err := json.Marshal([]machine.Profile{current})
	if err != nil {
		t.Fatal(err)
	}
	replaceCatalog(changed)
	if line := read(profile.ID, "machine_down"); line.Reason != "machine connection changed" || line.Machine.Label != renamed {
		t.Fatalf("connection change notification = %+v", line)
	}
	read(profile.ID, "machine_up")
	checkCreated(createDecision(otherSocket, "Only on the new connection"), renamed)

	replaceCatalog([]byte("[]"))
	if line := read(profile.ID, "machine_down"); line.Reason != "machine was removed" {
		t.Fatalf("empty catalog notification = %+v", line)
	}

}

func waitDecisionTestSocket(network, address string) bool {
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); {
		conn, err := net.DialTimeout(network, address, 100*time.Millisecond)
		if err == nil {
			conn.Close()
			return true
		}
		time.Sleep(10 * time.Millisecond)
	}
	return false
}
