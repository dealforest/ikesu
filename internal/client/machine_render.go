package client

import (
	"cmp"
	"fmt"
	"reflect"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/benchstage"
	"github.com/kazuph/ikesu/internal/cellwidth"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/tui"
)

func (m *machineClient) displayMachineOrder() []string {
	if len(m.order) < 2 {
		return m.order
	}
	// Start from the catalog order on every call to preserve it within each tier.
	order := slices.Clone(m.order)
	rank := func(id string) int {
		if id == "local" {
			return 0
		}
		if e := m.endpoints[id]; e != nil {
			switch {
			case e.status == "online" && e.connection != nil:
				return 1
			case e.status == "disconnected":
				return 3
			}
		}
		return 2
	}
	slices.SortStableFunc(order, func(a, b string) int { return cmp.Compare(rank(a), rank(b)) })
	return order
}

func (e *managedEndpoint) machineGroup(id string) render.MachineGroup {
	input := e.snapshot
	if !e.profile.Enabled || id != "local" && e.snapshotAttempt != e.attempt {
		input = nil
	}
	return render.MachineGroup{
		ID: id, Label: e.profile.Label, Status: e.status, Reason: machineDisplayReason(e), Input: input,
		InputStalled:          e.connection != nil && e.connection.inputStalled(),
		ConnectFailed:         e.connectFailed,
		AwaitingSnapshot:      e.snapshotAttempt != e.attempt,
		DisconnectedKoiSpaces: e.disconnectedKoiSpaces,
	}
}

