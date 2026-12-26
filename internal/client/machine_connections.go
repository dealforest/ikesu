package client

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/weblink"
	"io"
	"net"
	"os"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/platform"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/tui"
)

func (m *machineClient) post(ctx context.Context, event endpointEvent) bool {
	select {
	case m.events <- event:
		return true
	case <-ctx.Done():
		return false
	}
}

func (m *machineClient) start(id string, supplied io.ReadWriteCloser) {
	if id == "local" {
		m.focusKnown = false
		m.lastClientView = nil
		m.retirePendingGraphicsFile()
	}
	e := m.endpoints[id]
	if e.cancel != nil {
		e.cancel()
	}
	m.pruneDisconnect(id)
	m.runawayDisconnect(id)
	e.attempt++
	attempt := e.attempt
	recoverOnConnect := e.recoverOnConnect
	e.recoverOnConnect = false
	e.connectFailed = false
	e.connection = nil
	if e.inputOrder == nil {
		e.inputOrder = newInputOrder()
	}
	order := e.inputOrder
	e.retry.started(time.Now())
	if e.reason == "" {
		e.status = "connecting"
	} else {
		e.status = "reconnecting"
	}
	ctx, cancel := context.WithCancel(m.ctx)
	e.cancel = cancel
	e.ctx = ctx
	settings := *m.settings
	configRevision := m.configRevision
	size := m.size
	selection := m.reconnectSelection(id)
	profile := e.profile
	session := m.session
	catalogPath := m.catalogPath()
	openRemoteFn := m.openRemote
	if openRemoteFn == nil {
		openRemoteFn = func(p machine.Profile, approval func(string)) (io.ReadWriteCloser, error) {
			return openSSHEndpoint(p, approval)
		}
	}
	recoverRemoteFn := m.recoverRemote
	if recoverRemoteFn == nil {
		recoverRemoteFn = func(ctx context.Context, p machine.Profile, binary string) error {
			return (machine.Catalog{Path: catalogPath}).EnsureRemoteServer(ctx, p, binary)
		}
	}
	// Background Local reconnects also require hidden-viewer admission.
	hidden := id != "local" || (m.active != "local" && (m.pending == nil || m.pending.id != "local"))
	fileTransport := graphicsFileTransport(m.in, m.out, id != "local")
	m.workers.Add(1)
	go func() {
		defer m.workers.Done()
		defer cancel()
		dialAndConnect := func(existing io.ReadWriteCloser) (io.ReadWriteCloser, *endpointConnection, error) {
			stream := existing
			var err error
			if stream == nil {
				if id == "local" {
					stream, err = dialClient(api.SessionDir(session))
				} else {
					stream, err = openRemoteFn(profile, func(url string) { m.post(ctx, endpointEvent{id: id, attempt: attempt, approval: url}) })
				}
			}
			if err != nil {
				return nil, nil, err
			}
			closed := make(chan struct{})
			go func() {
				select {
				case <-ctx.Done():
					stream.Close()
				case <-closed:
				}
			}()
			var firstUpgradeConn net.Conn
			if id == "local" && settings.upgradeState != nil && !settings.upgradeState.Rollback {
				firstUpgradeConn, _ = stream.(net.Conn)
				if firstUpgradeConn != nil {
					if err := firstUpgradeConn.SetDeadline(time.Now().Add(attachTimeout)); err != nil {
						stream.Close()
						close(closed)
						return nil, nil, err
					}
				}
			}
			connection, err := connectEndpoint(stream, hidden, size, &settings, fileTransport, selection, order)
			if err != nil {
				stream.Close()
				close(closed)
				return nil, nil, err
			}
			if firstUpgradeConn != nil {
				if err := firstUpgradeConn.SetDeadline(time.Time{}); err != nil {
					stream.Close()
					close(closed)
					return nil, nil, err
				}
			}
			close(closed)
			return stream, connection, nil
		}

		stream, connection, err := dialAndConnect(supplied)
		if err != nil && id != "local" && supplied == nil && recoverOnConnect && ctx.Err() == nil && isRemoteServerStopped(err) {
			if recoverErr := recoverRemoteFn(ctx, profile, os.Getenv("IKESU_MACHINE_REMOTE_BINARY")); recoverErr != nil {
				m.post(ctx, endpointEvent{id: id, attempt: attempt, err: recoverErr, connectFailed: true})
				return
			}
			stream, connection, err = dialAndConnect(nil)
		}
		if err != nil {
			m.post(ctx, endpointEvent{id: id, attempt: attempt, err: err, connectFailed: recoverOnConnect})
			return
		}
		closed := make(chan struct{})
		go func() {
			select {
			case <-ctx.Done():
				stream.Close()
			case <-closed:
			}
		}()
		defer func() { stream.Close(); close(closed) }()
		if id != "local" && endpoint.Allows(connection.writer.available, endpoint.MachineGeneration, connection.writer.methods, "oyagoi_check") {
			connection.remoteProbeAt = time.Now().Add(remoteProbeInterval)
		}
		writing := make(chan struct{})
		go func() {
			defer close(writing)
			if err := connection.writeQueued(ctx); err != nil && ctx.Err() == nil {
				// The server can close its read half before the queued restart/exit.
				// Stop ACK writes, but let the reader consume that message or EOF.
				if isClosedRenderAck(err) {
					return
				}
				m.post(ctx, endpointEvent{id: id, attempt: attempt, err: err})
				cancel()
			}
		}()
		defer func() { cancel(); stream.Close(); <-writing }()
		if !m.post(ctx, endpointEvent{id: id, attempt: attempt, connection: connection, configRevision: configRevision, hidden: hidden}) {
			return
		}
		for {
			message, err := connection.read()
			if !m.post(ctx, endpointEvent{id: id, attempt: attempt, message: message, err: err}) || err != nil {
				return
			}
			if m.trace != nil && message.snapshot != nil {
				m.trace.Event("surface.received", " endpoint=", id, " generation=", attempt, " boot_id=", message.traceBoot, " revision=", message.snapshot.SurfaceRevision, " bytes=", message.traceBytes, " images=", hasNativeGraphics(*message.snapshot) || hasTraceImages(*message.snapshot), " text_only=", message.traceTextOnly)
			}
		}
	}()
}

