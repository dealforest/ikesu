package client

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"os"
	"reflect"
	"regexp"
	"strconv"
	"testing"
	"time"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/tui"
)

// A fish entering the lane through its right edge crosses the button first.
func checkKoiAtButton(t *testing.T, m *machineClient, button layout.Rect) {
	t.Helper()
	in := m.koiInput
	m.koiClock.Apply(&in, &m.sidebar, m.sidebar.ConnectionBlinkTime.Add(render.KoiInterval), tui.FossilExpiry())
	for _, fish := range render.AnimateKoi(m.koiScene, in).KoiScene.Mini {
		x := button.X + button.W - 1
		if fish.Lane.Contains(x, button.Y) && fish.X < float64(x+1) && fish.X+float64(fish.Rect.W) > float64(x) {
			return
		}
	}
	t.Fatalf("no koi crossing button: %+v mini=%+v", button, m.koiScene.Mini)
}

func TestKoiClockStopsWhenOffEmptyHiddenOrFull(t *testing.T) {
	for _, condition := range []string{"visible", "off", "empty", "hidden", "full", "blurred", "idle"} {
		state := model.New(t.TempDir(), 160, 45)
		state.SidebarVisible = true
		state.SidebarSize = 26
		state.RightSidebarSize = 30
		panes := map[int]*render.PaneSnap{1: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}}
		var cfg config.Config
		koi := condition != "off"
		cfg.UI.Koi = &koi
		switch condition {
		case "idle":
			panes[1].Status.Key = "idle"
		case "empty":
			panes = nil
		case "hidden":
			state.SidebarHidden = true
			state.SidebarVisible = false
			state.RightSidebarMode = "hidden"
		case "full":
			panes[1].Status.Key = "idle"
			for i := 0; i < 60; i++ {
				cfg.UI.Sidebar.Agents.Rows = append(cfg.UI.Sidebar.Agents.Rows, []config.SidebarToken{{Token: "agent"}})
			}
		}
		snapshot := render.Input{State: state, Panes: panes, SidebarConfig: cfg}
		file, err := os.CreateTemp(t.TempDir(), "output")
		if err != nil {
			t.Fatal(err)
		}
		defer file.Close()
		m := &machineClient{active: "local", order: []string{"local"}, out: file, size: tui.Winsize{Cols: 160, Rows: 45}, settings: &localSettings{config: &cfg}, endpoints: map[string]*managedEndpoint{"local": {snapshot: &snapshot, profile: machine.Profile{ID: "local", Enabled: true}}}}
		m.blurred = condition == "blurred"
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
		want := condition == "visible" || condition == "full" || condition == "idle"
		if got := !m.koiNext.IsZero(); got != want {
			t.Fatalf("%s clock=%t want=%t", condition, got, want)
		}
		if snapshot.Koi || snapshot.KoiTime != 0 {
			t.Fatal("server snapshot mutated")
		}
	}
}

func TestKoiDeadlineYieldsToTerminalFence(t *testing.T) {
	now := time.Date(2026, 10, 27, 0, 0, 0, 0, time.UTC)
	m := &machineClient{koiNext: now.Add(-time.Millisecond), paintQueued: true}
	if !m.outputFence.Written([]byte("\x1b_Ga=p,i=1;\x1b\\"), now) {
		t.Fatal("image fence missing")
	}
	if got := m.nextDeadline(); !got.Equal(now.Add(render.TerminalStatusWait)) {
		t.Fatalf("expired koi clock causes a busy loop: got=%s fence=%s", got, m.outputFence.Deadline())
	}
	m.outputFence.Accept([]byte("\x1b[0n"))
	m.paintQueued = false
	if got := m.nextDeadline(); !got.Equal(m.koiNext) {
		t.Fatal("reply did not restore decoration deadline")
	}
}

