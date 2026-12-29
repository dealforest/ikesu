package server

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/filewatch"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/plugin"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/teststate"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func startPluginServer(t *testing.T) (string, chan int) {
	t.Helper()
	pinTestConfig(t)
	base, err := os.MkdirTemp("/tmp", "ikesup-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(base) })
	teststate.Setenv(t, "IKESU_STATE_DIR", filepath.Join(base, "state"))
	teststate.Setenv(t, "XDG_CONFIG_HOME", filepath.Join(base, "config"))
	teststate.Setenv(t, "SHELL", "/bin/sh")
	// Config path is already isolated by pinTestConfig. The registry follows it.
	dir := api.SessionDir("test")
	done := make(chan int, 1)
	go func() {
		code, err := Run("test", "0.1.0")
		if err != nil {
			t.Errorf("Run: %v", err)
		}
		done <- code
	}()
	c := dialClient(t, dir)
	c.send(t, clientMsg{Type: "hello", Cols: 80, Rows: 24})
	c.readUntil(t, 10*time.Second, func(m clientMsg) bool { return m.Type == "output" })
	// The readiness client remains attached, so it must drain and acknowledge
	// frames just like a real display until server shutdown.
	readDone := make(chan error, 1)
	go func() { readDone <- drainPluginClient(c) }()
	t.Cleanup(func() {
		c.conn.Close()
		if err := <-readDone; err != nil && !errors.Is(err, net.ErrClosed) {
			t.Error(err)
		}
	})
	return dir, done
}
func drainPluginClient(c *testConn) error {
	for {
		messages, err := c.readUntilResult(10*time.Second, func(m clientMsg) bool { return m.Type == "exit" || m.Type == "restart" })
		if c.readClosed && errors.Is(err, syscall.EPIPE) {
			// The server closed the connection between its last frame and our
			// acknowledgement. That is the same end as closing it before.
			return nil
		}
		if err != nil || c.readClosed {
			return err
		}
		for _, message := range messages {
			if message.Type == "exit" || message.Type == "restart" {
				return nil
			}
		}
	}
}

// The server may close the connection while its last frame waits to be read.
func TestDrainPluginClientOfAClosedServer(t *testing.T) {
	t.Parallel()
	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := unix.Close(pair[0]); err != nil {
		t.Fatal(err)
	}
	file := os.NewFile(uintptr(pair[1]), "socket")
	defer file.Close()
	conn, err := net.FileConn(file)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	var encoder endpoint.SnapshotEncoder
	data, err := encoder.Encode(render.Input{State: model.New(".", 80, 24), Panes: map[int]*render.PaneSnap{}})
	if err != nil {
		t.Fatal(err)
	}
	last, err := json.Marshal(clientMsg{Type: "snapshot", Data: encode64(data)})
	if err != nil {
		t.Fatal(err)
	}
	unread := io.MultiReader(bytes.NewReader(append(last, '\n')), conn)
	if err := drainPluginClient(&testConn{conn: conn, rd: bufio.NewReader(unread)}); err != nil {
		t.Fatal(err)
	}
}

