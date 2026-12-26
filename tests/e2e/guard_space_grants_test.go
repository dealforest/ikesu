package e2e

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
	"github.com/kazuph/ikesu/internal/guard"
)

// This test waits on real PTY input, the live-handoff and two separate
// processes validating the changed target. On a busy mini those round trips
// can exceed five seconds even though the checks wait only for observed state.
func TestGuardSpaceGrantAcrossHandoff(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	s := startEnv(t, nil)
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })

	report := func(agent string) {
		s.rpc(api.MethodPaneReportAgent, api.PaneReportAgentParams{PaneID: "p1", Source: "space-grant-e2e", Agent: agent, State: "idle"}, nil)
	}
	report("codex")
	root := filepath.Join(s.stateDir, s.name)
	dir := t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, "sub"), 0700); err != nil {
		t.Fatal(err)
	}
	victim := dir + "/sub/../victim"
	if err := os.WriteFile(victim, []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	rm := "rm " + victim
	// guard line は判定だけで実行しないが、実行されても害の無い宛先（.invalid）にする。
	l2 := "curl -X POST https://example.invalid/space-grant-e2e"
	gh := "gh api -X POST repos/example/example/issues"
	script := filepath.Join(dir, "post.sh")
	if err := os.WriteFile(script, []byte("curl -X POST https://example.invalid/space-grant-script\n"), 0600); err != nil {
		t.Fatal(err)
	}
	send := func(pane, line string) {
		s.rpc(api.MethodPaneSendInput, api.PaneSendInputParams{PaneID: pane, Text: line, Keys: []string{"Enter"}}, nil)
	}
	pending := func() api.Decision {
		t.Helper()
		var list api.DecisionListResult
		waitForSpaceGrantState(t, "guard decision", func() bool {
			s.rpc(api.MethodDecisionList, api.DecisionListParams{Status: "pending"}, &list)
			return len(list.Decisions) == 1
		})
		return list.Decisions[0]
	}
	answer := func(d api.Decision, option string) {
		t.Helper()
		if api.GuardSpaceDuration(option) == 0 {
			if out, err := s.cliTTY("decision", "answer", d.DecisionID, option); err != nil {
				t.Fatalf("answer %s: %v %s", option, err, out)
			}
			return
		}
		// The key opens nothing until the screen knows of the decision.
		s.waitFor("Answer badge", 5*time.Second, func(tx string) bool { return strings.Contains(tx, "Answer (") })
		s.send("\x02a")
		s.waitFor("space grant choices on the approval screen", 3*time.Second, func(text string) bool {
			return strings.Contains(text, "任せる（このスペース") && (strings.Contains(text, "◀ 1時間 ▶") || strings.Contains(text, "◀ 10分 ▶"))
		})
		// 承認画面の並びは 承認・任せる・却下。任せるは1行で、長さ（1・3・6・12・24時間。危険な
		// ものは10・20・30分）を ←→ で選ぶ。
		s.send("2")
		choices := api.GuardSpaceOptions
		if api.GuardSpaceDuration(option) < time.Hour {
			choices = api.GuardSpaceShortOptions
		}
		for i := 1; i <= slices.Index(choices, option); i++ {
			hours := fmt.Sprintf("◀ %d時間 ▶", int(api.GuardSpaceDuration(choices[i])/time.Hour))
			if api.GuardSpaceDuration(option) < time.Hour {
				hours = fmt.Sprintf("◀ %d分 ▶", int(api.GuardSpaceDuration(choices[i])/time.Minute))
			}
			s.send("\x1b[C")
			s.waitFor(hours+" on the approval screen", 3*time.Second, func(text string) bool { return strings.Contains(text, hours) })
		}
		s.send("\r")
	}
	check := func(command, name string) string {
		t.Helper()
		status := filepath.Join(dir, name)
		send("p1", fmt.Sprintf("AI_GUARD_REQUEST_REASON=隔離した試験用の操作を確認する %q guard line -- %q; printf '%%s' $? > %q", binPath, command, status))
		return status
	}
	waitStatus := func(path, want string) {
		t.Helper()
		waitForSpaceGrantState(t, want+" in "+filepath.Base(path), func() bool {
			data, _ := os.ReadFile(path)
			return string(data) == want
		})
	}
	list := func() []api.GuardGrantInfo {
		var out api.GuardGrantsResult
		s.rpc(api.MethodGuardGrants, api.GuardGrantsParams{}, &out)
		return out.Grants
	}

	// L3 の rm を任せられるのは30分まで。人の窓口から space_24h を送っても許可は作られない。
	l3Status := check(rm, "l3")
	l3 := pending()
	shortOptions := append(append([]string{"approve"}, api.GuardSpaceShortOptions...), "reject")
	if l3.GuardSpace == nil || !slices.Equal(l3.GuardSpace.Classes, []string{"l3.rm-paths"}) || !slices.Equal(optionIDs(l3.Options), shortOptions) {
		t.Fatalf("L3 rm options: %+v", l3)
	}
	if out, err := s.cliTTY("decision", "answer", l3.DecisionID, api.GuardSpace24h); err == nil {
		t.Fatalf("space grant accepted on an L3 decision: %s", out)
	}
	if got := list(); len(got) != 0 {
		t.Fatalf("L3 decision yielded a grant: %+v", got)
	}
	answer(l3, "reject")
	waitStatus(l3Status, "1")

	firstStatus := check(l2, "first")
	first := pending()
	if first.GuardSpace == nil || !slices.Equal(first.GuardSpace.Classes, []string{"http-write"}) ||
		!slices.Contains(optionIDs(first.Options), api.GuardSpace24h) {
		t.Fatalf("missing authenticated http-write options: %+v", first)
	}
	assertSpaceAnswerRejectedFromJobAndOrphan(t, s, first.DecisionID)
	answer(first, api.GuardSpace24h)
	waitStatus(firstStatus, "0")
	grants := list()
	if len(grants) != 1 || grants[0].Class != "http-write" || time.Until(grants[0].Expires) < 24*time.Hour-time.Minute ||
		time.Until(grants[0].Expires) > 24*time.Hour {
		t.Fatalf("24-hour grant: %+v", grants)
	}
	if out, err := s.cli("guard", "grants"); err != nil || !strings.Contains(out, grants[0].WorkspaceID) || !strings.Contains(out, "\thttp-write\t") {
		t.Fatalf("list: %v %s", err, out)
	}
	st, err := os.Stat(filepath.Join(root, api.GuardGrantsFilename))
	if err != nil || st.Mode().Perm() != 0600 {
		t.Fatalf("private store: %v %v", st, err)
	}
	if out, err := s.cli("server", "live-handoff"); err != nil {
		t.Fatalf("handoff: %v %s", err, out)
	}
	if got := list(); len(got) != 1 || !got[0].Expires.Equal(grants[0].Expires) {
		t.Fatalf("grant changed during handoff: %+v", got)
	}
	report("claude")
	waitStatus(check(l2, "auto"), "0")
	asks, err := guard.ReadAsks(guard.AsksPath(root), 0)
	if err != nil || !slices.ContainsFunc(asks, func(r guard.AskRecord) bool {
		return r.Outcome == guard.OutcomeSpaceGrant && r.SpaceGrantHours == 24 && len(r.SpaceGrants) == 1
	}) || !slices.ContainsFunc(asks, func(r guard.AskRecord) bool {
		return r.Outcome == guard.OutcomeSpaceGrantAllow && r.Agent == "claude" && r.RequestReason != ""
	}) {
		t.Fatalf("grant records: %+v %v", asks, err)
	}
	// L2 の許可は、同じ行に L3 の ask があれば通さない。その行を20分任せると、同じ rm は聞かずに通る。
	mixed := check(l2+"; "+rm, "mixed")
	d := pending()
	if d.GuardSpace == nil || !slices.Equal(d.GuardSpace.Classes, []string{"http-write", "l3.rm-paths"}) || !slices.Equal(optionIDs(d.Options), shortOptions) {
		t.Fatalf("a line with an L3 ask: %+v", d)
	}
	answer(d, api.GuardSpace20m)
	waitStatus(mixed, "0")
	waitStatus(check(rm, "rm-auto"), "0")
	short := slices.IndexFunc(list(), func(g api.GuardGrantInfo) bool { return g.Class == "l3.rm-paths" })
	if short < 0 || time.Until(list()[short].Expires) > 20*time.Minute {
		t.Fatalf("20-minute grant: %+v", list())
	}
	if out, err := s.cli("guard", "grants", "--revoke", grants[0].WorkspaceID, "l3.rm-paths"); err != nil {
		t.Fatalf("revoke: %v %s", err, out)
	}

	delegate := check(gh, "delegate")
	d = pending()
	if d.GuardSpace == nil || !slices.Equal(d.GuardSpace.Classes, []string{"gh-write"}) {
		t.Fatalf("http-write grant leaked into gh-write, or gh did not qualify: %+v", d)
	}
	answer(d, api.GuardSpace12h)
	waitStatus(delegate, "0")
	for n, command := range []string{"trap : DEBUG", "rm -f " + guard.AsksPath(root)} {
		status := check(command, fmt.Sprintf("boundary-%d", n))
		d := pending()
		if d.GuardSpace == nil || !slices.Equal(optionIDs(d.Options), shortOptions) {
			t.Fatalf("guard self-protection command options: %+v", d)
		}
		answer(d, "reject")
		waitStatus(status, "1")
	}
	if out, err := s.cli("guard", "grants", "--revoke", grants[0].WorkspaceID, "http-write"); err != nil || len(list()) != 1 || list()[0].Class != "gh-write" {
		t.Fatalf("class revoke: %v %s", err, out)
	}
	// 承認画面に出したスクリプトの中身が返事の前に変わったら、スペース許可の返事でも止め、許可を残さない。
	changed := check("bash "+script, "changed")
	d = pending()
	if d.GuardSpace == nil || !slices.Equal(d.GuardSpace.Classes, []string{"http-write"}) {
		t.Fatalf("script line was not offered an http-write grant: %+v", d)
	}
	if err := os.WriteFile(script, []byte("curl -X POST https://example.invalid/changed-since-the-prompt\n"), 0600); err != nil {
		t.Fatal(err)
	}
	answer(d, api.GuardSpace12h)
	waitStatus(changed, "1")
	if got := list(); len(got) != 1 || got[0].Class != "gh-write" {
		t.Fatalf("the changed target kept its grant: %+v", got)
	}
	var moved api.WorkspaceCreatedResult
	s.rpc(api.MethodWorkspaceCreate, api.WorkspaceCreateParams{}, &moved)
	movedPane := moved.RootPane.PaneID
	s.rpc(api.MethodPaneReportAgent, api.PaneReportAgentParams{PaneID: movedPane, Source: "space-grant-move", Agent: "codex", State: "idle"}, nil)
	destination := grants[0].WorkspaceID
	s.rpc(api.MethodPaneMove, api.PaneMoveParams{PaneID: movedPane,
		Destination: api.PaneMoveDestination{Type: "new_tab", WorkspaceID: &destination},
	}, nil)
	// 上で承認した gh api の行には一時許可（180秒。鍵は gh:api:場所）も書かれるので、別の
	// サブコマンドの gh-write の行で確かめる。
	send(movedPane, fmt.Sprintf("AI_GUARD_REQUEST_REASON=隔離した移動後の許可を確認する %q guard line -- %q", binPath, "gh issue create -R example/example --title x --body y"))
	d = pending()
	if d.Origin == nil || d.Origin.PaneID != movedPane {
		t.Fatalf("the pre-move gh-write grant should not cover the moved pane: %+v", d)
	}
	answer(d, "reject")
	if out, err := s.cli("guard", "grants", "--revoke-all"); err != nil || len(list()) != 0 {
		t.Fatalf("revoke all: %v %s", err, out)
	}

}

