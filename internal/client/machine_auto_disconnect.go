package client

import (
	"cmp"
	"fmt"
	"time"
)

func (m *machineClient) autoDisconnectAfter() time.Duration {
	if m.settings == nil || m.settings.config == nil {
		return 0
	}
	return m.settings.config.Remote.AutoDisconnectAfter
}

func (e *managedEndpoint) autoDisconnectDeadline(after time.Duration) time.Time {
	if after <= 0 || e.autoDisconnected || !e.profile.Enabled || e.connection != nil || e.retry.offlineSince.IsZero() {
		return time.Time{}
	}
	return e.retry.offlineSince.Add(after)
}

func (m *machineClient) autoDisconnect(id string, after time.Duration) {
	e := m.endpoints[id]
	reason := fmt.Sprintf("automatically disconnected after %s: %s", after, cmp.Or(e.reason, "no connection established"))
	m.stopEndpoint(id, "disconnected", reason)
	e.autoDisconnected = true
	m.syncCatalogOyagoi()
	m.showMachineFailure(e, "")
}