func TestKoiDecorationTickDoesNotComposeOrAcknowledge(t *testing.T) {
	state := model.New(t.TempDir(), 160, 45)
	state.SidebarVisible = true
	state.SidebarSize = 26
	state.RightSidebarSize = 30
	snapshot := render.Input{State: state, Panes: map[int]*render.PaneSnap{1: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}}}
	koi := true
	snapshot.SidebarConfig.UI.Koi = &koi
	file, err := os.CreateTemp(t.TempDir(), "output")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	m := &machineClient{active: "local", order: []string{"local"}, out: file, koiKitty: true, size: tui.Winsize{Cols: 160, Rows: 45, Xpixel: 1280, Ypixel: 720}, settings: &localSettings{}, endpoints: map[string]*managedEndpoint{"local": {snapshot: &snapshot, profile: machine.Profile{ID: "local", Enabled: true}}}}
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	// The first frame starts outside the pond; advance until its first crop
	// uploads a real image, then exercise the unchanged completion fence.
	timer := time.NewTimer(render.KoiInterval)
	<-timer.C
	if err := m.paintKoi(time.Now()); err != nil {
		t.Fatal(err)
	}
	beforeWait, err := file.Stat()
	if err != nil {
		t.Fatal(err)
	}
	// A real freshly uploaded frame already has a completion fence. Twenty
	// animation ticks must produce no writes or growing placement queue.
	for i := 0; i < 20; i++ {
		if err := m.paintKoi(time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	afterWait, err := file.Stat()
	if err != nil {
		t.Fatal(err)
	}
	if beforeWait.Size() != afterWait.Size() || !m.paintQueued {
		t.Fatal("waiting fence accumulated koi output")
	}
	m.outputFence.Accept([]byte("\x1b[0n"))
	m.paintQueued = false
	regions := m.regions
	scene := m.koiScene
	before := snapshot
	timer.Reset(render.KoiInterval)
	<-timer.C
	if err := m.paintKoi(time.Now()); err != nil {
		t.Fatal(err)
	}
	if m.regions != regions {
		t.Fatal("tick rebuilt hit regions")
	}
	if !reflect.DeepEqual(m.koiScene, scene) || !reflect.DeepEqual(snapshot, before) {
		t.Fatal("tick mutated UI/server state")
	}
	if snapshot.Koi || snapshot.KoiMotion != nil {
		t.Fatal("client clock escaped into snapshot")
	}
	// The ordinary framed cell mouse path consumes only the vacant pond.
	m.outputFence.Accept([]byte("\x1b[0n"))
	m.paintQueued = false
	x, y := scene.Pond.X+scene.Pond.W/2, scene.Pond.Y+scene.Pond.H/2
	if err := m.input(input.Event{Kind: input.KindMouseClick, Mouse: uv.Mouse{X: x, Y: y, Button: uv.MouseLeft}}); err != nil {
		t.Fatal(err)
	}
	check := m.koiInput
	m.koiClock.Apply(&check, nil, time.Now(), tui.FossilExpiry())
	if check.KoiRipple == nil || check.KoiRipple.X != float64(x)+.5 || check.KoiRipple.Y != float64(y)+.5 {
		t.Fatal("framed mouse missed pond")
	}
	if !m.suppressRelease {
		t.Fatal("pond release would escape to server")
	}
}

func TestKoiRev3PendingResizeHoldsDecorations(t *testing.T) {
	state := model.New(t.TempDir(), 160, 45)
	state.SidebarVisible = true
	state.SidebarSize = 26
	state.RightSidebarSize = 30
	snapshot := render.Input{State: state, Panes: map[int]*render.PaneSnap{1: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}}}
	koi := true
	snapshot.SidebarConfig.UI.Koi = &koi
	file, err := os.CreateTemp(t.TempDir(), "output")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	m := &machineClient{active: "local", order: []string{"local"}, out: file, koiKitty: true, size: tui.Winsize{Cols: 160, Rows: 45, Xpixel: 1280, Ypixel: 720}, settings: &localSettings{}, endpoints: map[string]*managedEndpoint{"local": {snapshot: &snapshot, profile: machine.Profile{ID: "local", Enabled: true}}}}
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	m.outputFence.Accept([]byte("\x1b[0n"))
	before, _ := file.Seek(0, 1)
	m.size = tui.Winsize{Cols: 140, Rows: 40, Xpixel: 1120, Ypixel: 640}
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	for i := 1; i <= 3; i++ {
		if err := m.paintKoi(time.Now().Add(time.Duration(i) * render.KoiInterval)); err != nil {
			t.Fatal(err)
		}
	}
	wire, _ := os.ReadFile(file.Name())
	if bytes.Contains(wire[before:], []byte("\x1b_G")) {
		t.Fatal("pending resize repositions koi using old pond")
	}
	snapshot.State.Cols, snapshot.State.Rows = 140, 40
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	if m.koiNext.IsZero() {
		t.Fatal("matching dimensions did not resume koi")
	}
}

func TestKoiRev3EmptyClicksNeverStartAnimation(t *testing.T) {
	for _, condition := range []string{"empty", "capacity", "jobs", "off"} {
		t.Run(condition, func(t *testing.T) {
			state := model.New(t.TempDir(), 160, 45)
			state.SidebarVisible = true
			state.SidebarSize = 26
			state.RightSidebarSize = 30
			var cfg config.Config
			koi := condition != "off"
			cfg.UI.Koi = &koi
			snapshot := render.Input{State: state, Panes: map[int]*render.PaneSnap{}, SidebarConfig: cfg}
			if condition != "empty" {
				snapshot.Panes[1] = &render.PaneSnap{Agent: "codex", Status: render.StatusGlyph{Key: "idle"}}
			}
			if condition == "capacity" {
				state.Rows = 6
			}
			if condition == "jobs" {
				snapshot.JobsPanel = true
			}
			file, err := os.CreateTemp(t.TempDir(), "output")
			if err != nil {
				t.Fatal(err)
			}
			defer file.Close()
			m := &machineClient{active: "local", order: []string{"local"}, out: file, size: tui.Winsize{Cols: state.Cols, Rows: state.Rows}, settings: &localSettings{config: &cfg}, endpoints: map[string]*managedEndpoint{"local": {snapshot: &snapshot, profile: machine.Profile{ID: "local", Enabled: true}}}}
			if err := m.paint(); err != nil {
				t.Fatal(err)
			}
			if len(m.koiScene.Fish) != 0 {
				t.Fatal("ineligible fixture unexpectedly contains fish", condition, m.koiScene.Pond)
			}
			r := m.koiScene.Pond
			x, y := r.X+r.W/2, r.Y+r.H/2
			if err := m.input(input.Event{Kind: input.KindMouseClick, Mouse: uv.Mouse{X: x, Y: y, Button: uv.MouseLeft}}); err != nil {
				t.Fatal(err)
			}
			check := m.koiInput
			m.koiClock.Apply(&check, nil, time.Now(), tui.FossilExpiry())
			if check.KoiRipple != nil || !m.koiNext.IsZero() {
				t.Fatalf("ineligible click started ripple/deadline %s ripple=%+v deadline=%v scene=%+v", condition, check.KoiRipple, m.koiNext, m.koiScene)
			}
		})
	}
}

