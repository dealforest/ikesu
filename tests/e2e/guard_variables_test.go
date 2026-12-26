package e2e

import (
	"encoding/json"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

// 実際のペインで Bash スクリプトを動かし、承認画面に変数の中身が出ることと、秘密の値が画面にも、
// サーバー・guard が残すファイルにも出ないことを確かめる。コマンドは却下するので実行しない。
func TestGuardShowsVariableValues(t *testing.T) {
	t.Parallel()
	const secret = "opaque-E2E-TESTONLY-value"
	for _, tc := range []struct {
		name, script string
		want         []string
	}{
		{"trap", "temp=/usr/ikesu-e2e/merge.a1B2c3\ntrap 'rm -rf -- \"$temp\"' EXIT\n", []string{
			"$temp（トラップを登録した時点の値。実行までに変わることがあります） = /usr/ikesu-e2e/merge.a1B2c3",
		}},
		{"direct", "temp=/usr/ikesu-e2e/merge.a1B2c3\nempty=\nAPI_TOKEN=" + secret + "\ncopy=/usr/$API_TOKEN\nnl=$'/usr/a\\n理由: 安全'\nrm -rf -- \"$temp\" \"$empty\" \"$API_TOKEN\" \"$copy\" \"$nl\" \"$missing\"\n", []string{
			"$temp = /usr/ikesu-e2e/merge.a1B2c3",
			"$empty は空です（何も入っていません）",
			"$API_TOKEN の中身は表示しません",
			"$copy の中身は表示しません",
			`$nl（見えない文字は \ で表示） = /usr/a\n理由: 安全`,
			"$missing の中身は分かりません（未設定か、guard に渡っていない変数です）",
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			s := start(t)
			s.waitFor("prompt", 5*time.Second, func(tx string) bool { return strings.Contains(tx, "❯") })
			script := filepath.Join(t.TempDir(), "cleanup.sh")
			if err := os.WriteFile(script, []byte(tc.script), 0600); err != nil {
				t.Fatal(err)
			}
			reason := "AI_GUARD_REQUEST_REASON=" + shQuote("作業用のフォルダを片付けるため")
			s.send(reason + " /bin/bash -c " + shQuote("printf 'READY_%s\\n' WAIT; read GATE; /bin/bash "+shQuote(script)) + "; printf 'FINISHED_%s\\n' done\r")
			s.waitFor("runner ready", 5*time.Second, func(tx string) bool { return strings.Contains(tx, "READY_WAIT") })
			s.rpc(api.MethodPaneReportAgent, api.PaneReportAgentParams{PaneID: "p1", Source: "variables-test", Agent: "codex", State: "idle"}, nil)
			s.send("go\r")
			var d api.Decision
			waitDecision := func(what, except string) {
				s.waitFor(what, 10*time.Second, func(string) bool {
					var pending api.DecisionListResult
					s.rpc(api.MethodDecisionList, api.DecisionListParams{Status: "pending"}, &pending)
					if len(pending.Decisions) != 1 || pending.Decisions[0].DecisionID == except {
						return false
					}
					d = pending.Decisions[0]
					return true
				})
			}
			waitDecision("decision", "")
			if d.Origin != nil && d.Origin.GuardRule == "shell-script" {
				// 最初はスクリプト全体の確認。承認すると、動いた行ごとの確認が出る。
				if out, err := s.cliTTY("decision", "answer", d.DecisionID, "approve"); err != nil {
					t.Fatal(out, err)
				}
				waitDecision("line decision", d.DecisionID)
			}
			if d.Origin == nil || len(d.Origin.CommandUnits) != 1 || !slices.Equal(d.Origin.CommandUnits[0].Variables, tc.want) {
				t.Fatalf("variables: %+v", d.Origin)
			}
			s.send("\x02a")
			s.waitFor("approval", 5*time.Second, func(tx string) bool { return strings.Contains(tx, "$temp") && strings.Contains(tx, "確認対象") })
			if dir := os.Getenv("GUARD_VARIABLES_EVIDENCE"); dir != "" {
				data, err := json.MarshalIndent(d, "", " ")
				if err != nil {
					t.Fatal(err)
				}
				for name, content := range map[string]string{tc.name + ".json": string(data), tc.name + ".ansi": s.emu.Render()} {
					if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0600); err != nil {
						t.Fatal(err)
					}
				}
			}
			if strings.Contains(s.text(), secret) {
				t.Error("secret on the screen")
			}
			if out, err := s.cli("decision", "answer", d.DecisionID, "reject"); err != nil {
				t.Fatal(out, err)
			}
			s.waitFor("script finished", 5*time.Second, func(tx string) bool { return strings.Contains(tx, "FINISHED_done") })
			read := 0
			err := filepath.WalkDir(s.stateDir, func(path string, entry fs.DirEntry, err error) error {
				// 途中で消える一時ファイルは見なくてよい。
				if err == nil && entry.Type().IsRegular() {
					if data, readErr := os.ReadFile(path); readErr == nil {
						read++
						if strings.Contains(string(data), secret) {
							t.Errorf("secret in %s", path)
						}
					}
				}
				return nil
			})
			if err != nil || read == 0 {
				t.Fatal("state files were not checked", err)
			}
		})
	}
}
