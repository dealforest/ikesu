package client

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"testing"
	"testing/synctest"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
)

func TestMachineAutoDisconnectDeadlineAndCatalogUnchanged(t *testing.T) {
	for _, tc := range []struct {
		name          string
		after         time.Duration
		connectsFirst bool
	}{
		{name: "off"},
		{name: "initial attempt", after: 10 * time.Minute},
		{name: "lost connection", after: 10 * time.Minute, connectsFirst: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("IKESU_STATE_DIR", t.TempDir())
			configPath := filepath.Join(t.TempDir(), "invalid.toml")
			if err := os.WriteFile(configPath, []byte("["), 0600); err != nil {
				t.Fatal(err)
			}
			// A retry can start its worker without running a real SSH command.
			t.Setenv(config.EnvVar, configPath)
			synctest.Test(t, func(t *testing.T) {
				cfg := &config.Config{}
				cfg.Remote.AutoDisconnectAfter = tc.after
				ctx, cancel := context.WithCancel(context.Background())
				viewer, peer := net.Pipe()
				m := &machineClient{ctx: ctx, session: "auto-disconnect", active: "local", settings: &localSettings{config: cfg},
					events: make(chan endpointEvent, 1), endpoints: map[string]*managedEndpoint{"local": {}}}
				defer func() { cancel(); peer.Close(); m.workers.Wait() }()
				catalog := machine.Catalog{Path: m.catalogPath()}
				profile, err := catalog.AddVerified("host", "Remote", "default")
				if err != nil {
					t.Fatal(err)
				}
				before, err := os.ReadFile(catalog.Path)
				if err != nil {
					t.Fatal(err)
				}
				stat, err := os.Stat(catalog.Path)
				if err != nil {
					t.Fatal(err)
				}
				remote := &managedEndpoint{profile: profile}
				m.endpoints[profile.ID] = remote
				m.start(profile.ID, viewer)
				attempt := remote.attempt
				since := time.Now()
				if tc.connectsFirst {
					time.Sleep(tc.after / 2)
					m.event(endpointEvent{id: profile.ID, attempt: attempt, connection: &endpointConnection{}})
					if remote.status != "online" || !m.nextDeadline().IsZero() {
						t.Fatal("an online machine retained its initial auto-disconnect deadline")
					}
					time.Sleep(tc.after)
					since = time.Now()
				} else {
					time.Sleep(time.Minute)
				}
				m.event(endpointEvent{id: profile.ID, attempt: attempt, err: errors.New("first failure")})
				time.Sleep(time.Minute)
				retryViewer, retryPeer := net.Pipe()
				defer retryPeer.Close()
				m.start(profile.ID, retryViewer)
				attempt = remote.attempt
				lastReason := "SSH connection refused"
				m.failAt(profile.ID, errors.New(lastReason), time.Now())
				// Model a retry later than the auto-disconnect deadline.
				retryAt := since.Add(11 * time.Minute)
				remote.retry.next = retryAt
				if tc.after == 0 {
					time.Sleep(10*time.Minute - time.Since(since))
					m.advance(time.Now())
					if !catalog.Load()[0].Enabled || remote.status != "reconnecting" || m.machineToast != nil || !m.nextDeadline().Equal(retryAt) {
						t.Fatalf("auto-disconnect with zero changed the machine or retry: %+v", remote)
					}
					time.Sleep(time.Until(retryAt))
					m.advance(time.Now())
					if remote.attempt != attempt+1 {
						t.Fatal("retry did not start with auto-disconnect disabled")
					}
					return
				}
				deadline := since.Add(tc.after)
				if got := m.nextDeadline(); !got.Equal(deadline) {
					t.Fatalf("deadline = %v, want %v", got, deadline)
				}
				time.Sleep(time.Until(deadline) - time.Nanosecond)
				m.advance(time.Now())
				if !catalog.Load()[0].Enabled || remote.status != "reconnecting" {
					t.Fatal("machine disconnected before its deadline")
				}
				time.Sleep(time.Nanosecond)
				m.advance(time.Now())
				current, err := os.ReadFile(catalog.Path)
				if err != nil {
					t.Fatal(err)
				}
				currentStat, err := os.Stat(catalog.Path)
				if err != nil {
					t.Fatal(err)
				}
				if !bytes.Equal(current, before) || !os.SameFile(stat, currentStat) || !catalog.Load()[0].Enabled {
					t.Fatal("viewer rewrote the shared catalog")
				}
				wantReason := fmt.Sprintf("automatically disconnected after %s: %s", tc.after, lastReason)
				if !remote.autoDisconnected || remote.profile != profile || remote.status != "disconnected" ||
					remote.retry != (retryPolicy{}) || remote.attempt != attempt+1 || remote.reason != wantReason {
					t.Fatalf("deadline did not stop this viewer: %+v", remote)
				}
				if m.machineToast == nil || m.machineToast.Title != "Remote" || m.machineToast.Body != wantReason {
					t.Fatalf("disconnect notice did not include the reason: %+v", m.machineToast)
				}
				if !m.nextDeadline().Equal(m.noticeUntil) {
					t.Fatal("a disconnected machine still has a connection deadline")
				}
			})
		})
	}
}

