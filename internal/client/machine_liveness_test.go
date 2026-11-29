package client

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net"
	"testing"
	"testing/synctest"
	"time"

	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
)

func TestRemoteProbeSupervisesIdleDisplayConnection(t *testing.T) {
	t.Setenv("IKESU_STATE_DIR", t.TempDir())
	for _, tc := range []struct {
		name       string
		id         string
		advertises bool
	}{
		{name: "timeout", id: "remote", advertises: true},
		{name: "probe reply", id: "remote", advertises: true},
		{name: "snapshot traffic", id: "remote", advertises: true},
		{name: "partial snapshot", id: "remote", advertises: true},
		{name: "blocked writer", id: "remote", advertises: true},
		{name: "legacy peer", id: "remote"},
		{name: "local peer", id: "local", advertises: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(context.Background())
				client, server := net.Pipe()
				e := &managedEndpoint{profile: machine.Profile{ID: tc.id, Label: "Peer"}}
				m := &machineClient{ctx: ctx, active: "local", order: []string{"local"}, settings: &localSettings{}, events: make(chan endpointEvent, 8), endpoints: map[string]*managedEndpoint{
					"local": {}, tc.id: e,
				}}
				defer func() {
					cancel()
					server.Close()
					m.workers.Wait()
				}()
				peer := endpoint.Current()
				if !tc.advertises {
					peer.Methods = []string{"visibility", "workspace_select"}
				}
				dec, enc := json.NewDecoder(server), json.NewEncoder(server)
				read := func() msg {
					t.Helper()
					server.SetReadDeadline(time.Now().Add(time.Second))
					var request msg
					if err := dec.Decode(&request); err != nil {
						t.Fatal(err)
					}
					return request
				}
				applyEvent := func() {
					t.Helper()
					synctest.Wait()
					select {
					case event := <-m.events:
						if event.err != nil {
							t.Fatal(event.err)
						}
						m.event(event)
					default:
						t.Fatal("missing endpoint event")
					}
				}
				m.start(tc.id, client)
				if hello := read(); hello.Type != "hello" {
					t.Fatalf("unexpected handshake: %+v", hello)
				}
				if err := enc.Encode(msg{Type: "welcome", Peer: peer}); err != nil {
					t.Fatal(err)
				}
				applyEvent()
				if e.status != "online" || e.connection == nil {
					t.Fatalf("welcome did not establish a connection: %s %s", e.status, e.reason)
				}
				if !tc.advertises || tc.id == "local" {
					if !m.nextDeadline().IsZero() {
						t.Fatal("a probe was scheduled for a legacy or Local endpoint")
					}
					return
				}
				c := e.connection
				checkDeadline := func(want time.Time) {
					t.Helper()
					if got := m.nextDeadline(); !got.Equal(want) {
						t.Fatalf("next deadline = %v, want %v", got, want)
					}
				}
				var snapshotEncoder endpoint.SnapshotEncoder
				sendSnapshot := func() {
					t.Helper()
					snapshot, err := snapshotEncoder.Encode(render.Input{State: model.New(".", 80, 24)})
					if err != nil {
						t.Fatal(err)
					}
					if err := enc.Encode(msg{Type: "snapshot", Data: base64.StdEncoding.EncodeToString(snapshot)}); err != nil {
						t.Fatal(err)
					}
					applyEvent()
					if e.snapshot == nil {
						t.Fatal("screen snapshot not received")
					}
				}
				checkDeadline(time.Now().Add(remoteProbeInterval))
				if tc.name == "snapshot traffic" {
					time.Sleep(remoteProbeInterval / 2)
					sendSnapshot()
					next := time.Now().Add(remoteProbeInterval)
					time.Sleep(remoteProbeInterval / 2)
					m.advance(time.Now())
					if c.remoteProbePending {
						t.Fatal("recent screen traffic should defer the probe")
					}
					checkDeadline(next)
					time.Sleep(remoteProbeInterval / 2)
				} else {
					time.Sleep(remoteProbeInterval)
				}
				if tc.name == "blocked writer" {
					if err := c.enqueue(msg{Type: "input", Data: base64.StdEncoding.EncodeToString([]byte("pasted text"))}); err != nil {
						t.Fatal(err)
					}
					if err := c.enqueue(msg{Type: "input", Data: base64.StdEncoding.EncodeToString([]byte("more input"))}); err != nil {
						t.Fatal(err)
					}
					synctest.Wait() // The pipe writer blocks until the test reads the input.
				}
				m.advance(time.Now())
				if tc.name == "blocked writer" {
					time.Sleep(remoteProbeTimeout + time.Second)
					m.advance(time.Now())
					if e.connection != c || c.probeSentAt.Load() != 0 || !c.remoteProbePending {
						t.Fatal("the queued probe was treated as sent")
					}
					if reason := machineDisplayReason(e); reason != "remote ikesu is not reading input (3 queued)" {
						t.Fatalf("stalled writer reason = %q", reason)
					}
					e.reason = "previous reason"
					checkDeadline(time.Now().Add(remoteProbeInterval))
					time.Sleep(time.Second)
					if request := read(); request.Type != "input" {
						t.Fatalf("writer did not preserve input order: %+v", request)
					}
					synctest.Wait()
					if reason := machineDisplayReason(e); reason != e.reason || c.probeSentAt.Load() != 0 {
						t.Fatalf("write progress did not clear the reason: %q", reason)
					}
					if request := read(); request.Type != "input" {
						t.Fatalf("remaining input was discarded: %+v", request)
					}
				}
				if request := read(); request.Type != "oyagoi_check" || request.Workspace != 0 || request.WorkspaceGeneration != "" {
					t.Fatalf("unexpected probe: %+v", request)
				}
				synctest.Wait()
				sentAt := time.Now()
				if got := c.probeSentAt.Load(); got != sentAt.UnixNano() {
					t.Fatalf("send time = %v, want %v", time.Unix(0, got), sentAt)
				}
				if tc.name != "blocked writer" {
					checkDeadline(sentAt.Add(remoteProbeTimeout))
				}
				switch tc.name {
				case "probe reply":
					time.Sleep(time.Second)
					exists := false
					if err := enc.Encode(msg{Type: "oyagoi_check_result", OyagoiExists: &exists}); err != nil {
						t.Fatal(err)
					}
					applyEvent()
					if c.remoteProbePending || c.probeSentAt.Load() != 0 {
						t.Fatal("reply did not clear the probe")
					}
					checkDeadline(time.Now().Add(remoteProbeInterval))
				case "snapshot traffic":
					time.Sleep(remoteProbeTimeout - time.Second)
					sendSnapshot()
					next := time.Now().Add(remoteProbeInterval)
					time.Sleep(time.Second)
					m.advance(time.Now())
					if c.remoteProbePending || e.connection != c {
						t.Fatalf("fresh screen traffic did not satisfy the probe: now=%v recv=%v sent=%v scheduled=%v reason=%q", time.Now(), c.lastRecv, sentAt, c.remoteProbeAt, e.reason)
					}
					checkDeadline(next)
				case "partial snapshot":
					snapshot, err := snapshotEncoder.Encode(render.Input{State: model.New(".", 80, 24)})
					if err != nil {
						t.Fatal(err)
					}
					wire, err := json.Marshal(msg{Type: "snapshot", Data: base64.StdEncoding.EncodeToString(snapshot)})
					if err != nil {
						t.Fatal(err)
					}
					before := c.lastRecv
					for offset := range 6 {
						time.Sleep(remoteProbeInterval / 2)
						if _, err := server.Write(wire[offset : offset+1]); err != nil {
							t.Fatal(err)
						}
						synctest.Wait()
						m.advance(time.Now())
						if e.connection != c || c.lastRecv != before || c.lastReadAt.Load() != time.Now().UnixNano() {
							t.Fatal("partial frame did not keep the connection alive independently of message delivery")
						}
					}
					if time.Since(sentAt) <= remoteProbeTimeout {
						t.Fatal("fixture did not cross the original timeout")
					}
					// Leave the frame incomplete. Wait for the next probe and send no more bytes.
					for !c.remoteProbePending {
						time.Sleep(time.Until(m.nextDeadline()))
						m.advance(time.Now())
					}
					if request := read(); request.Type != "oyagoi_check" {
						t.Fatalf("next probe = %+v", request)
					}
					synctest.Wait()
					time.Sleep(remoteProbeTimeout - time.Nanosecond)
					m.advance(time.Now())
					if e.connection != c {
						t.Fatal("connection ended before the new probe deadline")
					}
					time.Sleep(time.Nanosecond)
					m.advance(time.Now())
					if e.connection != nil || e.retry.next.IsZero() {
						t.Fatal("connection did not time out after partial reception stopped")
					}
				case "timeout", "blocked writer":
					time.Sleep(remoteProbeTimeout - time.Nanosecond)
					m.advance(time.Now())
					if e.connection != c {
						t.Fatal("disconnected before the write-based deadline")
					}
					attempt := e.attempt
					time.Sleep(time.Nanosecond)
					m.advance(time.Now())
					m.workers.Wait()
					m.event(endpointEvent{id: tc.id, attempt: attempt, err: net.ErrClosed})
					want := fmt.Sprintf("remote ikesu not responding for %s", remoteProbeTimeout)
					if e.status != "reconnecting" || e.connection != nil || e.reason != want {
						t.Fatalf("stalled peer did not disconnect with its timeout reason: %s %s", e.status, e.reason)
					}
					if m.machineToast == nil || m.machineToast.Title != "Peer" || m.machineToast.Body != want {
						t.Fatalf("shared failure toast = %+v", m.machineToast)
					}
					if e.ctx.Err() == nil || !e.retry.next.Equal(time.Now().Add(initialRetryDelay)) {
						t.Fatalf("retry not scheduled: %+v", e.retry)
					}
					checkDeadline(e.retry.next)
				}
			})
		})
	}
}