func optionIDs(options []api.DecisionOption) []string {
	var ids []string
	for _, o := range options {
		ids = append(ids, o.ID)
	}
	return ids
}

func waitForSpaceGrantState(t *testing.T, what string, ready func() bool) {
	t.Helper()
	deadline := time.NewTimer(5 * time.Second)
	defer deadline.Stop()
	tick := time.NewTicker(20 * time.Millisecond)
	defer tick.Stop()
	for !ready() {
		select {
		case <-deadline.C:
			t.Fatalf("timed out waiting for %s", what)
		case <-tick.C:
		}
	}
}

func TestGuardSpaceGrantRejectsPaneAnswersAndRawCreation(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	s := startEnv(t, nil)
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	options := []api.DecisionOption{
		{ID: "approve", Label: "承認", Role: "approve"},
		{ID: "day_allow", Label: "1日許可", Role: "approve"},
		{ID: api.GuardSpace12h, Label: "12時間任せる", Role: "approve"},
		{ID: api.GuardSpace24h, Label: "24時間任せる", Role: "approve"},
	}
	var created api.DecisionResult
	s.rpc(api.MethodDecisionCreate, api.DecisionCreateParams{Kind: "command_guard", Title: "試験用",
		Origin: &api.DecisionOrigin{PaneID: "p1"}, GuardGrantClasses: []string{"rm"}, Options: options}, &created)
	// 生の create は、space 許可も1日許可（Origin.Cwd の下の全部に効く）も選択肢に残さない（BUG-5）。
	if created.Decision.GuardSpace != nil || len(created.Decision.Options) != 1 || created.Decision.Options[0].ID != "approve" {
		t.Fatalf("raw decision.create attached trusted grant metadata or day_allow: %+v", created)
	}
	id := created.Decision.DecisionID
	result := filepath.Join(t.TempDir(), "answers")
	var commands []string
	for _, opt := range options {
		commands = append(commands, fmt.Sprintf("%q decision answer %s %s >> %q 2>&1", binPath, id, opt.ID, result))
	}
	s.rpc(api.MethodPaneSendInput, api.PaneSendInputParams{PaneID: "p1", Text: strings.Join(commands, "; "), Keys: []string{"Enter"}}, nil)
	s.waitFor("four denied pane answers", 5*time.Second, func(string) bool {
		b, _ := os.ReadFile(result)
		return strings.Count(string(b), "permission_denied") == len(options)
	})
	if out, err := s.cli("decision", "answer", id, api.GuardSpace24h); err == nil || !strings.Contains(out, "permission_denied") {
		t.Fatalf("raw decision granted by outside client: %v %s", err, out)
	}
	if out, err := s.cliTTY("decision", "answer", id, "approve"); err != nil {
		t.Fatalf("outside approval denied: %v %s", err, out)
	}
	var grants api.GuardGrantsResult
	s.rpc(api.MethodGuardGrants, api.GuardGrantsParams{}, &grants)
	if len(grants.Grants) != 0 {
		t.Fatalf("raw decision yielded a grant: %+v", grants)
	}
}