func TestMachineAutoDisconnectIsPerViewerAndConnectRestarts(t *testing.T) {
	healthy := newRightMachineHarness(t)
	peer := healthy.m
	t.Setenv("IKESU_STATE_DIR", filepath.Dir(healthy.dirs["local"]))
	configPath := filepath.Join(t.TempDir(), "invalid.toml")
	if err := os.WriteFile(configPath, []byte("["), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv(config.EnvVar, configPath) // The restarted worker exercises the real configuration error path.
	cfg := *peer.settings.config
	cfg.Remote.AutoDisconnectAfter = time.Minute
	out, err := os.CreateTemp(t.TempDir(), "terminal")
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	ctx, cancel := context.WithCancel(context.Background())
	profile := peer.endpoints["remote"].profile
	profile.Target = "127.0.0.1"
	peer.endpoints["remote"].profile = profile
	failed := &managedEndpoint{profile: profile, status: "reconnecting", reason: "SSH connection refused"}
	m := &machineClient{ctx: ctx, session: peer.session, active: "local", order: []string{"local", "remote"}, out: out,
		size: peer.size, settings: &localSettings{config: &cfg}, events: make(chan endpointEvent, 8),
		endpoints: map[string]*managedEndpoint{"remote": failed, "local": {
			profile: peer.endpoints["local"].profile, snapshot: peer.endpoints["local"].snapshot,
		}},
	}
	defer func() { cancel(); m.workers.Wait() }()
	catalog := machine.Catalog{Path: m.catalogPath()}
	saved, err := json.Marshal([]machine.Profile{profile})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(catalog.Path, saved, 0600); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	failed.retry.failed(now.Add(-cfg.Remote.AutoDisconnectAfter), false, false)
	m.advance(now)
	if !failed.autoDisconnected {
		t.Fatal("failed viewer did not stop")
	}
	healthyRemote := peer.endpoints["remote"]
	healthyConnection := healthyRemote.connection
	if err := peer.syncMachineCatalog(); err != nil {
		t.Fatal(err)
	}
	if healthyRemote.connection != healthyConnection || healthyRemote.autoDisconnected {
		t.Fatal("automatic disconnect leaked to a separate viewer")
	}
	before := len(healthyRemote.snapshot.State.Workspaces)
	healthy.api("remote", api.MethodWorkspaceCreate, api.WorkspaceCreateParams{Label: new("still-connected")})
	healthy.until("other viewer receives workspace update", func() bool {
		return len(healthyRemote.snapshot.State.Workspaces) > before
	})

	if _, err := catalog.Change(profile.ID, "rename", "Still disconnected", nil); err != nil {
		t.Fatal(err)
	}
	if err := m.refreshMachineCatalog(); err != nil {
		t.Fatal(err)
	}
	if !failed.autoDisconnected {
		t.Fatal("ordinary catalog reload resumed a stopped viewer")
	}

	var button render.MachineHit
	for _, hit := range m.sidebar.Hits {
		if hit.Machine == profile.ID && hit.Connect {
			button = hit
			break
		}
	}
	if button.Rect.W == 0 {
		t.Fatal("automatic disconnect did not show [connect]")
	}
	raw := fmt.Sprintf("\x1b[<0;%d;%dM", button.Rect.X+1, button.Rect.Y+1)
	attempt := failed.attempt
	if err := m.input(mouseEvent(t, raw)); err != nil {
		t.Fatal(err)
	}
	if failed.autoDisconnected || failed.attempt != attempt+1 || !failed.profile.Enabled {
		t.Fatalf("[connect] did not start a new attempt: %+v", failed)
	}
	if err := m.refreshMachineCatalog(); err != nil {
		t.Fatal(err)
	}
	if failed.autoDisconnected || failed.attempt != attempt+1 {
		t.Fatal("catalog reload changed the manually restarted attempt")
	}
	if err := peer.syncMachineCatalog(); err != nil {
		t.Fatal(err)
	}
	if healthyRemote.connection != healthyConnection {
		t.Fatal("explicit connect restarted a healthy viewer")
	}

	// A legacy writer serializes only the public profile fields and drops the revision.
	if failed.profile.ConnectRevision != 1 {
		t.Fatalf("fixture needs revision 1: %+v", failed.profile)
	}
	m.autoDisconnect(profile.ID, cfg.Remote.AutoDisconnectAfter)
	attempt = failed.attempt
	legacy, err := json.Marshal([]machine.Profile{failed.profile})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(catalog.Path, legacy, 0600); err != nil {
		t.Fatal(err)
	}
	if err := m.refreshMachineCatalog(); err != nil {
		t.Fatal(err)
	}
	if !failed.autoDisconnected || failed.attempt != attempt || failed.profile.ConnectRevision != 0 {
		t.Fatalf("legacy catalog rewrite resumed the viewer or failed to lower its revision baseline: %+v", failed)
	}

	// The CLI uses this catalog action even when the saved profile is enabled.
	if _, err := catalog.Change(profile.ID, "enable", "", nil); err != nil {
		t.Fatal(err)
	}
	if err := m.refreshMachineCatalog(); err != nil {
		t.Fatal(err)
	}
	if failed.autoDisconnected || failed.attempt != attempt+1 || failed.profile.ConnectRevision != 1 {
		t.Fatalf("an explicit catalog connect after a legacy rewrite did not restart the viewer: %+v", failed)
	}
}

func TestDisconnectedHeadingRetainsLastWorkingSpaces(t *testing.T) {
	for _, mode := range []string{"manual", "automatic"} {
		t.Run(mode, func(t *testing.T) {
			t.Setenv("IKESU_STATE_DIR", t.TempDir())
			cfg, err := config.Decode([]byte("[ui]\nkoi=true\n"))
			if err != nil {
				t.Fatal(err)
			}
			cfg.Remote.AutoDisconnectAfter = time.Minute
			s := model.New(t.TempDir(), 160, 40)
			s.SidebarVisible, s.SidebarSize = true, 40
			ws := s.ActiveWorkspace()
			pid := ws.TabRef().Layout.Focused()
			lastSnapshot := &render.Input{State: s, Panes: map[int]*render.PaneSnap{
				pid: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}},
			}}
			m := &machineClient{session: "disconnected-koi", active: "local", settings: &localSettings{config: &cfg}, endpoints: map[string]*managedEndpoint{"local": {}}}
			catalog := machine.Catalog{Path: m.catalogPath()}
			profile, err := catalog.AddVerified("host", "Remote", "default")
			if err != nil {
				t.Fatal(err)
			}
			e := &managedEndpoint{profile: profile, status: "online", snapshot: lastSnapshot, attempt: 1, snapshotAttempt: 1}
			m.endpoints[profile.ID] = e
			if mode == "manual" {
				if _, err := catalog.Change(profile.ID, "disable", "", nil); err != nil {
					t.Fatal(err)
				}
				if err := m.syncMachineCatalog(); err != nil {
					t.Fatal(err)
				}
			} else {
				now := time.Now()
				m.failAt(profile.ID, errors.New("connection lost"), now)
				e.attempt++ // A retry has started without a fresh snapshot.
				m.advance(now.Add(cfg.Remote.AutoDisconnectAfter))
			}
			if e.snapshot != nil || e.status != "disconnected" || len(e.disconnectedKoiSpaces) != 1 || e.disconnectedKoiSpaces[0] != ws.ID {
				t.Fatalf("%s disconnect lost working space %d: %+v", mode, ws.ID, e)
			}
			for _, style := range []string{"rules", "bands"} {
				in := render.Input{State: s, SidebarConfig: cfg, Koi: true}
				in.SidebarConfig.UI.MachineSidebarStyle = style
				ms := render.MachineSidebar{Active: "local", Groups: []render.MachineGroup{
					{ID: "local", Label: "Local", Input: &in}, e.machineGroup(profile.ID),
				}}
				fish := render.ComposeMachines(in, &ms).Frame.KoiScene.Mini
				want := fmt.Sprintf("mini:%s:header:%d", profile.ID, ws.ID)
				if len(fish) != 1 || fish[0].Agent.ID != want {
					t.Errorf("%s %s: want %q in the heading, got %v", mode, style, want, fish)
				}
			}
		})
	}
}

