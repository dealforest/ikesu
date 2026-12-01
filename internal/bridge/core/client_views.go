package core

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

// ClientViews tracks active client.view_changed events from the local ikesu server socket.
type ClientViews struct {
	SocketPath string
	Directory  string

	mu        sync.Mutex
	ready     bool
	revision  uint64
	stopped   bool
	watchConn net.Conn
	changedFn func()
	readyCh   chan struct{}
	cancel    context.CancelFunc
	wg        sync.WaitGroup
}

// NewClientViews builds a ClientViews configured from env (or default ikesu socket path).
func NewClientViews(getenv func(string) string) *ClientViews {
	if getenv == nil {
		getenv = os.Getenv
	}
	sock := getenv("IKESU_SOCKET_PATH")
	if sock == "" {
		state := getenv("IKESU_STATE_DIR")
		if state == "" {
			home, _ := os.UserHomeDir()
			state = filepath.Join(home, ".local", "state", "ikesu")
		}
		sock = filepath.Join(state, api.DefaultSession, "ikesu.sock")
	}
	return &ClientViews{
		SocketPath: sock,
		Directory:  filepath.Dir(sock),
		readyCh:    make(chan struct{}),
	}
}

// SessionFor returns the session name owning machineID ("local" or machines.json entry).
func (c *ClientViews) SessionFor(machineID string) string {
	if machineID == "local" {
		return filepath.Base(c.Directory)
	}
	raw, err := os.ReadFile(filepath.Join(c.Directory, "machines.json"))
	if err != nil {
		return ""
	}
	var profiles []struct {
		ID      string `json:"id"`
		Enabled bool   `json:"enabled"`
		Session string `json:"session"`
	}
	if err := json.Unmarshal(raw, &profiles); err != nil {
		return ""
	}
	var matchedSession string
	count := 0
	for _, p := range profiles {
		if p.ID == machineID && p.Enabled {
			matchedSession = p.Session
			count++
		}
	}
	if count == 1 {
		return matchedSession
	}
	return ""
}

// Start begins subscribing to client.view_changed events in a background goroutine.
func (c *ClientViews) Start(changed func()) {
	c.mu.Lock()
	c.changedFn = changed
	c.stopped = false
	ctx, cancel := context.WithCancel(context.Background())
	c.cancel = cancel
	c.wg.Add(1)
	c.mu.Unlock()
	go c.loop(ctx)
}

// Stop terminates the background event stream.
func (c *ClientViews) Stop() {
	c.mu.Lock()
	c.stopped = true
	c.ready = false
	if c.cancel != nil {
		c.cancel()
	}
	if c.watchConn != nil {
		_ = c.watchConn.Close()
	}
	c.mu.Unlock()
	c.wg.Wait()
}

func (c *ClientViews) loop(ctx context.Context) {
	defer c.wg.Done()
	for {
		if ctx.Err() != nil {
			return
		}
		c.connectOnce(ctx)
		if ctx.Err() != nil {
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(watchRetryInterval):
		}
	}
}

func (c *ClientViews) connectOnce(ctx context.Context) {
	dialer := net.Dialer{Timeout: 5 * time.Second}
	conn, err := dialer.DialContext(ctx, "unix", c.SocketPath)
	if err != nil {
		c.mu.Lock()
		c.ready = false
		c.revision++
		c.signalReadyLocked()
		cb := c.changedFn
		c.mu.Unlock()
		if cb != nil {
			cb()
		}
		return
	}
	c.mu.Lock()
	c.watchConn = conn
	c.mu.Unlock()

	defer func() {
		_ = conn.Close()
		c.mu.Lock()
		if c.watchConn == conn {
			c.watchConn = nil
		}
		c.ready = false
		c.revision++
		c.signalReadyLocked()
		cb := c.changedFn
		c.mu.Unlock()
		if cb != nil {
			cb()
		}
	}()

	subReq, _ := json.Marshal(map[string]any{
		"id":     "client-views-watch",
		"method": "events.subscribe",
		"params": map[string]any{
			"subscriptions": []map[string]string{{"type": "client.view_changed"}},
		},
	})
	if _, err := conn.Write(append(subReq, '\n')); err != nil {
		return
	}

	scanner := bufio.NewScanner(conn)
	scanner.Buffer(make([]byte, 64*1024), 4*1024*1024)
	for scanner.Scan() {
		var msg struct {
			Error  any `json:"error"`
			Result *struct {
				Type string `json:"type"`
			} `json:"result"`
			Event string `json:"event"`
		}
		if err := json.Unmarshal(scanner.Bytes(), &msg); err != nil || msg.Error != nil {
			return
		}
		if msg.Result != nil && msg.Result.Type == "subscription_started" {
			c.mu.Lock()
			c.ready = true
			c.revision++
			c.signalReadyLocked()
			cb := c.changedFn
			c.mu.Unlock()
			if cb != nil {
				cb()
			}
		} else if msg.Event == "client_view_changed" {
			c.mu.Lock()
			c.revision++
			cb := c.changedFn
			c.mu.Unlock()
			if cb != nil {
				cb()
			}
		}
	}
}