func assertSpaceAnswerRejectedFromJobAndOrphan(t *testing.T, s *session, id string) {
	t.Helper()
	jobResult := filepath.Join(t.TempDir(), "job-answer")
	s.rpc(api.MethodRunStart, api.RunStartParams{Completion: "none", Argv: []string{
		"/bin/sh", "-c", `exec "$1" --session "$2" decision answer "$3" space_24h > "$4" 2>&1`, "job", binPath, s.name, id, jobResult,
	}}, nil)
	orphanResult := filepath.Join(t.TempDir(), "orphan-answer")
	parent := exec.Command("/bin/sh", "-c", `
		/bin/sh -c 'while kill -0 "$1" 2>/dev/null; do sleep .02; done
		exec "$2" --session "$3" decision answer "$4" space_24h > "$5" 2>&1' orphan "$$" "$@" </dev/null >/dev/null 2>&1 &
	`, "parent", binPath, s.name, id, orphanResult)
	parent.Env = append(os.Environ(), "IKESU_STATE_DIR="+s.stateDir)
	if err := parent.Run(); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{jobResult, orphanResult} {
		waitForSpaceGrantState(t, "server denies "+filepath.Base(path), func() bool {
			b, _ := os.ReadFile(path)
			return strings.Contains(string(b), "permission_denied")
		})
	}
}

