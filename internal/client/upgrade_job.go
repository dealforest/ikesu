package client

import (
	"fmt"

	"github.com/kazuph/ikesu/internal/api"
)

func (m *machineClient) startUpgradeJob(machines []api.UpgradeMachine) error {
	if local := m.endpoints["local"]; local == nil || local.connection == nil {
		return fmt.Errorf("this machine's ikesu server is not connected")
	}
	m.sidebarRequests("local", []api.Request{{
		ID: "ui:upgrade:start", Method: api.MethodUpgradeStart, Params: api.MarshalParams(api.UpgradeStartParams{Machines: machines}),
	}})
	return nil
}