func TestReplacementMachineAutoDisconnectDoesNotReusePreviousKoi(t *testing.T) {
	for _, field := range []string{"target", "session"} {
		t.Run(field, func(t *testing.T) {
			t.Setenv("IKESU_STATE_DIR", t.TempDir())
			configPath := filepath.Join(t.TempDir(), "invalid.toml")
			if err := os.WriteFile(configPath, []byte("["), 0600); err != nil {
				t.Fatal(err)
			}
			// Make the replacement connection fail before invoking SSH.
			t.Setenv(config.EnvVar, configPath)
			cfg, err := config.Decode([]byte("[ui]\nkoi=true\n"))
			if err != nil {
				t.Fatal(err)
			}
			cfg.Remote.AutoDisconnectAfter = time.Minute
			ctx, cancel := context.WithCancel(context.Background())
			m := &machineClient{ctx: ctx, session: "replaced-koi", settings: &localSettings{config: &cfg}, events: make(chan endpointEvent, 1), endpoints: map[string]*managedEndpoint{"local": {}}}
			defer func() { cancel(); m.workers.Wait() }()
			catalog := machine.Catalog{Path: m.catalogPath()}
			profile, err := catalog.AddVerified("host-a", "Remote", "session-a")
			if err != nil {
				t.Fatal(err)
			}
			state := model.New(t.TempDir(), 160, 40)
			state.SidebarVisible, state.SidebarSize = true, 40
			pid := state.ActiveWorkspace().TabRef().Layout.Focused()
			oldSnapshot := render.Input{State: state, Koi: true, SidebarConfig: cfg, Panes: map[int]*render.PaneSnap{pid: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}}}
			e := &managedEndpoint{profile: profile, status: "online", snapshot: &oldSnapshot, attempt: 1, snapshotAttempt: 1}
			m.endpoints[profile.ID], m.active = e, profile.ID
			local := render.Input{State: state, Koi: true, SidebarConfig: cfg}
			renderView := func(in render.Input) render.KoiScene {
				t.Helper()
				sidebar := render.MachineSidebar{Active: m.active, Groups: []render.MachineGroup{{ID: "local", Label: "Local", Input: &local}, e.machineGroup(profile.ID)}}
				m.koiClock.Apply(&in, &sidebar, time.Now(), time.Minute)
				scene := render.ComposeMachines(in, &sidebar).Frame.KoiScene
				m.koiClock.AcceptFrame(scene)
				return scene
			}
			if scene := renderView(oldSnapshot); len(scene.Mini) == 0 {
				t.Fatal("old heading has no working resident")
			}
			if field == "target" {
				profile.Target = "host-b"
			} else {
				profile.Session = "session-b"
			}
			data, err := json.Marshal([]machine.Profile{profile})
			if err != nil {
				t.Fatal(err)
			}
			if err = os.WriteFile(catalog.Path, data, 0600); err != nil {
				t.Fatal(err)
			}
			if err = m.syncMachineCatalog(); err != nil {
				t.Fatal(err)
			}
			if m.active != profile.ID || e.snapshot != &oldSnapshot || e.profile != profile {
				t.Fatal("catalog replacement did not preserve the active pane during handoff")
			}
			select {
			case failure := <-m.events:
				if failure.err == nil || failure.attempt != e.attempt {
					t.Fatalf("replacement failure: %+v", failure)
				}
				m.failAt(failure.id, failure.err, time.Now())
			case <-time.After(3 * time.Second):
				t.Fatal("replacement failure not observed")
			}
			m.advance(e.autoDisconnectDeadline(cfg.Remote.AutoDisconnectAfter))
			if !e.autoDisconnected || e.status != "disconnected" || m.active != "local" || len(e.disconnectedKoiSpaces) != 0 {
				t.Fatalf("replacement acquired the outgoing machine's working spaces: %+v", e)
			}
			for _, style := range []string{"rules", "bands"} {
				in := local
				in.SidebarConfig.UI.MachineSidebarStyle = style
				if fish := renderView(in).Mini; len(fish) != 0 {
					t.Errorf("%s: outgoing machine's fish survived on replacement heading: %v", style, fish)
				}
			}
		})
	}
}