// isRemoteServerStopped reports whether err indicates that SSH reached the
// remote host (or local endpoint helper) but the remote session server is not
// running. Authentication/SSH/protocol errors return false.
func isRemoteServerStopped(err error) bool {
	if err == nil {
		return false
	}
	msg := err.Error()
	if needsAttention(msg) || strings.HasPrefix(msg, "SSH approval expired:") {
		return false
	}
	lower := strings.ToLower(msg)
	for _, needle := range []string{
		"remote endpoint server unavailable",
		"server_not_running",
		"server is not running",
	} {
		if strings.Contains(lower, needle) {
			return true
		}
	}
	if strings.Contains(lower, "dial unix") &&
		(strings.Contains(lower, "connection refused") || strings.Contains(lower, "no such file or directory")) {
		return true
	}
	return false
}

func needsAttention(reason string) bool {
	lower := strings.ToLower(reason)
	for _, text := range []string{"permission denied", "host key", "host identification", "endpoint_generation_", "endpoint_action_unsupported", "protocol_", "authentication failed"} {
		if strings.Contains(lower, text) {
			return true
		}
	}
	return false
}

func (m *machineClient) event(event endpointEvent) (pumpResult, bool) {
	if event.oyagoiChanged {
		if event.err != nil {
			m.notify("HQ settings watch: " + event.err.Error())
		} else if err := m.refreshOyagoi(); err != nil {
			m.notify(err.Error())
		}
		_ = m.paint()
		return 0, false
	}
	if event.formUpdate != nil {
		event.formUpdate()
		_ = m.paint()
		return 0, false
	}
	if event.catalogChanged {
		if event.err != nil {
			m.notify("machine catalog watch: " + event.err.Error())
		} else if err := m.refreshMachineCatalog(); err != nil {
			m.notify(err.Error())
		}
		return 0, false
	}
	e := m.endpoints[event.id]
	if e == nil || e.attempt != event.attempt {
		return 0, false
	}
	if event.upgrade != nil {
		e.upgradePending = false
		result := event.upgrade
		if result.err != nil {
			logUpgradeFailure(m.session, m.clientVersion, result.identity, result.err)
			if result.identity.Generation != "" {
				m.failedUpgrades[result.identity] = true
			}
			m.notify("upgrade: " + result.err.Error())
			_ = m.paint()
			return 0, false
		}
		if result.candidate == nil || m.failedUpgrades[result.identity] {
			return 0, false
		}
		if e.restarting {
			logUpgradeFailure(m.session, m.clientVersion, result.identity, upgradeWait("local input is waiting for reconnection before client upgrade"))
			m.deferUpgrade()
			return 0, false
		}
		if err := result.candidate.executable.recheck(); err != nil {
			logUpgradeFailure(m.session, m.clientVersion, result.identity, err)
			m.failedUpgrades[result.identity] = true
			m.notify("upgrade: " + err.Error())
			_ = m.paint()
			return 0, false
		}
		result.candidate.state.Active = m.active
		result.candidate.state.Selections = make(map[string]upgradeSelection)
		for id, endpoint := range m.endpoints {
			if saved := endpoint.selection; saved != nil {
				result.candidate.state.Selections[id] = upgradeSelection{Target: saved.target, Session: saved.session, Value: saved.value}
			}
		}
		result.candidate.state.Dropped = m.lostInput
		m.settings.upgrade = result.candidate
		return pumpUpgrade, true
	}
	if event.approval != "" {
		e.status = "awaiting approval"
		e.approval = event.approval
		if err := machine.OpenApproval(e.profile.ID, event.approval); err != nil {
			e.approval += "; browser: " + err.Error()
		}
		_ = m.paint()
		return 0, false
	}
	if event.err != nil {
		if event.id == "local" && m.settings.upgradeState != nil && !m.settings.upgradeState.Rollback && e.connection == nil {
			m.settings.upgradeState.Reason = event.err.Error()
			return pumpRollback, true
		}
		if event.id == "local" {
			m.focusKnown = false
			m.lastClientView = nil
			m.retirePendingGraphicsFile()
		}
		if event.id == "local" && e.snapshot == nil && needsAttention(event.err.Error()) {
			fmt.Fprintln(m.out, "ikesu:", event.err)
			return pumpRejected, true
		}
		m.holdDisconnected(e, false)
		if e.connection != nil {
			m.idleDisconnect(event.id, event.err)
			m.pruneDisconnect(event.id)
			m.runawayDisconnect(event.id)
		}
		e.connection = nil
		if event.connectFailed && event.id != "local" {
			e.status = "disconnected"
			e.autoDisconnected = true
			e.connectFailed = true
			e.reason = event.err.Error()
			e.retry = retryPolicy{}
			if m.oyagoi != nil && m.oyagoi.Machine == event.id {
				for id := range m.endpoints {
					if err := m.syncOyagoi(id); err != nil {
						m.notify(err.Error())
					}
				}
			}
			m.showMachineFailure(e, e.reason)
			_ = m.paint()
			return 0, false
		}
		e.status = "reconnecting"
		if m.oyagoi != nil && m.oyagoi.Machine == event.id {
			for id := range m.endpoints {
				if err := m.syncOyagoi(id); err != nil {
					m.notify(err.Error())
				}
			}
		}
		e.reason = event.err.Error()
		if strings.HasPrefix(e.reason, "SSH approval expired:") {
			e.retry.started(time.Now())
			e.status = machine.ApprovalStopped
			e.retry.approvalExpired()
		} else {
			e.retry.failed(time.Now(), event.id == "local", needsAttention(e.reason))
			if e.retry.attention {
				e.status = "needs attention"
			}
		}
		_ = m.paint()
		return 0, false
	}
	if event.connection != nil {
		if event.id == "local" && m.settings.upgradeState != nil && !m.settings.upgradeState.Rollback {
			m.settings.upgradeState = nil
		}
		if event.id != "local" {
			if err := machine.ClearApproval(e.profile.ID); err != nil {
				m.notify(err.Error())
			}
		}
		e.runawayAlerts = nil
		e.connectFailed = false
		e.connection = event.connection
		e.guardApproval.failed() // an answer still on its way is lost
		e.connection.lastRecv = time.Now()
		if !e.connection.remoteProbeAt.IsZero() {
			e.connection.remoteProbeAt = e.connection.lastRecv.Add(remoteProbeInterval)
		}
		e.oyagoiProjection = nil
		e.oyagoiCheck = nil
		if err := m.syncOyagoi(event.id); err != nil {
			m.notify(err.Error())
		}
		// Local may have started hidden before a remote disconnect made it active.
		if event.id == m.active && (event.id != "local" || event.hidden) {
			visible := !m.blurred
			if event.id == "local" {
				if err := e.connection.enqueue(resizeMessage(m.size)); err != nil {
					m.fail(event.id, err)
					return 0, false
				}
			}
			if err := e.connection.enqueue(msg{Type: "visibility", Visible: &visible}); err != nil {
				m.fail(event.id, err)
				return 0, false
			}
		}
		e.processedInput = 0
		if event.configRevision != m.configRevision {
			if err := e.connection.enqueue(msg{Type: "view_config", Config: m.settings.config, Preferences: m.settings.preferences}); err != nil {
				m.notify(e.profile.Label + ": " + err.Error())
			}
		}
		// A new viewer starts with the base request. Its current pane may
		// subsequently request more flags through the output channel.
		e.hostKbdFlags = 7
		if event.id == m.active {
			if err := m.syncKeyboardOutput(e); err != nil {
				return pumpDone, true
			}
		}
		e.status = "online"
		e.reason = ""
		e.approval = ""
		e.retry.connected(time.Now())
		if event.id == "local" {
			m.configureMachineDisplay()
			if e.restarting || e.upgradePending {
				m.checkUpgrade(event.attempt)
			}
		}
		if m.pending != nil && m.pending.id == event.id {
			m.requestPending()
		}
		return 0, false
	}
	message := event.message
	if c := e.connection; c != nil && message.Type != "" {
		c.lastRecv = time.Now()
	}
	switch message.Type {
	case endpoint.RunawayAlerts:
		e.runawayAlerts = message.RunawayAlerts
		_ = m.paint()
	case endpoint.MachineResources:
		if m.updateResources(e, message.MachineResources, time.Now()) {
			_ = m.paint()
		}
	case "runaway_result":
		if message.RunawayAction != nil {
			switch message.RunawayAction.Kind {
			case endpoint.RunawayInspect:
				m.finishRunawayInspect(event.id, message)
			case endpoint.RunawayFocus:
				m.finishRunawayFocus(event.id, message)
			}
		}
		if message.Reason != "" {
			m.notify(message.Reason)
		}
		_ = m.paint()
	case "oyagoi_check_result":
		// Workspace 0 with an empty generation is reserved here for the probe.
		if message.Workspace == 0 && message.WorkspaceGeneration == "" {
			if c := e.connection; c != nil && c.remoteProbePending {
				c.resetRemoteProbe()
			}
			break
		}
		if err := m.confirmOyagoiSnapshot(event.id, message); err != nil {
			m.notify(err.Error())
		}
		_ = m.paint()
	case "decisions":
		focused := ""
		lastInput := time.Now()
		if event.id == m.active && e.snapshot != nil && e.snapshot.State != nil {
			focused = fmt.Sprintf("p%d", e.snapshot.State.FocusedPane())
			if m.approvalCanOpen(e) {
				lastInput = e.approvalInput[focused]
			}
		}
		e.guardApproval.update(message.Decisions, focused, time.Now(), lastInput)
		_ = m.paint()
	case "decision_answer_result":
		if message.Reason != "" {
			e.guardApproval.failed()
			m.notify(message.Reason)
			_ = m.paint()
		}
	case "snapshot":
		if message.snapshot == nil {
			m.fail(event.id, errors.New("snapshot was not decoded by endpoint reader"))
			break
		}
		input := *message.snapshot
		if event.id != "local" && hasNativeGraphics(input) {
			m.fail(event.id, errors.New("native graphics require a local file transfer"))
			break
		}
		e.snapshot = message.snapshot
		e.snapshotFromPreviousEndpoint = false
		e.disconnectedKoiSpaces = nil
		e.snapshotAttempt = e.attempt
		if err := m.validateOyagoiSnapshot(event.id); err != nil {
			m.notify(err.Error())
		}
		if m.oyagoi != nil && m.oyagoi.Machine == event.id {
			for id := range m.endpoints {
				if err := m.syncOyagoi(id); err != nil {
					m.notify(err.Error())
				}
			}
		}
		if message.snapshot.Dialog != nil || message.snapshot.Menu != nil || message.snapshot.Help != nil || message.snapshot.Settings != nil || message.snapshot.Navigator != nil {
			e.guardApproval.hide()
		}
		if event.id == m.active && m.approvalCanOpen(e) {
			e.guardApproval.focus(fmt.Sprintf("p%d", message.snapshot.State.FocusedPane()))
		}
		e.processedInput = message.ProcessedInput
		e.boot = message.traceBoot
		e.textOnly = message.traceTextOnly
		e.epoch = message.FocusEpoch
		e.requestAck = message.RequestAck
		if m.pending != nil && m.pending.id == event.id {
			m.finishSwitch()
			if m.pending != nil && !m.pending.requested {
				m.requestPending()
			}
		}
		if err := m.replayUpgradeQueue(event.id); err != nil {
			m.fail(event.id, err)
			return 0, false
		}
		if err := m.paint(); err != nil {
			return pumpDone, true
		}

		// requestPending or the upgrade replay above may have failed and
		// retired this connection; there is nobody left to acknowledge.
		if event.id != m.active && message.RequestAck && e.connection != nil {
			regions := render.Compose(input)
			regions.Frame = nil
			_ = e.connection.enqueue(msg{Type: "rendered", Rendered: regions, FocusEpoch: e.epoch})
		}
		if event.id == "local" && e.restarting {
			e.restarting = false
			if e.upgradePending && !e.upgradeRetryAt.IsZero() && e.connection != nil {
				m.checkUpgrade(e.attempt)
			}
		}
		if e.hold != nil && e.hold.restarted && e.connection != nil {
			m.endHold(e)
		}
	case endpoint.GraphicsFileMessage, endpoint.GraphicsRetiredMessage:
		if err := m.graphicsFileEvent(event.id, message); err != nil {
			m.fail(event.id, err)
		}
	case "notify":
		if message.Notification != nil && m.settings.config != nil {
			deliverDesktop(*message.Notification, *m.settings.config, m.session, event.id, func(err error) {
				// The notice is drawn on the client's own status line instead of
				// being written into the terminal over the panes.
				go m.post(m.ctx, endpointEvent{formUpdate: func() { m.notify("notification: " + err.Error()) }})
			})
		}
	case endpoint.OpenLinkMessage:
		if event.id == m.active && (m.settings.config == nil || !m.settings.config.UI.NativeMenus) {
			if err := weblink.Open(message.Data); err != nil {
				m.notify("open link: " + err.Error())
			}
		}
	case endpoint.CopyTextMessage:
		if e.connection == nil || !endpoint.Allows(e.connection.writer.available, 1, e.connection.writer.methods, endpoint.CopyTextMessage) {
			break
		}
		if message.Reason != "" {
			m.notify("コピーできませんでした: " + message.Reason)
		} else {
			lines, err := writeSnapshotCopy(m.out, message.Data)
			if err != nil {
				m.notify("コピーできませんでした: " + err.Error())
			} else {
				m.notify(fmt.Sprintf("handoff snapshot をコピーしました（%d 行）", lines))
			}
		}
		_ = m.paint()
	case endpoint.CopySelectionMessage:
		if e.connection == nil || !endpoint.Allows(e.connection.writer.available, 1, e.connection.writer.methods, endpoint.CopySelectionMessage) {
			break
		}
		// The user can change machines while their copy result is in flight.
		if err := m.writeSelectionCopy(message); err != nil {
			m.notify("コピーできませんでした: " + err.Error())
			_ = m.paint()
		}
	case "output":
		if data, err := base64.StdEncoding.DecodeString(message.Data); err == nil {
			if m.keyboardOutput(e, data) {
				break
			}
			e.mouse.Written(data)
			if event.id == m.active {
				// A queued release still uses the press's terminal coordinates.
				if m.drag != nil && (string(data) == "\x1b[?1016l" || string(data) == "\x1b[?1016h") {
					break
				}
				n, _ := m.out.Write(data)
				m.mouse.Written(data[:n])
			}
		}
	case "preferences":
		if message.Preferences != nil {
			if err := m.settings.save(*message.Preferences); err != nil {
				_ = e.connection.enqueue(msg{Type: "preferences_error", Reason: err.Error()})
			} else {
				m.configureOtherEndpoints(event.id)
			}
		}
	case "machine_menu":
		if event.id != m.active {
			break
		}
		if message.MachineAction == "idle_panes" || message.MachineAction == endpoint.PruneWorkspaces || message.MachineAction == tui.SidebarStyleAction {
			if err := m.machineFormRequest(message.MachineAction); err != nil {
				m.notify(err.Error())
			}
		} else if message.MachineAction == "oyagoi:toggle" {
			if err := m.oyagoiStore.toggleCollapsed(); err != nil {
				m.notify(err.Error())
			} else if err := m.refreshOyagoi(); err != nil {
				m.notify(err.Error())
			}
		} else if message.MachineAction == "oyagoi:select" {
			if err := m.selectOyagoi(); err != nil {
				m.notify(err.Error())
			}
		} else if strings.HasPrefix(message.MachineAction, "oyagoi:") {
			if err := m.oyagoiAction(event.id, message.MachineAction); err != nil {
				m.notify(err.Error())
			}
		} else if err := m.forms.Open(message.MachineAction, e.snapshot.State); err != nil {
			m.notify(err.Error())
		}
		_ = m.paint()
	case endpoint.PruneScan + "_result":
		m.pruneScanResult(event.id, message)
		_ = m.paint()
	case endpoint.PruneExec + "_result":
		m.pruneExecResult(event.id, message)
		_ = m.paint()
	case "idle_panes_result":
		m.idleListResult(event.id, message.IdleRequest, message.IdlePanes)
		_ = m.paint()
	case "idle_delete_result":
		m.idleDeleteResult(event.id, message.IdleRequest, message.IdleDeleteResult)
		_ = m.paint()
	case "config_edit":
		if message.ConfigEdit == nil {
			m.fail(event.id, errors.New("invalid config_edit"))
			break
		}
		m.queueConfigEdit(event.id, message)
	case "detached":
		if event.id == m.active {
			return pumpDone, true
		}
	case "exit":
		if event.id == "local" && m.active == "local" {
			return pumpDone, true
		}
		m.fail(event.id, errors.New("server exited"))
	case "input_hold":
		if e.hold == nil { // else the server is replaced again before it got the keys
			e.beginHold()
		}
		e.hold.restarted = false
		_ = e.connection.enqueue(msg{Type: endpoint.InputHeldMessage}) // too late if it fails: "restart" is still to be read
	case "input_resume":
		e.answered(message)
		m.endHold(e)
	case "restart":
		if event.id == "local" {
			e.restarting = true
		}
		if e.hold != nil {
			e.answered(message)
		} else { // an older server: it may have left keys unread
			e.beginHold()
			m.notify(endpoint.HeldInputLost)
		}
		e.hold.restarted = true
		if e.snapshotAttempt == e.attempt { // it worked, and ends as announced: come back as fast as the first time
			e.retry.delay = 0
		}
		m.fail(event.id, errors.New("server restarting"))
	case "error":
		if message.Reason == "endpoint_workspace_not_found" && m.pending != nil && m.pending.id == event.id && m.pending.generation != "" {
			m.pending = nil
		}
		m.notify(message.Reason)
	}
	return 0, false
}

