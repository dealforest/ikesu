package server

import (
	"bufio"
	"fmt"
	"net"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/teststate"
)

func TestSelectionCopyNegotiation(t *testing.T) {
	for _, tc := range []struct {
		name                       string
		legacyClient, legacyServer bool
	}{
		{name: "supported"},
		{name: "legacy client", legacyClient: true},
		{name: "legacy server", legacyServer: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			teststate.Lock(t)
			// Make any call to the server's legacy clipboard path observable as
			// OSC 52 and keep the test from touching the real pasteboard.
			teststate.Setenv(t, "SSH_CONNECTION", "isolated-test")
			teststate.Setenv(t, "SHELL", "/bin/sh")
			withoutSelectionCopy := func(peer endpoint.Peer) endpoint.Peer {
				peer.Methods = slices.DeleteFunc(peer.Methods, func(method string) bool {
					return method == endpoint.CopySelectionMessage
				})
				return peer
			}
			s := newTestServer(t, "selection-copy")
			s.endpointPeer = endpoint.Current()
			if tc.legacyServer {
				s.endpointPeer = withoutSelectionCopy(s.endpointPeer)
			}
			s.app.SetServerUI()
			s.app.SetViewerHooks(s.drawViewers, s.tickViewers, s.visiblePane)
			if err := s.app.StartInitialPane(); err != nil {
				t.Fatal(err)
			}
			defer s.sup.KillAll()
			appDone := make(chan struct{})
			go func() { s.app.Run(); close(appDone) }()
			defer func() { s.app.Stop(); <-appDone }()

			serverConn, clientConn := net.Pipe()
			attachDone := make(chan struct{})
			go func() { s.attach(serverConn); close(attachDone) }()
			defer func() { clientConn.Close(); <-attachDone }()
			c := &testConn{conn: clientConn, rd: bufio.NewReader(clientConn)}
			peer := endpoint.MachinePeer()
			if tc.legacyClient {
				peer = withoutSelectionCopy(peer)
			}
			c.send(t, clientMsg{Type: "hello", Peer: peer, Cols: 120, Rows: 35})
			c.readUntil(t, time.Second, func(clientMsg) bool { return c.lastInput != nil })
			if c.lastInput == nil {
				t.Fatal("missing initial view")
			}
			send := func(input string, sequence uint64) {
				t.Helper()
				c.send(t, clientMsg{Type: "input", Data: encode64([]byte(input)), InputSequence: sequence})
			}
			const marker = "SELECTION_MARKER"
			// Paint the text and leave the cursor on that row for linewise yank.
			send("printf '\\033[2J\\033[HSELECTION_%s\\033[H' MARKER; read hold\n", 0)
			var inner layout.Rect
			ready := false
			c.readUntil(t, time.Second, func(clientMsg) bool {
				if c.lastRegions == nil {
					return false
				}
				pid := c.lastInput.State.FocusedPane()
				inner = c.lastRegions.PaneViewports[pid].Inner
				if inner.W < len(marker) {
					return false
				}
				var row strings.Builder
				for dx := range len(marker) {
					row.WriteString(c.lastFrame.Cell(inner.X+dx, inner.Y).Content)
				}
				ready = row.String() == marker
				return ready
			})
			if !ready {
				t.Fatal("missing selection fixture in the viewer")
			}
			x, y := inner.X+1, inner.Y+1
			drag := fmt.Sprintf("\x1b[<0;%d;%dM\x1b[<32;%d;%dM\x1b[<0;%d;%dm", x, y, x+len(marker)-1, y, x+len(marker)-1, y)
			for i, gesture := range []struct{ name, input string }{
				{name: "mouse selection", input: drag},
				{name: "copy mode yank", input: "\x02[Vy"},
			} {
				sequence := uint64(i + 1)
				send(gesture.input, sequence)
				copied := false
				messages := c.readUntil(t, time.Second, func(m clientMsg) bool {
					copied = m.ProcessedInput == sequence && c.lastInput.Copied == "Copied 1 line"
					return copied
				})
				if !copied {
					t.Fatalf("%s did not show the copy status", gesture.name)
				}
				encoded := encode64([]byte(marker))
				var deliveries int
				for _, m := range messages {
					if m.Type == endpoint.CopySelectionMessage {
						deliveries++
						if m.Data != encoded || m.Reason != "" {
							t.Fatalf("%s delivered data=%q reason=%q", gesture.name, m.Data, m.Reason)
						}
					}
				}
				out := outputs(messages)
				if tc.legacyClient || tc.legacyServer {
					if deliveries != 0 || strings.Count(out, "\x1b]52;c;"+encoded+"\a") != 1 {
						t.Fatalf("%s: expected one legacy OSC 52 write, got %d selection messages", gesture.name, deliveries)
					}
				} else if deliveries != 1 || strings.Contains(out, "\x1b]52;c;") {
					t.Fatalf("%s: expected only one selection message, got %d", gesture.name, deliveries)
				}
			}
		})
	}
}
