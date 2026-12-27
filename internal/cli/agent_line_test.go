package cli

import (
	"testing"

	"github.com/kazuph/ikesu/internal/api"
)

func TestAgentListShowsAMissingSession(t *testing.T) {
	t.Parallel()
	agent := "claude"
	a := api.AgentInfo{PaneID: "p1", Agent: &agent, AgentStatus: "idle", WorkspaceID: "s1", TabID: "s1:t1"}
	const line = "p1 name=- agent=claude status=idle ws=s1 tab=s1:t1"
	if got := agentLine(a); got != line+" session=none" {
		t.Fatalf("without a session: %q", got)
	}
	a.AgentSession = &api.AgentSessionInfo{Agent: agent, Kind: "id", Value: "known"}
	if got := agentLine(a); got != line {
		t.Fatalf("with a session: %q", got)
	}
}
