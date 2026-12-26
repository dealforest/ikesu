package client

import (
	"errors"
	"fmt"
	"path/filepath"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/render"
)

func (m *machineClient) catalogPath() string {
	return filepath.Join(api.SessionDir(m.session), "machines.json")
}

func (m *machineClient) refreshMachineCatalog() error {
	if err := m.syncMachineCatalog(); err != nil {
		return err
	}
	return m.paint()
}

func (m *machineClient) syncMachineCatalog() error {
	profiles, err := (machine.Catalog{Path: m.catalogPath()}).Read()
	if err != nil {
		return fmt.Errorf("machine catalog: %w", err)
	}
	next := map[string]machine.Profile{}
	order := []string{"local"}
	for _, profile := range profiles {
		if profile.ID == "" || profile.ID == "local" {
			return fmt.Errorf("machine catalog: invalid saved machine ID")
		}
		if _, exists := next[profile.ID]; exists {
			return fmt.Errorf("machine catalog: duplicate saved machine ID %s", profile.ID)
		}
		next[profile.ID] = profile
		order = append(order, profile.ID)
	}
	for id, e := range m.endpoints {
		if id == "local" {
			continue
		}
		profile, exists := next[id]
		changedEndpoint := !exists || profile.Target != e.profile.Target || profile.Session != e.profile.Session
		if changedEndpoint {
			e.selection = nil
			e.disconnectedKoiSpaces = nil
			// The active pane may still show the old snapshot during the switch.
			e.snapshotFromPreviousEndpoint = true
			m.koiClock.ForgetMachine(id)
		}
		switch {
		case exists && !profile.Enabled && (changedEndpoint || e.profile.Enabled || id == m.active):
			m.stopEndpoint(id, "machine is disconnected", !changedEndpoint)
			e.autoDisconnected = false
		case !exists:
			m.retireEndpoint(id, "removed", "machine was removed")
			e.removed = true
			if id != m.active {
				delete(m.endpoints, id)
			}
		case changedEndpoint:
			reason := "machine is disconnected"
			if e.autoDisconnected {
				reason = e.reason
			}
			m.retireEndpoint(id, "disconnected", reason)
		}
	}
	m.order = order
	for _, profile := range profiles {
		e := m.endpoints[profile.ID]
		if e == nil {
			e = &managedEndpoint{profile: profile, status: "disconnected", reason: "machine is disconnected"}
			m.endpoints[profile.ID] = e
		}
		wasEnabled := e.profile.Enabled
		retry := profile.ConnectRevision > e.profile.ConnectRevision && e.connection == nil
		if profile.Enabled && (!wasEnabled || retry) {
			e.autoDisconnected = false
		}
		e.profile = profile
		e.removed = false
		if profile.Enabled && !e.autoDisconnected && (!wasEnabled || retry || e.status == "disconnected") {
			if m.legacyLocal() {
				e.status, e.reason = "unsupported", machineSidebarUnsupported
				continue
			}
			e.reason = ""
			e.retry = retryPolicy{}
			m.start(profile.ID, nil)
		}
		if !profile.Enabled {
			e.status = "disconnected"
		}
	}
	m.syncCatalogOyagoi()
	return nil
}

func (m *machineClient) syncCatalogOyagoi() {
	for id := range m.endpoints {
		if err := m.syncOyagoi(id); err != nil {
			m.notify(err.Error())
		}
	}
}

func (m *machineClient) stopEndpoint(id, reason string, sameEndpoint bool) {
	if e := m.endpoints[id]; sameEndpoint && e.snapshot != nil && !e.snapshotFromPreviousEndpoint {
		e.disconnectedKoiSpaces = render.WorkingKoiSpaces(e.snapshot, "")
	}
	m.retireEndpoint(id, "disconnected", reason)
	if id == m.active {
		m.showLocalAfterDisconnect()
		m.endpoints[id].snapshot = nil
	}
}

func (m *machineClient) retireEndpoint(id string, status, reason string) {
	e := m.endpoints[id]
	if m.pending != nil && m.pending.id == id {
		m.pending = nil
	}
	if m.drag != nil && m.drag.id == id {
		m.drag = nil
	}
	if e.cancel != nil {
		e.cancel()
	}
	m.pruneDisconnect(id)
	m.holdDisconnected(e, true)
	e.shownPane = -1 // the profile may name another server now
	e.attempt++
	e.connection = nil
	e.retry = retryPolicy{}
	e.recoverOnConnect = false
	e.connectFailed = false
	e.status, e.reason, e.approval = status, reason, ""
	m.idleDisconnect(id, errors.New(reason))
	m.runawayDisconnect(id)
	if id != m.active {
		e.snapshot = nil
	}
}

func (m *machineClient) showLocalAfterDisconnect() {
	m.active = "local"
	m.pending = nil
	m.drag = nil
	m.tabFeedback = nil
	m.held = nil
	m.regions = nil
	local := m.endpoints["local"]
	if local.connection == nil {
		return
	}
	_ = local.connection.enqueue(resizeMessage(m.size))
	m.showMachineViewer(local)
}