// Uses the shipped bridge and a headless panel helper. Startup, handoff and
// daemon restart use real detached jobs, which may take more than five seconds.
// Several refreshes at once: each may find that another one already replaced
// the bridge between two of its looks, and all of them must succeed.
func TestConcurrentBridgeRefreshes(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("the headless Mac Dialog bridge requires macOS")
	}
	if runIsolatedParallel(t) {
		return
	}
	helper := filepath.Join(t.TempDir(), "dialog-helper")
	if err := os.WriteFile(helper, []byte("#!/bin/sh\nprintf '{\"result\":\"later\"}\\n'\n"), 0700); err != nil {
		t.Fatal(err)
	}
	helperJSON, err := json.Marshal([]string{helper})
	if err != nil {
		t.Fatal(err)
	}
	s := startEnv(t, map[string]string{"MAC_DIALOG_HELPER_CMD": string(helperJSON), "MAC_DIALOG_PRESENT_DELAY_MS": "0"})
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	state := filepath.Join(s.stateDir, "plugins", "kazuph.mac-dialog-decisions")
	manifest, err := filepath.Abs("../../apps/mac-dialog-decisions")
	if err != nil {
		t.Fatal(err)
	}
	s.rpc("plugin.link", map[string]any{"path": manifest}, nil)
	// A bridge the server does not know, so that every refresh replaces it.
	var manual api.RunStartedResult
	s.rpc(api.MethodRunStart, api.RunStartParams{Completion: "none", Label: "mac-dialog-decisions", Argv: []string{
		"env", "IKESU_PLUGIN_STATE_DIR=" + state, "IKESU_BIN_PATH=" + binPath,
		"IKESU_SOCKET_PATH=" + api.APISocketPath(filepath.Join(s.stateDir, s.name)), "IKESU_SOCKET_EXPLICIT=1",
		"MAC_DIALOG_HELPER_CMD=" + string(helperJSON), "MAC_DIALOG_PRESENT_DELAY_MS=0", binPath, "bridge", "mac-dialog", "run",
	}}, &manual)
	t.Cleanup(func() { _, _ = s.cli("run", "cancel", manual.Job) })
	var old core.DaemonInfo
	waitForSpaceGrantState(t, "unregistered bridge startup", func() bool {
		var alive bool
		old, alive = core.OwnerAlive(state)
		return alive
	})
	t.Cleanup(func() {
		if info, alive := core.OwnerAlive(state); alive {
			_ = syscall.Kill(info.PID, syscall.SIGTERM)
			waitForSpaceGrantState(t, "bridge cleanup", func() bool { return !core.LockHeld(state) })
		}
	})
	const refreshes = 3
	results := make(chan string, refreshes)
	for range refreshes {
		go func() {
			out, err := s.cli("guard", "bridge-refresh")
			if err != nil || !strings.Contains(out, "registered") {
				results <- fmt.Sprintf("%v %s", err, out)
				return
			}
			results <- ""
		}()
	}
	for range refreshes {
		if failure := <-results; failure != "" {
			t.Errorf("bridge refresh: %s", failure)
		}
	}
	now, alive := core.OwnerAlive(state)
	var status api.GuardBridgeStatusResult
	s.rpc(api.MethodGuardBridgeStatus, api.GuardBridgeStatusParams{PID: now.PID}, &status)
	if !alive || now.PID == old.PID || !status.Registered {
		t.Fatalf("after the refreshes: %+v alive=%v registered=%v", now, alive, status.Registered)
	}
}

