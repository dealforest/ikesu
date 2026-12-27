package server

import (
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

func delegableDecision(t *testing.T, f approverFixture) api.Decision {
	t.Helper()
	store, err := f.s.db()
	if err != nil {
		t.Fatal(err)
	}
	d, err := store.CreateDecision(api.DecisionCreateParams{Kind: "command_guard", Title: "試験", Origin: &api.DecisionOrigin{PaneID: "p1"}, Options: []api.DecisionOption{
		{ID: "approve", Label: "承認", Role: "approve"}, {ID: api.GuardSpace20m, Label: "20分任せる", Role: "approve"}, {ID: "reject", Label: "却下", Role: "reject"}}}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	return d
}

// ペインの外からの一覧の直後でも、ペインの中からは任せる選択肢が1件も見えず、任せられない。
// 相手の居場所は、一覧のたびに1回だけ調べる。
func TestGuardDecisionListsLookForTheirPeerOnce(t *testing.T) {
	f := newApproverFixture(t)
	const count = 3
	var last api.Decision
	for range count {
		last = delegableDecision(t, f)
	}
	looked, look := 0, guardSeesPane
	guardSeesPane = func(s *Server, peer int) bool { looked++; return look(s, peer) }
	defer func() { guardSeesPane = look }()
	onLoop := func(req *api.Request) (resp api.Response) {
		f.do(func() { resp = f.s.decisionRequestFromDisplay(req, nil) })
		return resp
	}
	option := api.GuardSpace20m
	// 0 is a peer the kernel could not name; it is treated as one in a pane.
	for n, tc := range []struct {
		peer int
		want int
	}{{f.detached, count}, {f.child, 0}, {f.detached, count}, {f.orphan, 0}, {f.detached, count}, {0, 0}} {
		for name, list := range map[string]func(*api.Request) api.Response{"off the loop": f.s.decisionReadOffLoop, "on the loop": onLoop} {
			looked = 0
			resp := list(&api.Request{ID: "l", Method: api.MethodDecisionList, PeerPID: tc.peer, Params: api.MarshalParams(api.DecisionListParams{})})
			if got := strings.Count(string(resp.Result), "任せる"); resp.Err != nil || got != tc.want {
				t.Fatalf("list %d %s shows %d delegations, want %d: %+v", n, name, got, tc.want, resp.Err)
			}
			if looked != 1 {
				t.Fatalf("list %d %s looked for its peer %d times", n, name, looked)
			}
		}
		if tc.want == 0 {
			resp := onLoop(&api.Request{ID: "a", Method: api.MethodDecisionAnswer, PeerPID: tc.peer, DesktopApp: true,
				Params: api.MarshalParams(api.DecisionAnswerParams{DecisionID: last.DecisionID, OptionID: &option, Responder: "mac-client"})})
			if resp.Err == nil || resp.Err.Code != "permission_denied" {
				t.Fatalf("list %d: a pane delegated: %+v", n, resp.Err)
			}
		}
	}
}