func TestKoiOctantTickSchedulesFutureDeadline(t *testing.T) {
	m, _ := koiRev3Client(t)
	m.outputFence.Accept([]byte("\x1b[0n"))
	m.paintQueued = false
	m.koiKitty = false
	m.koiInput.KoiKitty = false
	now := time.Now()
	m.koiNext = now.Add(-time.Millisecond)
	if err := m.paintKoi(now); err != nil {
		t.Fatal(err)
	}
	if !m.koiNext.After(now) {
		t.Fatal("expired koi deadline starves reconnect timers", m.koiNext, now)
	}
}

func TestJobsSnapshotPaintDoesNotReplaceMiniKoi(t *testing.T) {
	for _, multi := range []bool{false, true} {
		t.Run(fmt.Sprintf("multi=%t", multi), func(t *testing.T) {
			enabled := true
			var cfg config.Config
			cfg.Theme.Custom = map[string]string{"panel_bg": "transparent"}
			cfg.UI.Koi, cfg.UI.TransparentSidebarCards = &enabled, true
			snapshot := func() *render.Input {
				state := model.New(t.TempDir(), 160, 45)
				state.SidebarVisible, state.SidebarSize, state.RightSidebarSize = true, 26, 30
				return &render.Input{State: state, SidebarConfig: cfg, ServerUI: true,
					Panes: map[int]*render.PaneSnap{1: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}},
					Jobs:  []render.JobRow{{Label: "timer", Status: "running", Elapsed: "1s"}}}
			}
			file, err := os.CreateTemp(t.TempDir(), "output")
			if err != nil {
				t.Fatal(err)
			}
			defer file.Close()
			m := &machineClient{active: "local", order: []string{"local"}, out: file, koiKitty: true,
				size: tui.Winsize{Cols: 160, Rows: 45, Xpixel: 1280, Ypixel: 720}, settings: &localSettings{},
				endpoints: map[string]*managedEndpoint{"local": {snapshot: snapshot(), profile: machine.Profile{ID: "local", Enabled: true}}}}
			if multi {
				m.order = append(m.order, "remote")
				m.endpoints["remote"] = &managedEndpoint{snapshot: snapshot(), profile: machine.Profile{ID: "remote", Enabled: true}}
			}
			if err := m.paint(); err != nil {
				t.Fatal(err)
			}
			now := time.Now()
			for i := 1; i <= 3; i++ {
				if err := m.paintKoi(now.Add(time.Duration(i) * render.KoiInterval)); err != nil {
					t.Fatal(err)
				}
				m.outputFence.Accept([]byte("\x1b[0n"))
			}
			if len(m.koiScene.Fish) == 0 || len(m.koiScene.Mini) == 0 {
				t.Fatal("fixture must include both kinds of koi")
			}
			updatedSnapshot := func(id, elapsed string, jobs bool) {
				t.Helper()
				next := *m.endpoints[id].snapshot
				next.JobsPanel = jobs
				next.Jobs = append([]render.JobRow(nil), next.Jobs...)
				next.Jobs[0].Elapsed = elapsed
				if _, done := m.event(endpointEvent{id: id, message: msg{Type: "snapshot", snapshot: &next}}); done {
					t.Fatal("client ended on snapshot")
				}
			}
			offset := func() int64 {
				t.Helper()
				n, err := file.Seek(0, 1)
				if err != nil {
					t.Fatal(err)
				}
				return n
			}
			since := func(at int64) []byte {
				t.Helper()
				data, err := os.ReadFile(file.Name())
				if err != nil {
					t.Fatal(err)
				}
				return data[at:]
			}
			at := offset()
			updatedSnapshot("local", "1s", true)
			if data := since(at); !bytes.Contains(data, []byte("a=d,")) || bytes.Contains(data, []byte("a=p,")) {
				t.Fatal("opening Jobs did not delete just the right koi")
			}
			at = offset()
			updatedSnapshot("local", "2s", true)
			if multi {
				updatedSnapshot("remote", "3s", false)
				updatedSnapshot("remote", "4s", true)
			}
			if data := since(at); bytes.Contains(data, []byte("\x1b_G")) {
				t.Fatal("elapsed-time snapshot changed graphics")
			}
			if multi {
				m.active = "remote"
				if err := m.paint(); err != nil {
					t.Fatal(err)
				}
			}
			if !m.koiInput.JobsPanel || len(m.koiScene.Fish) != 0 {
				t.Fatal("Jobs view has a right koi after repaint")
			}
			at = offset()
			if err := m.paintKoi(now.Add(5 * render.KoiInterval)); err != nil {
				t.Fatal(err)
			}
			for _, match := range regexp.MustCompile("\x1b\\[[0-9]+;([0-9]+)H\x1b_Ga=p,").FindAllSubmatch(since(at), -1) {
				x, _ := strconv.Atoi(string(match[1]))
				if x > m.koiScene.Pond.X {
					t.Fatal("decoration tick restored a right koi in Jobs")
				}
			}
		})
	}
}