func (c *ClientViews) signalReadyLocked() {
	select {
	case <-c.readyCh:
	default:
		close(c.readyCh)
	}
}

// List returns the latest client.view.list snapshot, retrying if a change occurred mid-query.
func (c *ClientViews) List(ctx context.Context) ([]api.ClientView, error) {
	c.mu.Lock()
	ch := c.readyCh
	c.mu.Unlock()
	select {
	case <-ch:
	case <-ctx.Done():
		return nil, ctx.Err()
	}

	for attempt := 0; attempt < 5; attempt++ {
		c.mu.Lock()
		ready, rev, stopped := c.ready, c.revision, c.stopped
		c.mu.Unlock()
		if stopped || !ready {
			return nil, errors.New("client view subscription unavailable")
		}
		views, err := c.query(ctx)
		if err != nil {
			return nil, err
		}
		c.mu.Lock()
		same := c.revision == rev
		c.mu.Unlock()
		if same {
			return views, nil
		}
	}
	return c.query(ctx)
}

func (c *ClientViews) query(ctx context.Context) ([]api.ClientView, error) {
	c.mu.Lock()
	ready, stopped := c.ready, c.stopped
	c.mu.Unlock()
	if stopped || !ready {
		return nil, errors.New("client view subscription unavailable")
	}
	dialer := net.Dialer{Timeout: 5 * time.Second}
	conn, err := dialer.DialContext(ctx, "unix", c.SocketPath)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))

	req, _ := json.Marshal(map[string]any{
		"id":     "client-views-list",
		"method": "client.view.list",
		"params": map[string]any{},
	})
	if _, err := conn.Write(append(req, '\n')); err != nil {
		return nil, err
	}
	scanner := bufio.NewScanner(conn)
	scanner.Buffer(make([]byte, 64*1024), 8*1024*1024)
	if !scanner.Scan() {
		if err := scanner.Err(); err != nil {
			return nil, err
		}
		return nil, errors.New("client view query disconnected")
	}
	var resp struct {
		Error  any `json:"error"`
		Result *struct {
			Type  string           `json:"type"`
			Views []api.ClientView `json:"views"`
		} `json:"result"`
	}
	if err := json.Unmarshal(scanner.Bytes(), &resp); err != nil || resp.Error != nil || resp.Result == nil || resp.Result.Type != "client_view_list" {
		return nil, errors.New("client view query unsupported")
	}
	c.mu.Lock()
	stillReady := c.ready
	c.mu.Unlock()
	if !stillReady {
		return nil, errors.New("client view subscription disconnected")
	}
	return resp.Result.Views, nil
}

// DisplayedByFocusedClient reports whether the user currently focuses the space owning this screen_prompt decision.
func DisplayedByFocusedClient(decision api.Decision, machineID string, cv *ClientViews, views []api.ClientView) bool {
	if (decision.Kind != "agent_prompt" && decision.Kind != "tool_permission") ||
		decision.Origin == nil || decision.Origin.Reason != "screen_prompt" {
		return false
	}
	pane := decision.Origin.PaneID
	session := ""
	if cv != nil {
		session = cv.SessionFor(machineID)
	}
	if pane == "" || session == "" {
		return false
	}
	for _, view := range views {
		if view.Focused == nil || !*view.Focused || view.MachineID != machineID || view.Session != session || view.WorkspaceID == "" {
			continue
		}
		panes := view.WorkspacePaneIDs
		if len(panes) == 0 {
			panes = view.PaneIDs
		}
		if slices.Contains(panes, pane) {
			return true
		}
	}
	return false
}