func TestPluginSocketActionAndEvent(t *testing.T) {
	teststate.Lock(t)
	dir, done := startPluginServer(t)
	defer stopServer(t, dir, done)
	root := t.TempDir()
	manifest := `id="socket.test"
name="Socket Test"
version="0.1.0"
min_ikesu_version="0.1.0"
platforms=["macos","linux"]
[[actions]]
id="context"
title="Context"
command=["/bin/sh","-c","printf '%s' \"$IKESU_PLUGIN_CONTEXT_JSON\""]
[[events]]
on="workspace.created"
command=["/bin/sh","-c","printf '%s' \"$IKESU_PLUGIN_EVENT\""]
`
	if err := os.WriteFile(filepath.Join(root, "ikesu-plugin.toml"), []byte(manifest), 0600); err != nil {
		t.Fatal(err)
	}
	apiOK(t, dir, "plugin.link", map[string]any{"path": root}, nil)
	var invoked struct {
		Type    string            `json:"type"`
		Action  plugin.ActionInfo `json:"action"`
		Context plugin.Context    `json:"context"`
		Log     plugin.CommandLog `json:"log"`
	}
	apiOKWithCaller(t, dir, "p1", "plugin.action.invoke", map[string]any{"action_id": "socket.test.context"}, &invoked)
	if invoked.Type != "plugin_action_invoked" || invoked.Action.ActionID != "socket.test.context" || invoked.Context["focused_pane_id"] != "p1" || invoked.Context["workspace_id"] != "s1" || invoked.Context["tab_id"] != "s1:t1" {
		t.Fatal(invoked)
	}
	apiOK(t, dir, api.MethodWorkspaceCreate, api.WorkspaceCreateParams{}, nil)
	deadline := time.Now().Add(10 * time.Second)
	for {
		var logs struct {
			Logs []plugin.CommandLog `json:"logs"`
		}
		apiOK(t, dir, "plugin.log.list", map[string]any{"plugin_id": "socket.test"}, &logs)
		complete := 0
		for _, l := range logs.Logs {
			if l.Status == "succeeded" {
				complete++
				if l.Event == "workspace.created" && (l.Stdout == nil || *l.Stdout != "workspace.created") {
					t.Fatal(l)
				}
				if l.ActionID == "context" {
					var ctx plugin.Context
					if l.Stdout == nil || json.Unmarshal([]byte(*l.Stdout), &ctx) != nil || ctx["focused_pane_id"] != "p1" {
						t.Fatal(l)
					}
				}
			}
		}
		if complete == 2 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("logs not completed", logs)
		}
		time.Sleep(10 * time.Millisecond)
	}
	apiOK(t, dir, "plugin.disable", map[string]any{"plugin_id": "socket.test"}, nil)
	rejected := apiReq(t, dir, "plugin.action.invoke", map[string]any{"action_id": "socket.test.context"})
	if rejected.Err == nil || rejected.Err.Code != "plugin_disabled" {
		t.Fatal(rejected)
	}
}

func TestOverlaySocketCommandAndPaneAddressing(t *testing.T) {
	teststate.Lock(t)
	dir, done := startPluginServer(t)
	defer stopServer(t, dir, done)
	var before api.PaneListResult
	apiOK(t, dir, "pane.list", map[string]any{}, &before)
	var opened api.CommandExecutedResult
	apiOK(t, dir, "pane.command.execute", map[string]any{"pane_id": "p1", "action": "overlay", "command": "/bin/cat"}, &opened)
	if opened.Pane == nil || opened.Pane.PaneID == "p1" || opened.Pane.WorkspaceID != "s1" || opened.Pane.TabID != "s1:t1" || !opened.Pane.Focused {
		t.Fatal(opened)
	}
	refused := apiReq(t, dir, "pane.zoom", map[string]any{"pane_id": opened.Pane.PaneID, "mode": "on"})
	if refused.Err == nil || refused.Err.Code != "unsupported" {
		t.Fatal(refused)
	}
	// pane.adjust_layout is not an API method (neither herdr's schema nor
	// ikesu defines it): it must be unknown, not an overlay refusal.
	if unknown := apiReq(t, dir, "pane.adjust_layout", map[string]any{"pane_id": opened.Pane.PaneID}); unknown.Err == nil || unknown.Err.Code != api.ErrUnknownMethod {
		t.Fatal(unknown)
	}
	var during api.PaneListResult
	apiOK(t, dir, "pane.list", map[string]any{}, &during)
	if len(during.Panes) != len(before.Panes)+1 {
		t.Fatal(before, during)
	}
	apiOK(t, dir, "pane.send_text", map[string]any{"pane_id": opened.Pane.PaneID, "text": "socket-overlay-proof\n"}, nil)
	apiOK(t, dir, "pane.close", map[string]any{"pane_id": opened.Pane.PaneID}, nil)
	var after api.PaneListResult
	apiOK(t, dir, "pane.list", map[string]any{}, &after)
	if len(after.Panes) != len(before.Panes) || after.Panes[0].PaneID != "p1" || !after.Panes[0].Focused {
		t.Fatal(after)
	}
}