func TestKoiCellSizeEventNotClobberedByPaddedWinsizeOrPixelSizeEvent(t *testing.T) {
	actualCW, actualCH := 14, 28
	cols, rows := 160, 40
	xp, yp := cols*actualCW, rows*actualCH+80 // +80px vertical padding => yp/rows = 30 != 28
	state := model.New(t.TempDir(), cols, rows)
	state.SidebarVisible = true
	state.SidebarSize = 26
	state.RightSidebarSize = 30
	snapshot := render.Input{State: state, Panes: map[int]*render.PaneSnap{1: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}}}
	koi := true
	snapshot.SidebarConfig.UI.Koi = &koi
	file, err := os.CreateTemp(t.TempDir(), "output")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	m := &machineClient{
		active: "local", order: []string{"local"}, out: file, koiKitty: true,
		size:      tui.Winsize{Cols: cols, Rows: rows, Xpixel: xp, Ypixel: yp},
		settings:  &localSettings{},
		endpoints: map[string]*managedEndpoint{"local": {snapshot: &snapshot, profile: machine.Profile{ID: "local", Enabled: true}}},
	}
	m.mouse.Report(uv.CellSizeEvent{Width: actualCW, Height: actualCH}, m.size)
	m.mouse.Report(uv.PixelSizeEvent{Width: xp, Height: yp}, m.size)
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	if m.koiInput.KoiCellW != actualCW || m.koiInput.KoiCellH != actualCH {
		t.Fatalf("cell geometry clobbered: got %dx%d want %dx%d", m.koiInput.KoiCellW, m.koiInput.KoiCellH, actualCW, actualCH)
	}
	offsetYRe := regexp.MustCompile(`,Y=(\d+)`)
	now := time.Now()
	for tick := 1; tick <= 120; tick++ {
		m.outputFence.Accept([]byte("\x1b[0n"))
		m.paintQueued = false
		before, _ := file.Seek(0, 1)
		if err := m.paintKoi(now.Add(time.Duration(tick) * render.KoiInterval)); err != nil {
			t.Fatal(err)
		}
		wire, err := os.ReadFile(file.Name())
		if err != nil {
			t.Fatal(err)
		}
		for _, match := range offsetYRe.FindAllSubmatch(wire[before:], -1) {
			offY, _ := strconv.Atoi(string(match[1]))
			if offY >= actualCH {
				t.Fatalf("tick=%d emitted OffsetY=%d >= actual cellH=%d", tick, offY, actualCH)
			}
		}
	}
	// An explicit SIGWINCH resize still updates cell geometry.
	m.mouse.Resize(tui.Winsize{Cols: cols, Rows: rows, Xpixel: cols * 15, Ypixel: rows * 30})
	if m.mouse.cellW != 15 || m.mouse.cellH != 30 {
		t.Fatalf("resize did not update cell geometry: %dx%d", m.mouse.cellW, m.mouse.cellH)
	}
}

