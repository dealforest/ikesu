package client

import (
	"bufio"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"github.com/kazuph/ikesu/internal/benchstage"
	"io"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/latency"
	"github.com/kazuph/ikesu/internal/tui"
)

func legacySidebarControls(w *writer) bool {
	return !endpoint.Allows(w.available, endpoint.MachineGeneration, w.methods, "workspace_new")
}

func sidebarMenuRight(w *writer) bool {
	return !legacySidebarControls(w) && !endpoint.Allows(w.available, endpoint.MachineGeneration, w.methods, endpoint.SidebarMenuLeft)
}

// Each connection keeps its own decoder and writer. Only the terminal
// supervisor reads stdin and decides which endpoint receives that input.
type endpointConnection struct {
	stream    io.ReadWriteCloser
	reader    *bufio.Reader
	writer    *writer
	snapshots endpoint.SnapshotDecoder
	sentInput uint64
	queueMu   sync.Mutex
	queue     []msg
	writeErr  error
	wake      chan struct{}
	changed   chan struct{}
	boot      string

	// Owned by the machine supervisor after the connection is published.
	remoteProbeAt      time.Time
	remoteProbePending bool
	lastRecv           time.Time
	inputStalledAt     time.Time

	// Stream progress crosses the reader/writer and supervisor goroutines.
	lastReadAt  atomic.Int64
	lastWriteAt atomic.Int64
	probeSentAt atomic.Int64
}

type progressReader struct {
	io.Reader
	lastReadAt *atomic.Int64
}

func (r progressReader) Read(p []byte) (int, error) {
	n, err := r.Reader.Read(p)
	if n > 0 {
		r.lastReadAt.Store(time.Now().UnixNano())
	}
	return n, err
}

func (c *endpointConnection) lastReceive() time.Time {
	if nanos := c.lastReadAt.Load(); nanos != 0 {
		if read := time.Unix(0, nanos); read.After(c.lastRecv) {
			return read
		}
	}
	return c.lastRecv
}

func (c *endpointConnection) lastProgress() time.Time {
	recv := c.lastReceive()
	if nanos := c.lastWriteAt.Load(); nanos != 0 {
		if written := time.Unix(0, nanos); written.After(recv) {
			return written
		}
	}
	return recv
}

func (c *endpointConnection) inputStalled() bool {
	return !c.inputStalledAt.IsZero() && c.probeSentAt.Load() == 0 &&
		!c.lastProgress().After(c.inputStalledAt)
}

func connectEndpoint(stream io.ReadWriteCloser, remote bool, size tui.Winsize, settings *localSettings, fileTransport string, selection *endpoint.ViewSelection) (*endpointConnection, error) {
	peer := endpoint.Current()
	var visible *bool
	if remote {
		peer = endpoint.MachinePeer()
		hidden := false
		visible = &hidden
	}
	peer.SurfaceCodecs = append(peer.SurfaceCodecs, endpoint.GraphicsPatchCodec)
	peer.Methods = append(peer.Methods, "control")
	if fileTransport != "" {
		peer = endpoint.WithGraphicsFiles(peer)
	}
	c := &endpointConnection{stream: stream, writer: &writer{conn: stream}, wake: make(chan struct{}, 1)}
	c.reader = bufio.NewReader(progressReader{Reader: stream, lastReadAt: &c.lastReadAt})
	hello := msg{Terminal: endpoint.LocalTerminal(), Peer: peer, Type: "hello", Cols: size.Cols, Rows: size.Rows, Xpixel: size.Xpixel, Ypixel: size.Ypixel, Visible: visible,
		GraphicsFileTransport: fileTransport,
		Config:                settings.config, ConfigWarning: settings.warning, Preferences: settings.preferences}
	hello.Selection = selection
	if err := c.writer.send(hello); err != nil {
		return nil, err
	}
	welcome, err := c.read()
	if err != nil {
		return nil, err
	}
	if welcome.Type == "error" {
		return nil, fmt.Errorf("%s", welcome.Reason)
	}
	if welcome.Type != "welcome" {
		return nil, fmt.Errorf("endpoint_generation_unsupported: no endpoint welcome")
	}
	available, err := endpoint.Negotiate(peer, welcome.Peer)
	if err != nil {
		return nil, err
	}
	if remote {
		for _, method := range []string{"visibility", "workspace_select"} {
			if !endpoint.Allows(available, endpoint.MachineGeneration, welcome.Methods, method) {
				return nil, fmt.Errorf("endpoint_action_unsupported: %s", method)
			}
		}
	}
	c.writer.available, c.writer.methods = available, welcome.Methods
	c.snapshots.GraphicsPatches = endpoint.HasGraphicsPatches(welcome.Peer)
	if ssh, ok := stream.(*sshEndpoint); ok {
		ssh.connected()
	}
	return c, nil
}

func (c *endpointConnection) read() (msg, error) {
	line, err := c.reader.ReadBytes('\n')
	if err != nil {
		return msg{}, err
	}
	var m msg
	if err := json.Unmarshal(line, &m); err != nil {
		return msg{}, fmt.Errorf("invalid endpoint message: %w", err)
	}
	if latency.Enabled && m.Type == "decisions" {
		var control struct {
			Decisions *endpoint.DecisionProjection `json:"decisions"`
		}
		if json.Unmarshal(line, &control) == nil && control.Decisions != nil {
			c.boot = control.Decisions.BootID
		}
	}
	m.traceBoot = c.boot
	m.traceBytes = len(line)
	if m.Type == "snapshot" {
		data, err := base64.StdEncoding.DecodeString(m.Data)
		if err != nil {
			return msg{}, fmt.Errorf("invalid snapshot: %w", err)
		}
		benchstage.Values("snapshot.received", len(line), len(data))
		in, err := c.snapshots.Decode(data)
		if err != nil {
			return msg{}, fmt.Errorf("invalid snapshot: %w", err)
		}
		if err := c.snapshots.PrepareGraphicsForDisplay(&in); err != nil {
			return msg{}, fmt.Errorf("invalid display graphics: %w", err)
		}
		m.snapshot = &in
		m.traceTextOnly = true
		hasRaster := false
		for pane, p := range in.Panes {
			for i, graphic := range p.Graphics {
				if graphic.Image.NativeID == 0 {
					hasRaster = true
				}
				if size, _ := c.snapshots.GraphicsPayloadSize(pane, i); size > 0 {
					m.traceTextOnly = false
				}
			}
		}
		if !hasRaster || len(in.GraphicsPatches) > 0 {
			m.traceTextOnly = false
		}
		m.Data = ""
		if key := c.snapshots.MissingGraphicsKey; key != nil {
			data, err := json.Marshal(struct {
				Key any `json:"key"`
			}{key})
			if err != nil {
				return msg{}, err
			}
			if err := c.enqueue(msg{Type: "control", Kind: endpoint.GraphicsPatchMiss, Data: string(data)}); err != nil {
				return msg{}, err
			}
		} else if len(in.GraphicsPatches) > 0 {
			if err := c.enqueue(msg{Type: "control", Kind: endpoint.GraphicsPatchAck, Data: strconv.FormatUint(in.SurfaceRevision, 10)}); err != nil {
				return msg{}, err
			}
		}
	}
	return m, nil
}

func (c *endpointConnection) Close() error { return c.stream.Close() }
