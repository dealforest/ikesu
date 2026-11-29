package machine

import "github.com/kazuph/ikesu/internal/api"

func (p Profile) UpgradeMachine() api.UpgradeMachine {
	return api.UpgradeMachine{ID: p.ID, Label: p.Label, Target: p.Target, Session: p.Session, ConnectRevision: p.ConnectRevision}
}

func (c Catalog) UpgradeMachines() ([]api.UpgradeMachine, error) {
	profiles, err := c.Read()
	if err != nil {
		return nil, err
	}
	machines := make([]api.UpgradeMachine, 0, len(profiles))
	for _, p := range profiles {
		if p.Enabled {
			machines = append(machines, p.UpgradeMachine())
		}
	}
	return machines, nil
}