func TestPluginActionRequestPreservesWrappedAPIErrorCode(t *testing.T) {
	teststate.Lock(t)
	s := newTestServer(t, "plugin-errors")
	root := t.TempDir()
	store := &plugin.Store{ConfigRoot: t.TempDir(), StateRoot: t.TempDir(), Version: "0.1.0"}
	const manifest = `id="error.test"
name="Error Test"
version="0.1.0"
min_ikesu_version="0.1.0"
platforms=["macos","linux"]
[[actions]]
id="run"
title="Run"
command=["/usr/bin/true"]
`
	if err := os.WriteFile(filepath.Join(root, "ikesu-plugin.toml"), []byte(manifest), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := store.Link(root, true, nil); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name string
		err  error
		want string
	}{
		{name: "wrapped API error", err: fmt.Errorf("plugin action: %w", &api.Error{Code: "plugin_disabled", Message: "disabled"}), want: "plugin_disabled"},
		{name: "plain failure", err: errors.New("plain failure"), want: "plugin_error"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			started := false
			s.plugins = &plugin.Engine{Store: store, StartCommand: func(plugin.Installed, []string, *exec.Cmd) error {
				started = true
				return tc.err
			}}
			response := s.pluginRequest(&api.Request{ID: "invoke", Method: "plugin.action.invoke",
				Params: api.MarshalParams(map[string]string{"plugin_id": "error.test", "action_id": "run"}),
			})
			if !started || response.Err == nil || response.Err.Code != tc.want || response.Err.Message != tc.err.Error() {
				t.Fatalf("action start reached=%t, response=%+v, want %s: %v", started, response.Err, tc.want, tc.err)
			}
		})
	}
}

func TestReloadPluginHooksDeduplicatesManifestErrors(t *testing.T) {
	teststate.Lock(t)
	var log bytes.Buffer
	defer func(w io.Writer) { pluginEventLog = w }(pluginEventLog)
	pluginEventLog = &log

	configRoot := t.TempDir()
	pluginRoot := t.TempDir()
	manifestPath := filepath.Join(pluginRoot, "ikesu-plugin.toml")
	validManifest := `id="dedup.test"
name="Dedup Test"
version="0.1.0"
min_ikesu_version="0.1.0"
platforms=["macos","linux"]
`
	if err := os.WriteFile(manifestPath, []byte(validManifest), 0o600); err != nil {
		t.Fatal(err)
	}
	store := &plugin.Store{ConfigRoot: configRoot, Version: "0.1.0"}
	if _, err := store.Link(pluginRoot, true, nil); err != nil {
		t.Fatal(err)
	}
	watcher := filewatch.New(func() {})
	defer watcher.Close()
	s := &Server{pluginWatcher: watcher, pluginStop: make(chan struct{})}
	engine := &plugin.Engine{Store: store}
	lines := func() []string {
		text := strings.TrimSpace(log.String())
		if text == "" {
			return nil
		}
		return strings.Split(text, "\n")
	}

	// Same failure repeated logs only once.
	if err := os.Remove(manifestPath); err != nil {
		t.Fatal(err)
	}
	if err := s.reloadPluginHooks(engine); err != nil {
		t.Fatal(err)
	}
	if err := s.reloadPluginHooks(engine); err != nil {
		t.Fatal(err)
	}
	if got := lines(); len(got) != 1 {
		t.Fatalf("repeated missing manifest logged %d lines, want 1: %q", len(got), log.String())
	}

	// A different error message logs once.
	if err := os.WriteFile(manifestPath, []byte("not valid toml = ["), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := s.reloadPluginHooks(engine); err != nil {
		t.Fatal(err)
	}
	if err := s.reloadPluginHooks(engine); err != nil {
		t.Fatal(err)
	}
	if got := lines(); len(got) != 2 {
		t.Fatalf("changed manifest error logged %d lines, want 2: %q", len(got), log.String())
	}

	// Recovery clears the remembered error, so a later failure logs again.
	if err := os.WriteFile(manifestPath, []byte(validManifest), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := s.reloadPluginHooks(engine); err != nil {
		t.Fatal(err)
	}
	if got := lines(); len(got) != 2 {
		t.Fatalf("valid manifest added unexpected log: %q", log.String())
	}
	if err := os.Remove(manifestPath); err != nil {
		t.Fatal(err)
	}
	if err := s.reloadPluginHooks(engine); err != nil {
		t.Fatal(err)
	}
	if got := lines(); len(got) != 3 {
		t.Fatalf("failure after recovery logged %d lines, want 3: %q", len(got), log.String())
	}
}