func (m *machineClient) paint() error {
	defer benchstage.Span("client.paint")()
	if m.inputBatch || m.outputFence.Waiting(time.Now()) {
		m.paintQueued = true
		return nil
	}
	m.paintQueued = false
	e := m.endpoints[m.active]
	if e.snapshot == nil {
		return nil
	}
	if err := m.syncKeyboardOutput(e); err != nil {
		return err
	}
	if err := m.setMouseMode(e.mouse.pixel); err != nil {
		return err
	}
	in := *e.snapshot
	in.LegacySidebarControls = e.connection != nil && legacySidebarControls(e.connection.writer)
	in.SidebarMenuRight = e.connection != nil && sidebarMenuRight(e.connection.writer)
	in.Koi = true
	if m.settings != nil && m.settings.config != nil {
		in.Koi = m.settings.config.KoiEnabled()
	}
	in.KoiKitty = m.koiKitty
	in.LocalFileLinks = m.active == "local"
	if m.active == "local" {
		in.BrowserPlaying = m.playing
		in.BrowserOpen, in.BrowserOpenTabs = m.browserSpaces, m.browserTabs
	}
	m.mouse.Geometry(m.size)
	in.KoiCellW, in.KoiCellH = m.mouse.cellW, m.mouse.cellH
	if in.KoiCellW <= 0 || in.KoiCellH <= 0 {
		in.KoiKitty = false
	}
	in, nativePaint, err := m.nativePaintInput(in)
	if err != nil {
		return err
	}
	if err := m.inputSource.Prefix(in.Prefix, in.SidebarConfig.Experimental.SwitchASCIIInputSourceInPrefix); err != nil {
		m.notify("input source: " + err.Error())
	}
	m.applyMachineSidebarStyle(&in)
	if m.forms != nil {
		m.forms.Overlay(&in)
	}
	if m.idle != nil {
		in.Dialog, in.Menu = m.idle.dialog(m.size.Cols), nil
	}
	if m.prune != nil {
		in.Dialog, in.Menu = m.prune.dialog.Render(m.pruneArea()), nil
	}
	if m.active != "local" {
		if local := m.endpoints["local"]; local != nil && local.snapshot != nil && local.snapshot.Toast != nil &&
			strings.HasPrefix(local.snapshot.Toast.Title, api.UpgradeJobLabel+" ") {
			in.Toast = local.snapshot.Toast
		}
	}
	if m.idleToast != "" {
		in.Toast = &render.Toast{Title: m.idleToast}
	}
	if m.machineToast != nil {
		in.Toast = m.machineToast
	}
	if m.approvalCanOpen(e) {
		focused := fmt.Sprintf("p%d", e.snapshot.State.FocusedPane())
		e.guardApproval.focus(focused)
		e.guardApproval.autoOpen(focused, time.Now(), e.approvalInput[focused])
	} else {
		// Not the user's choice: the view opens again when the terminal is
		// focused and nothing covers it.
		e.guardApproval.hide()
		if e.snapshot.State != nil {
			e.guardApproval.pane = fmt.Sprintf("p%d", e.snapshot.State.FocusedPane())
		}
	}
	e.guardApproval.overlay(&in)
	runawayToast, runawayDialog := m.overlayRunaway(&in)
	m.sidebar.PaneStatus = nil
	m.sidebar.PaneStatusInline = e.connection != nil && e.connection.inputStalled()
	if e.connection == nil {
		m.sidebar.PaneStatus = []string{e.profile.Label + ": " + e.status, machineDisplayReason(e), "手元のspaceは使える"}
	} else if m.sidebar.PaneStatusInline {
		m.sidebar.PaneStatus = []string{machineDisplayReason(e)}
	}
	m.sidebar.KeyFocus = m.headingFocus
	var panelHints map[string]string
	m.sidebar.CommandHints, panelHints = m.commandHints()
	m.sidebar.Groups = m.sidebar.Groups[:0]
	m.sidebar.Active = m.active
	m.sidebar.Oyagoi = nil
	if m.oyagoi != nil {
		m.sidebar.Oyagoi = m.oyagoiForSidebar()
	}
	m.sidebar.DropMachine, m.sidebar.DropIndex = "", nil
	m.sidebar.DropSection, m.sidebar.DropSourceSection = "", ""
	if m.drag != nil && m.drag.started {
		m.sidebar.DropMachine, m.sidebar.DropSection, m.sidebar.DropSourceSection = m.drag.id, m.drag.targetSection, m.drag.section
		if m.drag.drop >= 0 {
			m.sidebar.DropIndex = &m.drag.drop
		}
	}
	for _, id := range m.displayMachineOrder() {
		group := m.endpoints[id].machineGroup(id)
		group.Resources = m.resourcesShown(m.endpoints[id], time.Now())
		if id == "local" && group.Input != nil && (len(m.playing) > 0 || len(m.browserSpaces) > 0) {
			local := *group.Input
			local.BrowserPlaying = m.playing
			local.BrowserOpen = m.browserSpaces
			group.Input = &local
		}
		m.sidebar.Groups = append(m.sidebar.Groups, group)
	}
	m.requestResources()
	m.sidebar.ConnectionBlinkTime = time.Now()
	m.koiClock.ApplyFrame(&in, m.koiInput, &m.sidebar, m.sidebar.ConnectionBlinkTime, tui.FossilExpiry())

	var composed *render.Output
	if len(m.sidebar.Groups) == 1 && e.connection != nil && m.sidebar.Oyagoi == nil {
		composed = m.composer.ComposeClient(in, nil, m.clientVersion, m.notice != "")
		m.sidebar.Hits = m.sidebar.Hits[:0]
	} else {
		// The client draws the sidebars. A heading the client holds is the
		// one shown; with none, a plugin focus the server set (prefix+j, or
		// ⌘J passed on while receipts are pending) stays, as the server
		// takes the next Enter. One machine without HQ keeps it too.
		if m.headingFocus != nil {
			in.PanelKeyFocus = m.panelKeyFocus()
		}
		// The client draws the ⌘ hints of the composed sidebar.
		in.CommandHints = nil
		if panelHints != nil {
			in.CommandHints = &render.CommandHints{Panels: panelHints}
		}
		composed = m.composer.ComposeClient(in, &m.sidebar, m.clientVersion, m.notice != "")
	}
	m.koiInput, m.koiScene = in, composed.Frame.KoiScene
	m.koiClock.AcceptFrame(m.koiScene)
	m.koiRetained = composed.Frame.W != m.size.Cols || composed.Frame.H != m.size.Rows
	m.koiVisible = !m.koiRetained && !m.blurred && composed.Frame.KoiActive
	if !m.koiVisible {
		m.koiNext = time.Time{}
	} else if m.koiNext.IsZero() {
		m.koiNext = time.Now().Add(composed.Frame.KoiScene.UpdateInterval())
	} // existing TUI tick interval and agreed 20fps
	if runawayDialog.id == "" {
		m.drawTabFeedback(composed)
	}
	m.drawWorkspaceSearchUI(composed, in)
	f := composed.Frame
	if m.notice != "" {
		x, y, end := composed.ActionBar.Copy.X+composed.ActionBar.Copy.W, composed.ActionBar.Area.Y, composed.ActionBar.Cycle.X
		text := noticeDisplayText(m.notice)
		width := cellwidth.String(text)
		if end-x < width {
			x = 1
			y = f.H - 1
			end = max(x, in.State.SidebarArea().W-1)
			if menu := render.SidebarMenuRect(in.State, in.ServerUI); !in.LegacySidebarControls && menu.W > 0 {
				y = render.SidebarFooter(in.State).Y
			}
		}
		if available := end - x; available > 0 && width > available && len(text) != utf8.RuneCountInString(text) {
			const ellipsis = "…"
			prefixWidth := available - cellwidth.String(ellipsis)
			prefix := cellwidth.Cut(text, 0, prefixWidth)
			text = prefix + strings.Repeat(" ", prefixWidth-cellwidth.String(prefix)) + ellipsis
		}
		for text != "" {
			// Advance by grapheme clusters with the width Frame.Set (and the
			// host) gives them, so a VS16 emoji is not overwritten by the
			// next character.
			cluster, width := ansi.FirstGraphemeCluster(text, ansi.GraphemeWidth)
			if cluster == "" {
				cluster, width = text[:1], 0
			}
			text = text[len(cluster):]
			cluster, width = render.SafeCluster(cluster, width)
			if width == 0 {
				continue
			}
			if x+width > end {
				break
			}
			if cell := f.Cell(x, y); cell != nil && (runawayDialog.id == "" ||
				!composed.DialogRect.Contains(x, y) && !composed.DialogRect.Contains(x+width-1, y)) {
				style := cell.Style
				style.Fg = f.Palette.Text
				f.Set(x, y, cluster, style)
			}
			x += width
		}
	}
	if in.SidebarConfig.UI.HostCursor == "drawn" && composed.AnchorVisible && composed.AnchorShape == 0 {
		if cell := f.Cell(composed.AnchorX, composed.AnchorY); cell != nil {
			cell.Style.Attrs |= uv.AttrReverse
			composed.AnchorVisible = false
		}
	}
	if f.W != m.size.Cols || f.H != m.size.Rows {
		clipped := f.Viewport(m.size.Cols, m.size.Rows)
		clipped.RetainGraphics = true
		composed.Frame = clipped
		composed.AnchorVisible = composed.AnchorVisible && composed.AnchorX < clipped.W && composed.AnchorY < clipped.H
	}
	composed.Frame.GraphicsNamespace = m.active
	var nativePanes map[int]*render.PaneSnap
	if local := m.endpoints["local"]; local != nil && local.snapshot != nil {
		nativePanes = local.snapshot.Panes
	}
	if m.active == "local" {
		nativePanes = in.Panes
	}
	var retired []byte
	if !composed.Frame.RetainGraphics {
		retired, err = m.frames.ObserveNativeImages(nativePanes)
		if err != nil {
			// This frame was composed but is not encoded; repaint all of
			// the next one so the host never keeps a stale screen.
			m.frames.Reset()
			return err
		}
	}
	data := m.frames.Frame(composed.Frame, composed.AnchorX, composed.AnchorY, composed.AnchorVisible, composed.AnchorShape)
	enabled := m.settings != nil && m.settings.config != nil && m.settings.config.UI.NativeMenus
	panes := m.nativePanes.Next(enabled, in, m.size.Cols, m.size.Rows, m.search != nil)
	data = append(panes, data...)
	data = append(data, retired...)
	endWrite := benchstage.Span("outer.write")
	_, writeErr := m.out.Write(data)
	endWrite()
	benchstage.Values("outer.bytes", len(data), 0)
	if err := writeErr; err != nil {
		m.nativePanes.Forget()
		return err
	}
	e.shownPane = plainPane(&in)
	if err := m.writeNativeMenu(in); err != nil {
		return err
	}
	e.guardApproval.painted = ""
	r := composed.ApprovalRect
	if in.Approval != nil && r.W > 0 && r.H > 0 && r.X >= 0 && r.Y >= 0 && r.X+r.W <= m.size.Cols && r.Y+r.H <= m.size.Rows {
		e.guardApproval.drawn(time.Now())
		// Continue scrolling from the lines actually shown.
		e.guardApproval.scroll, e.guardApproval.maxScroll = composed.ApprovalScroll, composed.ApprovalMaxScroll
	}
	probe := false
	if m.frames.RequiresImageFence() {
		probe = m.outputFence.Written(data, time.Now())
	}
	if probe {
		if _, err := m.out.WriteString(render.TerminalStatusQuery); err != nil {
			return err
		}
	}
	m.title.session, m.title.groups = m.session, m.titleGroups()
	if err := m.title.painted(m.out, in); err != nil {
		return err
	}
	m.rememberSelection(m.active, in)
	graphicsRetained := composed.Frame.RetainGraphics
	composed.Frame = nil
	if e.connection != nil && (e.requestAck || m.regions == nil || !reflect.DeepEqual(m.regions, composed)) {
		if err := e.connection.enqueue(msg{Type: "rendered", Rendered: composed, FocusEpoch: e.epoch}); err != nil {
			return err
		}
		e.requestAck = false
	}
	m.regions = composed
	m.runawayToast, m.runawayPainted = runawayToast, runawayDialog
	m.runawayPaintedSize = m.size
	m.reportClientView(in)
	if nativePaint && !graphicsRetained {
		if err := m.nativePainted(); err != nil {
			return err
		}
	}
	m.tracePaint(data, probe, in)
	held := m.held
	m.held = nil
	for _, event := range held {
		if err := m.input(event); err != nil {
			return err
		}
	}
	return nil
}

func noticeDisplayText(text string) string {
	var display strings.Builder
	display.Grow(len(text))
	previousSpace := false
	for len(text) > 0 {
		r, size := utf8.DecodeRuneInString(text)
		rawC1 := size == 1 && text[0] >= 0x80 && text[0] <= 0x9f
		text = text[size:]
		if rawC1 || unicode.IsControl(r) || unicode.Is(unicode.Cf, r) {
			r = ' '
		}
		space := r == ' '
		if !space || !previousSpace {
			display.WriteRune(r)
		}
		previousSpace = space
	}
	return display.String()
}

// writeNativeMenu tells a host app ([ui] native_menus) what menu or dialog
// this screen now shows; unchanged frames and disabled screens write nothing.
func (m *machineClient) writeNativeMenu(in render.Input) error {
	enabled := m.settings != nil && m.settings.config != nil && m.settings.config.UI.NativeMenus
	signal := m.nativeMenu.Next(enabled, in.Menu, in.Dialog)
	if signal == nil {
		return nil
	}
	if _, err := m.out.Write(signal); err != nil {
		m.nativeMenu.Forget()
		return err
	}
	return nil
}