func writeSnapshotCopy(out io.Writer, encoded string) (int, error) {
	text, err := decodeClipboardText(encoded, "handoff snapshot が 1 MiB の上限を超えています")
	if err != nil {
		return 0, err
	}
	if err := writeClipboardOSC52(out, text); err != nil {
		return 0, err
	}
	return bytes.Count(text, []byte("\n")) + 1, nil
}

func (m *machineClient) writeSelectionCopy(message msg) error {
	if message.Reason != "" {
		return errors.New(message.Reason)
	}
	text, err := decodeClipboardText(message.Data, "選択範囲が 1 MiB の上限を超えています")
	if err != nil {
		return err
	}
	if platform.UseLocalPasteboard() {
		write := platform.WritePasteboard
		if m.writePasteboard != nil {
			write = m.writePasteboard
		}
		// Match the tui: an unavailable pasteboard falls back to OSC 52.
		if write(string(text)) == nil {
			return nil
		}
	}
	return writeClipboardOSC52(m.out, text)
}

func decodeClipboardText(encoded, limitError string) ([]byte, error) {
	decoder := base64.NewDecoder(base64.StdEncoding, strings.NewReader(encoded))
	text, err := io.ReadAll(io.LimitReader(decoder, endpoint.MaxClipboardBytes+1))
	if len(text) > endpoint.MaxClipboardBytes {
		return nil, errors.New(limitError)
	}
	return text, err
}