func TestGuardSpaceGrantRealBridgeRegistration(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("the headless Mac Dialog bridge requires macOS")
	}
	if runIsolatedParallel(t) {
		return
	}
	dir := t.TempDir()
	choice := filepath.Join(dir, "selected-option")
	spec := filepath.Join(dir, "last-dialog")
	helper := filepath.Join(dir, "dialog-helper")
	script := fmt.Sprintf("#!/bin/sh\n/bin/cp \"$1\" %q\n"+
		"if test -f %q; then\n"+
		"  option=$(/bin/cat %q)\n"+
		"  printf '{\"result\":\"answer\",\"option_ids\":[\"%%s\"]}\\n' \"$option\"\n"+
		"else\n  printf '{\"result\":\"later\"}\\n'\nfi\n", spec, choice, choice)
	if err := os.WriteFile(helper, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	helperJSON, err := json.Marshal([]string{helper})
	if err != nil {
		t.Fatal(err)
	}
	s := startEnv(t, map[string]string{"MAC_DIALOG_HELPER_CMD": string(helperJSON), "MAC_DIALOG_PRESENT_DELAY_MS": "0"})
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	const pluginID = "kazuph.mac-dialog-decisions"
	state := filepath.Join(s.stateDir, "plugins", pluginID)
	socket := api.APISocketPath(filepath.Join(s.stateDir, s.name))
	bridgeStatus := func(pid int) bool {
		t.Helper()
		var out api.GuardBridgeStatusResult
		s.rpc(api.MethodGuardBridgeStatus, api.GuardBridgeStatusParams{PID: pid}, &out)
		return out.Registered
	}
	startManual := api.RunStartParams{Completion: "none", Label: "mac-dialog-decisions", Argv: []string{
		"env", "IKESU_PLUGIN_STATE_DIR=" + state, "IKESU_BIN_PATH=" + binPath,
		"IKESU_SOCKET_PATH=" + socket, "IKESU_SOCKET_EXPLICIT=1", "MAC_DIALOG_HELPER_CMD=" + string(helperJSON),
		"MAC_DIALOG_PRESENT_DELAY_MS=0", binPath, "bridge", "mac-dialog", "run",
	}}
	var manual api.RunStartedResult
	s.rpc(api.MethodRunStart, startManual, &manual)
	t.Cleanup(func() { _, _ = s.cli("run", "cancel", manual.Job) })
	var old core.DaemonInfo
	waitForSpaceGrantState(t, "unregistered bridge startup", func() bool {
		var alive bool
		old, alive = core.OwnerAlive(state)
		return alive
	})
	if bridgeStatus(old.PID) {
		t.Fatal("ordinary job with bridge executable, argv and label was registered")
	}

	// Keep the guard's pane out of the focused display so the bridge receives it.
	s.rpc(api.MethodWorkspaceCreate, api.WorkspaceCreateParams{Focus: true}, nil)
	s.rpc(api.MethodPaneReportAgent, api.PaneReportAgentParams{PaneID: "p1", Source: "bridge-grant-e2e", Agent: "codex", State: "idle"}, nil)
	// A day permit is never offered for HOME itself (the test shell starts
	// there), so run the guarded lines from a project directory below it.
	s.rpc(api.MethodPaneSendInput, api.PaneSendInputParams{PaneID: "p1", Text: "mkdir -p guard-project && cd guard-project", Keys: []string{"Enter"}}, nil)
	// L3 は毎回聞く（2026-12-14 店長の決定）ので、スペース許可を出す行は L2 の行（実行されても
	// 害の無い .invalid への POST。guard line は判定だけで実行しない）。l3Line は L3 の行。
	const l2Line = "curl -X POST https://example.invalid/guard-fixture"
	const l3Line = "timeout 5 /bin/echo guard-fixture"
	sendLine := func(line string) {
		s.rpc(api.MethodPaneSendInput, api.PaneSendInputParams{PaneID: "p1", Text: fmt.Sprintf(
			"AI_GUARD_REQUEST_REASON=隔離した試験用の操作を確認する %q guard line -- %q", binPath, line), Keys: []string{"Enter"}}, nil)
	}
	sendGuardLine := func() { sendLine(l2Line) }
	sendGuardLine()
	var unregistered core.DialogSpec
	waitForSpaceGrantState(t, "unregistered bridge prompt", func() bool {
		data, err := os.ReadFile(spec)
		return err == nil && json.Unmarshal(data, &unregistered) == nil && unregistered.DecisionID != ""
	})
	if slices.ContainsFunc(unregistered.Options, func(o core.SpecOption) bool { return api.GuardSpaceDuration(o.ID) > 0 }) {
		t.Fatalf("unregistered bridge showed a space option: %+v", unregistered.Options)
	}
	deny := "reject"
	s.rpc(api.MethodDecisionAnswer, api.DecisionAnswerParams{DecisionID: unregistered.DecisionID, OptionID: &deny}, nil)

	manifest, err := filepath.Abs("../../apps/mac-dialog-decisions")
	if err != nil {
		t.Fatal(err)
	}
	s.rpc("plugin.link", map[string]any{"path": manifest}, nil)
	if out, err := s.cli("server", "live-handoff"); err != nil {
		t.Fatalf("handoff: %v %s", err, out)
	}
	if out, err := s.cli("guard", "bridge-refresh"); err != nil || !strings.Contains(out, "registered") {
		t.Fatalf("upgrade bridge refresh: %v %s", err, out)
	}
	registered, alive := core.OwnerAlive(state)
	if !alive || registered.PID == old.PID || !bridgeStatus(registered.PID) {
		t.Fatalf("official bridge did not replace the previous PID: %+v", registered)
	}
	t.Cleanup(func() {
		if info, alive := core.OwnerAlive(state); alive && info.PID == registered.PID {
			if err := syscall.Kill(info.PID, syscall.SIGTERM); err != nil && err != syscall.ESRCH {
				t.Error(err)
			}
			waitForSpaceGrantState(t, "bridge cleanup", func() bool { return !core.LockHeld(state) })
		}
	})
	if out, err := s.cli("server", "live-handoff"); err != nil || !bridgeStatus(registered.PID) {
		t.Fatalf("registered bridge was lost on handoff: %v %s", err, out)
	}

	// l3Line is an L3 guard-boundary command: the guard offers no day permit
	// there, and space grants of 30 minutes at most (owner, 2026-12-25).
	seen := map[string]bool{}
	var before api.DecisionListResult
	s.rpc(api.MethodDecisionList, api.DecisionListParams{}, &before)
	for _, d := range before.Decisions {
		seen[d.DecisionID] = true
	}
	sendLine(l3Line)
	var offered api.Decision
	waitForSpaceGrantState(t, "guard decision for the day-permit check", func() bool {
		var list api.DecisionListResult
		s.rpc(api.MethodDecisionList, api.DecisionListParams{}, &list)
		for _, d := range list.Decisions {
			if d.Kind == "command_guard" && !seen[d.DecisionID] {
				offered = d
				return true
			}
		}
		return false
	})
	if slices.ContainsFunc(offered.Options, func(o api.DecisionOption) bool { return o.ID == "day_allow" }) || offered.GuardSpace == nil ||
		!slices.Equal(optionIDs(offered.Options), append(append([]string{"approve"}, api.GuardSpaceShortOptions...), "reject")) {
		t.Fatalf("options on an L3 guard line: %+v", offered)
	}
	if offered.Status == "pending" {
		reject := "reject"
		s.rpc(api.MethodDecisionAnswer, api.DecisionAnswerParams{DecisionID: offered.DecisionID, OptionID: &reject}, nil)
	}
	for _, opt := range []string{"approve", api.GuardSpace24h} {
		if err := os.WriteFile(choice, []byte(opt), 0600); err != nil {
			t.Fatal(err)
		}
		if opt == "approve" {
			s.rpc(api.MethodDecisionCreate, api.DecisionCreateParams{Kind: "command_guard", Title: "bridge fixture",
				Options: []api.DecisionOption{{ID: opt, Label: opt, Role: "approve"}},
			}, nil)
		} else {
			// The server offers day_allow and space grants only on decisions
			// that came through the guard itself, never on a raw create.
			sendGuardLine()
		}
		waitForSpaceGrantState(t, "bridge answer "+opt, func() bool {
			var list api.DecisionListResult
			s.rpc(api.MethodDecisionList, api.DecisionListParams{Status: "answered"}, &list)
			return slices.ContainsFunc(list.Decisions, func(d api.Decision) bool {
				return d.Answer != nil && d.Answer.OptionID != nil && *d.Answer.OptionID == opt && strings.Contains(d.Answer.Responder, "mac-dialog")
			})
		})
	}
}
