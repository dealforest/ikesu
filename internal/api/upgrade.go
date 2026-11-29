package api

const MethodUpgradeStart = "upgrade.start"
const UpgradeJobLabel = "update & auto reload"
const UpgradeJobCompletion = "upgrade-toast"
const UpgradeResultSuffix = ".upgrade-result.json"
const UpgradeNotifiedSuffix = ".upgrade-notified"

type UpgradeMachine struct {
	ID              string `json:"id"`
	Label           string `json:"label"`
	Target          string `json:"target,omitempty"`
	Session         string `json:"session,omitempty"`
	ConnectRevision uint64 `json:"connect_revision,omitempty"`
}

type UpgradeStartParams struct {
	Machines []UpgradeMachine `json:"machines"`
}

type UpgradeStatus string

const (
	UpgradeSucceeded   UpgradeStatus = "success"
	UpgradeFailed      UpgradeStatus = "failed"
	UpgradeUnknown     UpgradeStatus = "unknown"
	UpgradeUnstarted   UpgradeStatus = "unstarted"
	UpgradeUnreachable UpgradeStatus = "unreachable"
)

type UpgradeMachineResult struct {
	Machine UpgradeMachine `json:"machine"`
	Status  UpgradeStatus  `json:"status"`
	Before  string         `json:"before,omitempty"`
	After   string         `json:"after,omitempty"`
	Changed bool           `json:"changed,omitempty"`
	Reason  string         `json:"reason,omitempty"`
}

type UpgradeResult struct {
	Machines []UpgradeMachineResult `json:"machines"`
}