func writeClipboardOSC52(out io.Writer, text []byte) error {
	sequence := "\x1b]52;c;" + base64.StdEncoding.EncodeToString(text) + "\a"
	n, err := io.WriteString(out, sequence)
	if err == nil && n != len(sequence) {
		return io.ErrShortWrite
	}
	return err
}

func (m *machineClient) configureOtherEndpoints(source string) {
	for id, e := range m.endpoints {
		if id == source || e.connection == nil {
			continue
		}
		if err := e.connection.enqueue(msg{Type: "view_config", Config: m.settings.config, Preferences: m.settings.preferences}); err != nil {
			m.notify(e.profile.Label + ": " + err.Error())
		}
	}
}

func (m *machineClient) fail(id string, err error) {
	m.failAt(id, err, time.Now())
}

func (m *machineClient) failAt(id string, err error, now time.Time) {
	m.holdDisconnected(m.endpoints[id], false)
	m.idleDisconnect(id, err)
	m.pruneDisconnect(id)
	m.runawayDisconnect(id)
	if id == "local" {
		m.retirePendingGraphicsFile()
	}
	e := m.endpoints[id]
	if e.cancel != nil {
		e.cancel()
	}
	// The retired transport may still have events queued, including its EOF.
	// Retire its attempt so they cannot advance backoff again or replace the
	// reason shown for this disconnect.
	e.attempt++
	e.connection = nil
	if m.oyagoi != nil && m.oyagoi.Machine == id {
		for target := range m.endpoints {
			if syncErr := m.syncOyagoi(target); syncErr != nil {
				m.notify(syncErr.Error())
			}
		}
	}
	e.status = "reconnecting"
	e.reason = err.Error()
	e.retry.failed(now, id == "local", needsAttention(e.reason))
}
