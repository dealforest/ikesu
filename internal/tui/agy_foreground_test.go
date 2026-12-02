package tui

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/status"
	"github.com/kazuph/ikesu/internal/teststate"
)

func TestAgyForegroundStatusAfterCodexReport(t *testing.T) {
	teststate.Lock(t)
	a := specRuntimeApp(t)
	dir := t.TempDir()
	agy := filepath.Join(dir, "agy")
	script := `#!/bin/sh
printf '⠇  Running command...\r\n────────────\r\n>\r\n────────────\r\n  ● [22:07:56] background task running\r\n────────────\r\nesc to cancel   auto · Gemini 4 Argon · low · 1 task(s) · /tasks\r\n'
read -r next
printf '\033[2J\033[H────────────\r\n>\r\n────────────\r\n  ● [22:07:56] background task running\r\n────────────\r\n? for shortcuts   auto · Gemini 4 Argon · low · 1 task(s) · /tasks\r\n'
read -r done
`
	if err := os.WriteFile(agy, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	r := a.innerRect(1)
	p, err := a.sup.SpawnWith(1, dir, r.W, r.H, nil, []string{agy})
	if err != nil {
		t.Fatal(err)
	}
	p.SetAgent("codex")
	a.SetReportedSource(1, "codex", "idle", "codex")

	waitScreen := func(text string) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			p.PollProcess()
			if p.Snapshot().ForegroundAgent == "agy" && strings.Contains(p.ScreenText(), text) {
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
		t.Fatalf("foreground agy did not paint %q: %+v\n%s", text, p.Snapshot(), p.ScreenText())
	}
	waitScreen("Running command")
	a.RecordSession(1, AgentRecord{Agent: "agy", Kind: "id", Value: "agy-session", Source: "observed:file"})
	if snap := a.paneSnaps()[1]; snap.Agent != "agy" || snap.Restore != "saved session" {
		t.Fatalf("live agy saved session hidden by old report: %+v", snap)
	}
	now := time.Now()
	a.detectPane(1, false, now)
	a.detectPane(1, false, now.Add(status.StartupGrace))
	assertReportedBlockerRender(t, a, "working")

	if _, err := p.WriteToPTY([]byte("\n")); err != nil {
		t.Fatal(err)
	}
	waitScreen("? for shortcuts")
	a.detectPane(1, true, now.Add(status.StartupGrace+time.Millisecond))
	assertReportedBlockerRender(t, a, "idle")

	if p.Snapshot().AgentID != "codex" {
		t.Fatal("stored agent override was changed")
	}
	if agent, state, ok := a.Reported(1); !ok || agent != "codex" || state != "idle" {
		t.Fatalf("stored report was changed: %s %s %t", agent, state, ok)
	}
}

func TestAgyTallScrolledQuestionDetectedOnlyWithLiveFooter(t *testing.T) {
	teststate.Lock(t)
	a := specRuntimeApp(t)
	dir := t.TempDir()
	agy := filepath.Join(dir, "agy")
	var tallBody []string
	tallBody = append(tallBody,
		"Question",
		"────────────────────────────────────────────",
		"",
		"Question 1/1: 採用するアイコンを選びますか？",
		"",
	)
	for n := 1; n <= 18; n++ {
		tallBody = append(tallBody, fmt.Sprintf("補足行 %02d: 長い質問文がスクロールバックへ流れたケース", n))
	}
	tallBody = append(tallBody,
		"",
		"> 1. (Recommended) 新しいアイコン",
		"  2. 従来のアイコン",
		"  3. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                 auto · Gemini 4 Neon",
	)
	script := "#!/bin/sh\n" +
		"printf '" + strings.Join(tallBody, "\\r\\n") + "\\r\\n'\n" +
		"read -r next\n" +
		"printf '\\r\\n────────────\\r\\n>\\r\\n────────────\\r\\n? for shortcuts\\r\\n'\n" +
		"read -r done\n"
	if err := os.WriteFile(agy, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	p, err := a.sup.SpawnWith(1, dir, 70, 12, nil, []string{agy})
	if err != nil {
		t.Fatal(err)
	}
	waitScreen := func(text string) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			p.PollProcess()
			if p.Snapshot().ForegroundAgent == "agy" && strings.Contains(p.ScreenText(), text) {
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
		t.Fatalf("foreground agy did not paint %q: %+v\n%s", text, p.Snapshot(), p.ScreenText())
	}
	waitScreen("esc to cancel")
	now := time.Now()
	a.detectPane(1, false, now)
	a.detectPane(1, false, now.Add(status.StartupGrace))
	if got := a.PaneAgentStatusKey(1); got != "blocked" {
		t.Fatalf("tall scrolled agy question status = %q, want blocked", got)
	}
	if _, err := p.WriteToPTY([]byte("\n")); err != nil {
		t.Fatal(err)
	}
	waitScreen("? for shortcuts")
	a.detectPane(1, true, now.Add(status.StartupGrace+time.Millisecond))
	if got := a.PaneAgentStatusKey(1); got == "blocked" {
		t.Fatalf("agy idle after tall question still blocked: %q", got)
	}
}

func TestAgyIdleAfterPermissionHistoryDoesNotReblockOnNavigateText(t *testing.T) {
	teststate.Lock(t)
	a := specRuntimeApp(t)
	dir := t.TempDir()
	agy := filepath.Join(dir, "agy")
	script := "#!/bin/sh\n" +
		"printf 'Requesting permission for: echo hi\\r\\nDo you want to proceed?\\r\\n'\n" +
		"printf 'log1\\r\\nlog2\\r\\nlog3\\r\\nlog4\\r\\nlog5\\r\\nlog6\\r\\n'\n" +
		"printf 'Question 1/1: ok?\\r\\n> 1. Yes\\r\\n  2. Write-in...\\r\\n  ↑/↓ Navigate · enter Select · esc Skip\\r\\n'\n" +
		"printf '────────────\\r\\n>\\r\\n────────────\\r\\n? for shortcuts\\r\\n'\n" +
		"read -r done\n"
	if err := os.WriteFile(agy, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	p, err := a.sup.SpawnWith(1, dir, 80, 12, nil, []string{agy})
	if err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		p.PollProcess()
		if p.Snapshot().ForegroundAgent == "agy" && strings.Contains(p.ScreenText(), "? for shortcuts") {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	now := time.Now()
	a.detectPane(1, false, now)
	a.detectPane(1, false, now.Add(status.StartupGrace))
	if got := a.PaneAgentStatusKey(1); got != "idle" {
		t.Fatalf("idle agy after permission history reblocked: %q", got)
	}
}