func TestKoiResizeRequeriesCellSizeAndAppliesReply(t *testing.T) {
	actualCW, actualCH := 14, 28
	cols, rows := 160, 40
	state := model.New(t.TempDir(), cols, rows)
	state.SidebarVisible = true
	state.SidebarSize = 26
	state.RightSidebarSize = 30
	snapshot := render.Input{State: state, Panes: map[int]*render.PaneSnap{1: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}}}
	koi := true
	snapshot.SidebarConfig.UI.Koi = &koi
	file, err := os.CreateTemp(t.TempDir(), "output")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	m := &machineClient{
		active: "local", order: []string{"local"}, out: file, koiKitty: true,
		size:      tui.Winsize{Cols: cols, Rows: rows, Xpixel: cols * actualCW, Ypixel: rows*actualCH + 80},
		settings:  &localSettings{},
		endpoints: map[string]*managedEndpoint{"local": {snapshot: &snapshot, profile: machine.Profile{ID: "local", Enabled: true}}},
	}
	m.mouse.Report(uv.CellSizeEvent{Width: actualCW, Height: actualCH}, m.size)
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	m.outputFence.Accept([]byte("\x1b[0n"))
	if m.koiInput.KoiCellW != 14 || m.koiInput.KoiCellH != 28 {
		t.Fatalf("initial cell size=%dx%d want 14x28", m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}

	var framer input.Framer
	feedRaw := func(raw string) {
		t.Helper()
		for _, ev := range framer.Push([]byte(raw)) {
			if err := m.input(ev); err != nil {
				t.Fatal(err)
			}
		}
	}
	offset := func() int64 {
		n, err := file.Seek(0, 1)
		if err != nil {
			t.Fatal(err)
		}
		return n
	}
	writtenSince := func(at int64) []byte {
		data, err := os.ReadFile(file.Name())
		if err != nil {
			t.Fatal(err)
		}
		return data[at:]
	}

	// (1) Window resize with padding (same font): fallback to 14x30 until 16t reply, then restore 14x28.
	at := offset()
	winSize := tui.Winsize{Cols: 140, Rows: 35, Xpixel: 140 * 14, Ypixel: 35*28 + 70}
	if err := m.handleResize(winSize); err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(writtenSince(at), []byte("\x1b[16t")) {
		t.Fatal("handleResize did not query CSI 16t")
	}
	if m.mouse.cellW != 14 || m.mouse.cellH != 30 {
		t.Fatalf("fallback before 16t reply=%dx%d want 14x30", m.mouse.cellW, m.mouse.cellH)
	}
	feedRaw("\x1b[6;28;14t")
	if m.mouse.cellW != 14 || m.mouse.cellH != 28 || m.koiInput.KoiCellW != 14 || m.koiInput.KoiCellH != 28 {
		t.Fatalf("16t reply did not restore exact cell size: mouse=%dx%d koi=%dx%d", m.mouse.cellW, m.mouse.cellH, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}
	snapshot.State.Cols, snapshot.State.Rows = 140, 35
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	if m.koiInput.KoiCellW != 14 || m.koiInput.KoiCellH != 28 {
		t.Fatalf("paint after resize clobbered 16t cell size: %dx%d", m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}
	offsetYRe := regexp.MustCompile(`,Y=(\d+)`)
	now := time.Now()
	for tick := 1; tick <= 60; tick++ {
		m.outputFence.Accept([]byte("\x1b[0n"))
		m.paintQueued = false
		pos := offset()
		if err := m.paintKoi(now.Add(time.Duration(tick) * render.KoiInterval)); err != nil {
			t.Fatal(err)
		}
		for _, match := range offsetYRe.FindAllSubmatch(writtenSince(pos), -1) {
			offY, _ := strconv.Atoi(string(match[1]))
			if offY >= 28 {
				t.Fatalf("tick=%d emitted OffsetY=%d >= 28 after resize+16t", tick, offY)
			}
		}
	}

	// (2) Font size change: resize re-queries 16t and applies new exact 16x32.
	at = offset()
	fontSize := tui.Winsize{Cols: 120, Rows: 30, Xpixel: 120 * 16, Ypixel: 30*32 + 60}
	if err := m.handleResize(fontSize); err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(writtenSince(at), []byte("\x1b[16t")) {
		t.Fatal("font resize did not query CSI 16t")
	}
	if m.mouse.cellW != 16 || m.mouse.cellH != 34 {
		t.Fatalf("fallback before font 16t reply=%dx%d want 16x34", m.mouse.cellW, m.mouse.cellH)
	}
	feedRaw("\x1b[6;32;16t")
	if m.mouse.cellW != 16 || m.mouse.cellH != 32 || m.koiInput.KoiCellW != 16 || m.koiInput.KoiCellH != 32 {
		t.Fatalf("16t reply did not apply new font size: mouse=%dx%d koi=%dx%d", m.mouse.cellW, m.mouse.cellH, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}
	snapshot.State.Cols, snapshot.State.Rows = 120, 30
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	if m.koiInput.KoiCellW != 16 || m.koiInput.KoiCellH != 32 {
		t.Fatalf("paint after font resize lost new cell size: %dx%d", m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}
}

func TestKoiClientResizeInvalidatesStaleExactAcrossZeroPartialAndLate14t(t *testing.T) {
	cols, rows := 80, 32
	state := model.New(t.TempDir(), cols, rows)
	state.SidebarVisible = true
	state.SidebarSize = 26
	state.RightSidebarSize = 30
	snapshot := render.Input{State: state, Panes: map[int]*render.PaneSnap{1: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}}}
	koi := true
	snapshot.SidebarConfig.UI.Koi = &koi
	file, err := os.CreateTemp(t.TempDir(), "output")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	m := &machineClient{
		active: "local", order: []string{"local"}, out: file, koiKitty: true,
		size:      tui.Winsize{Cols: cols, Rows: rows, Xpixel: cols * 10, Ypixel: rows * 20},
		settings:  &localSettings{},
		endpoints: map[string]*managedEndpoint{"local": {snapshot: &snapshot, profile: machine.Profile{ID: "local", Enabled: true}}},
	}
	var framer input.Framer
	feedRaw := func(raw string) {
		t.Helper()
		for _, ev := range framer.Push([]byte(raw)) {
			if err := m.input(ev); err != nil {
				t.Fatal(err)
			}
		}
	}
	paintNow := func() {
		t.Helper()
		m.outputFence.Accept([]byte("\x1b[0n"))
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
	}

	feedRaw("\x1b[6;28;14t")
	paintNow()
	if m.mouse.cellW != 14 || m.mouse.cellH != 28 || !m.mouse.cellExact {
		t.Fatalf("initial exact=%dx%d exact=%t want 14x28 true", m.mouse.cellW, m.mouse.cellH, m.mouse.cellExact)
	}

	// Zero-pixel resize drops cellExact immediately, retains rough cell size, queries 16t+14t, then uses late 14t.
	offset := func() int {
		info, err := file.Stat()
		if err != nil {
			t.Fatal(err)
		}
		return int(info.Size())
	}
	writtenSince := func(at int) []byte {
		data, err := os.ReadFile(file.Name())
		if err != nil {
			t.Fatal(err)
		}
		return data[at:]
	}
	at := offset()
	if err := m.handleResize(tui.Winsize{Cols: cols, Rows: rows, Xpixel: 0, Ypixel: 0}); err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(writtenSince(at), []byte("\x1b[16t\x1b[14t")) {
		t.Fatalf("zero resize did not query 16t+14t: %q", writtenSince(at))
	}
	if m.mouse.cellW != 14 || m.mouse.cellH != 28 || m.mouse.cellExact || m.koiInput.KoiCellW != 14 || m.koiInput.KoiCellH != 28 {
		t.Fatalf("zero resize state: mouse=%dx%d exact=%t koi=%dx%d want 14x28 false", m.mouse.cellW, m.mouse.cellH, m.mouse.cellExact, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}
	feedRaw("\x1b[4;640;1280t")
	paintNow()
	if m.mouse.cellW != 16 || m.mouse.cellH != 20 || m.mouse.cellExact || m.koiInput.KoiCellW != 16 || m.koiInput.KoiCellH != 20 {
		t.Fatalf("late 14t after zero resize: mouse=%dx%d exact=%t koi=%dx%d want 16x20 false", m.mouse.cellW, m.mouse.cellH, m.mouse.cellExact, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}

	// Missing Y axis drops cellExact and updates X from winsize while keeping rough Y, then uses late 14t.
	feedRaw("\x1b[6;28;14t")
	if err := m.handleResize(tui.Winsize{Cols: cols, Rows: rows, Xpixel: cols * 12, Ypixel: 0}); err != nil {
		t.Fatal(err)
	}
	if m.mouse.cellW != 12 || m.mouse.cellH != 28 || m.mouse.cellExact || m.koiInput.KoiCellW != 12 || m.koiInput.KoiCellH != 28 {
		t.Fatalf("partial-X resize state: mouse=%dx%d exact=%t koi=%dx%d want 12x28 false", m.mouse.cellW, m.mouse.cellH, m.mouse.cellExact, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}
	feedRaw("\x1b[4;640;960t")
	paintNow()
	if m.mouse.cellW != 12 || m.mouse.cellH != 20 || m.koiInput.KoiCellW != 12 || m.koiInput.KoiCellH != 20 {
		t.Fatalf("late 14t after partial-X resize: mouse=%dx%d koi=%dx%d want 12x20", m.mouse.cellW, m.mouse.cellH, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}

	// Missing X axis drops cellExact and updates Y from winsize while keeping rough X, then uses late 14t.
	feedRaw("\x1b[6;28;14t")
	if err := m.handleResize(tui.Winsize{Cols: cols, Rows: rows, Xpixel: 0, Ypixel: rows * 22}); err != nil {
		t.Fatal(err)
	}
	if m.mouse.cellW != 14 || m.mouse.cellH != 22 || m.mouse.cellExact || m.koiInput.KoiCellW != 14 || m.koiInput.KoiCellH != 22 {
		t.Fatalf("partial-Y resize state: mouse=%dx%d exact=%t koi=%dx%d want 14x22 false", m.mouse.cellW, m.mouse.cellH, m.mouse.cellExact, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}
	feedRaw("\x1b[4;704;800t")
	paintNow()
	if m.mouse.cellW != 10 || m.mouse.cellH != 22 || m.koiInput.KoiCellW != 10 || m.koiInput.KoiCellH != 22 {
		t.Fatalf("late 14t after partial-Y resize: mouse=%dx%d koi=%dx%d want 10x22", m.mouse.cellW, m.mouse.cellH, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}
}

func TestKoiIdleDialogDoesNotSwallowCellSizeReport(t *testing.T) {
	cols, rows := 160, 40
	state := model.New(t.TempDir(), cols, rows)
	state.SidebarVisible = true
	state.SidebarSize = 26
	state.RightSidebarSize = 30
	snapshot := render.Input{State: state, Panes: map[int]*render.PaneSnap{1: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}}}
	koi := true
	snapshot.SidebarConfig.UI.Koi = &koi
	file, err := os.CreateTemp(t.TempDir(), "output")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	peer := endpoint.Current()
	conn := &endpointConnection{writer: &writer{available: peer.Generation, methods: peer.Methods}, wake: make(chan struct{}, 1)}
	m := &machineClient{
		active: "local", order: []string{"local"}, out: file, koiKitty: true,
		size:      tui.Winsize{Cols: cols, Rows: rows, Xpixel: cols * 10, Ypixel: rows * 20},
		settings:  &localSettings{},
		endpoints: map[string]*managedEndpoint{"local": {snapshot: &snapshot, connection: conn, profile: machine.Profile{ID: "local", Enabled: true}}},
	}
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	m.outputFence.Accept([]byte("\x1b[0n"))
	m.idle = &idleDialog{pending: map[string]int{}, status: map[string]string{}, loading: true}

	// Simulate resize while idle dialog is open, followed by CSI 16t reply.
	if err := m.handleResize(tui.Winsize{Cols: 140, Rows: 35, Xpixel: 140 * 14, Ypixel: 35*28 + 70}); err != nil {
		t.Fatal(err)
	}
	if m.mouse.cellW != 14 || m.mouse.cellH != 30 {
		t.Fatalf("fallback cell size while idle open=%dx%d want 14x30", m.mouse.cellW, m.mouse.cellH)
	}
	var framer input.Framer
	for _, ev := range framer.Push([]byte("\x1b[6;28;14t")) {
		if err := m.input(ev); err != nil {
			t.Fatal(err)
		}
	}
	if m.mouse.cellW != 14 || m.mouse.cellH != 28 || !m.mouse.cellExact {
		t.Fatalf("16t report ignored while idle dialog open: mouse=%dx%d exact=%t", m.mouse.cellW, m.mouse.cellH, m.mouse.cellExact)
	}
	if m.koiInput.KoiCellW != 14 || m.koiInput.KoiCellH != 28 {
		t.Fatalf("koi cell size not updated while idle dialog open: %dx%d", m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}

	conn.queueMu.Lock()
	var forwarded bytes.Buffer
	for _, item := range conn.queue {
		if item.Type == "input" {
			decoded, err := base64.StdEncoding.DecodeString(item.Data)
			if err != nil {
				t.Fatal(err)
			}
			forwarded.Write(decoded)
		}
	}
	conn.queueMu.Unlock()
	if !bytes.Contains(forwarded.Bytes(), []byte("\x1b[6;28;14t")) {
		t.Fatalf("16t report was not forwarded to Viewer while idle dialog open: %q", forwarded.String())
	}

	// Close idle dialog with Escape and ensure exact cell size persists on paint.
	if err := m.input(input.Event{Kind: input.KindKey, Key: uv.Key{Code: uv.KeyEscape}}); err != nil {
		t.Fatal(err)
	}
	if m.idle != nil {
		t.Fatal("idle dialog did not close on Escape")
	}
	m.outputFence.Accept([]byte("\x1b[0n"))
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	if m.mouse.cellW != 14 || m.mouse.cellH != 28 || m.koiInput.KoiCellW != 14 || m.koiInput.KoiCellH != 28 {
		t.Fatalf("cell size lost after closing idle dialog: mouse=%dx%d koi=%dx%d", m.mouse.cellW, m.mouse.cellH, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}
}

func TestKoiClientPixelMouseZeroCellDropsAndResumes(t *testing.T) {
	cols, rows := 80, 32
	state := model.New(t.TempDir(), cols, rows)
	state.SidebarVisible = true
	state.SidebarSize = 26
	snapshot := render.Input{State: state, Panes: map[int]*render.PaneSnap{1: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}}}
	file, err := os.CreateTemp(t.TempDir(), "output")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	peer := endpoint.Current()
	conn := &endpointConnection{writer: &writer{available: peer.Generation, methods: peer.Methods}, wake: make(chan struct{}, 1)}
	m := &machineClient{
		active: "local", order: []string{"local"}, out: file, koiKitty: true,
		size:      tui.Winsize{Cols: cols, Rows: rows, Xpixel: 0, Ypixel: 0},
		settings:  &localSettings{},
		endpoints: map[string]*managedEndpoint{"local": {snapshot: &snapshot, connection: conn, profile: machine.Profile{ID: "local", Enabled: true}}},
	}
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	m.outputFence.Accept([]byte("\x1b[0n"))
	m.endpoints["local"].mouse.pixel = true
	m.mouse.Written([]byte("\x1b[?1016h"))
	conn.queueMu.Lock()
	conn.queue = nil
	conn.queueMu.Unlock()

	var framer input.Framer
	click := framer.Push([]byte("\x1b[<0;280;140M"))[0]
	drag := framer.Push([]byte("\x1b[<32;310;140M"))[0]
	for _, partial := range [][2]int{{0, 0}, {14, 0}, {0, 28}} {
		m.mouse.cellW, m.mouse.cellH = partial[0], partial[1]
		if _, ok := m.mouse.CellEvent(click, m.size); ok {
			t.Fatalf("CellEvent accepted click with partial/zero cell %dx%d", partial[0], partial[1])
		}
		if err := m.input(click); err != nil {
			t.Fatal(err)
		}
		if err := m.input(drag); err != nil {
			t.Fatal(err)
		}
	}
	conn.queueMu.Lock()
	inputMsgs := 0
	for _, item := range conn.queue {
		if item.Type == "input" {
			inputMsgs++
		}
	}
	conn.queueMu.Unlock()
	if inputMsgs != 0 {
		t.Fatalf("zero-cell pixel mouse was delivered to endpoint (%d input messages)", inputMsgs)
	}

	// Restore cell size via 16t and verify click converts and forwards cleanly; resize with 0px retains rough cell size.
	for _, ev := range framer.Push([]byte("\x1b[6;28;14t")) {
		if err := m.input(ev); err != nil {
			t.Fatal(err)
		}
	}
	if err := m.handleResize(tui.Winsize{Cols: cols, Rows: rows, Xpixel: 0, Ypixel: 0}); err != nil {
		t.Fatal(err)
	}
	cellEv, ok := m.mouse.CellEvent(click, m.size)
	if !ok || cellEv.Mouse.X != 279/14 || cellEv.Mouse.Y != 139/28 {
		t.Fatalf("post-resize click conversion failed: ok=%t pos=%d,%d", ok, cellEv.Mouse.X, cellEv.Mouse.Y)
	}
	if err := m.input(click); err != nil {
		t.Fatal(err)
	}
}

func TestKoiClient14tOnlyResizeRestoresKittyGraphics(t *testing.T) {
	cols, rows := 80, 40
	state := model.New(t.TempDir(), cols, rows)
	state.SidebarVisible = true
	state.SidebarSize = 26
	state.RightSidebarSize = 30
	snapshot := render.Input{State: state, Panes: map[int]*render.PaneSnap{1: {Agent: "codex", Status: render.StatusGlyph{Key: "working"}}}}
	koi := true
	snapshot.SidebarConfig.UI.Koi = &koi
	file, err := os.CreateTemp(t.TempDir(), "output")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	m := &machineClient{
		active: "local", order: []string{"local"}, out: file, koiKitty: true,
		size:      tui.Winsize{Cols: cols, Rows: rows, Xpixel: 0, Ypixel: 0},
		settings:  &localSettings{},
		endpoints: map[string]*managedEndpoint{"local": {snapshot: &snapshot, profile: machine.Profile{ID: "local", Enabled: true}}},
	}
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	if m.koiInput.KoiKitty {
		t.Fatal("expected KoiKitty=false when cell size is 0x0")
	}

	var framer input.Framer
	feedRaw := func(raw string) {
		t.Helper()
		for _, ev := range framer.Push([]byte(raw)) {
			if err := m.input(ev); err != nil {
				t.Fatal(err)
			}
		}
	}
	paintNow := func() {
		t.Helper()
		m.outputFence.Accept([]byte("\x1b[0n"))
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
	}

	// Zero-pixel resize queries both 16t and 14t; terminal answering only 14t restores KoiKitty=true.
	info, err := file.Stat()
	if err != nil {
		t.Fatal(err)
	}
	at := int(info.Size())
	if err := m.handleResize(tui.Winsize{Cols: cols, Rows: rows, Xpixel: 0, Ypixel: 0}); err != nil {
		t.Fatal(err)
	}
	wire, err := os.ReadFile(file.Name())
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(wire[at:], []byte("\x1b[16t\x1b[14t")) {
		t.Fatalf("handleResize did not query 16t+14t: %q", wire[at:])
	}
	feedRaw("\x1b[4;800;1200t") // 1200/80=15, 800/40=20
	paintNow()
	if !m.koiInput.KoiKitty || m.koiInput.KoiCellW != 15 || m.koiInput.KoiCellH != 20 {
		t.Fatalf("14t-only reply did not restore KoiKitty graphics: kitty=%t cell=%dx%d", m.koiInput.KoiKitty, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}

	// Subsequent 0px resize keeps KoiKitty active with rough 15x20 until new 14t updates it, while 16t takes precedence.
	if err := m.handleResize(tui.Winsize{Cols: cols, Rows: rows, Xpixel: 0, Ypixel: 0}); err != nil {
		t.Fatal(err)
	}
	paintNow()
	if !m.koiInput.KoiKitty || m.koiInput.KoiCellW != 15 || m.koiInput.KoiCellH != 20 {
		t.Fatalf("0px resize lost KoiKitty or rough size: kitty=%t cell=%dx%d", m.koiInput.KoiKitty, m.koiInput.KoiCellW, m.koiInput.KoiCellH)
	}
	feedRaw("\x1b[6;28;14t\x1b[4;800;1200t")
	paintNow()
	if m.koiInput.KoiCellW != 14 || m.koiInput.KoiCellH != 28 || !m.mouse.cellExact {
		t.Fatalf("16t did not take precedence over 14t: cell=%dx%d exact=%t", m.koiInput.KoiCellW, m.koiInput.KoiCellH, m.mouse.cellExact)
	}
}
