package main

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestAssureDeltaWorkflowIdentifyAndReport(t *testing.T) {
	wfPath := filepath.Join("..", "..", "..", "..", ".github", "workflows", "assure-delta.yml")
	raw, err := os.ReadFile(wfPath)
	if err != nil {
		t.Fatal(err)
	}
	wf, err := yamlMap(raw)
	if err != nil {
		t.Fatalf("parse assure-delta.yml: %v", err)
	}
	jobs := child(wf, "jobs")
	job, _ := jobs["assure-delta"].(map[string]any)
	steps := workflowSteps(job["steps"])
	if len(steps) < 2 {
		t.Fatalf("unexpected step count: %d", len(steps))
	}
	identifyStep := steps[0].fields
	reportStep := steps[len(steps)-1].fields
	identifyRun, _ := identifyStep["run"].(string)
	reportRun, _ := reportStep["run"].(string)
	reportIf, _ := reportStep["if"].(string)
	if !strings.Contains(reportIf, "always()") || !strings.Contains(reportIf, "env.ASSURE_HEAD != ''") {
		t.Fatalf("report step must run even if identification fails: if=%q", reportIf)
	}
	if strings.Contains(reportIf, "ASSURE_IDENTIFIED") {
		t.Fatalf("report step must not skip failure reporting when identification fails: if=%q", reportIf)
	}

	const (
		repo       = "kazuph/ikesu"
		headSHA    = "a786f314a28fb6bb15fc76f49101b7ed80e84003"
		otherSHA   = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
		baseSHA    = "32f2a1bcd6c3904c1e0a5ff80e53d792835651de"
		otherBase  = "4444444444444444444444444444444444444444"
		runCreated = "2026-12-27T10:00:00Z"
	)

	makePR := func(num int, state, head, base, headRef, headRepo, baseRepo, updated string) map[string]any {
		var hr any
		if headRepo != "" {
			hr = map[string]any{"full_name": headRepo}
		}
		return map[string]any{
			"number":     num,
			"state":      state,
			"updated_at": updated,
			"head":       map[string]any{"sha": head, "ref": headRef, "repo": hr},
			"base":       map[string]any{"sha": base, "repo": map[string]any{"full_name": baseRepo}},
		}
	}
	mustJSON := func(v any) string {
		t.Helper()
		b, err := json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}

	type scenario struct {
		name           string
		pullsJSON      string
		headRepo       string
		headBranch     string
		openPulls      []map[string]any
		branchPulls    []map[string]any
		forbidPullsAPI bool
		priorStatus    string
		wantOK         bool
		wantPR         string
		wantBase       string
		wantFinalState string
	}

	fork53 := makePR(53, "open", headSHA, baseSHA, "feature/ios-app", "dealforest/ikesu", repo, "2026-12-27T09:59:00Z")
	cases := []scenario{
		{
			name:           "same_repo_uses_event_without_extra_api",
			pullsJSON:      mustJSON([]map[string]any{{"number": 67, "head": map[string]any{"sha": headSHA}, "base": map[string]any{"sha": baseSHA}}}),
			headRepo:       repo,
			headBranch:     "perf/guard",
			forbidPullsAPI: true,
			wantOK:         true,
			wantPR:         "67",
			wantBase:       baseSHA,
			wantFinalState: "success",
		},
		{
			name:           "fork_unique_open_pr_resolves",
			pullsJSON:      "[]",
			headRepo:       "dealforest/ikesu",
			headBranch:     "feature/ios-app",
			openPulls:      []map[string]any{fork53},
			branchPulls:    []map[string]any{fork53},
			wantOK:         true,
			wantPR:         "53",
			wantBase:       baseSHA,
			wantFinalState: "success",
		},
		{
			name:           "fork_zero_matches_overwrites_prior_success_with_failure",
			pullsJSON:      "[]",
			headRepo:       "dealforest/ikesu",
			headBranch:     "feature/ios-app",
			openPulls:      nil,
			branchPulls:    nil,
			priorStatus:    "success",
			wantOK:         false,
			wantFinalState: "failure",
		},
		{
			name:       "fork_two_open_prs_same_sha_overwrites_prior_success_with_failure",
			pullsJSON:  "[]",
			headRepo:   "dealforest/ikesu",
			headBranch: "feature/ios-app",
			openPulls: []map[string]any{
				fork53,
				makePR(99, "open", headSHA, otherBase, "other", "other/ikesu", repo, "2026-12-27T09:59:00Z"),
			},
			branchPulls:    []map[string]any{fork53},
			priorStatus:    "success",
			wantOK:         false,
			wantFinalState: "failure",
		},
		{
			name:       "fork_closed_original_plus_retargeted_open_rejected",
			pullsJSON:  "[]",
			headRepo:   "dealforest/ikesu",
			headBranch: "feature/ios-app",
			openPulls: []map[string]any{
				makePR(99, "open", headSHA, otherBase, "feature/ios-app", "dealforest/ikesu", repo, "2026-12-27T10:01:00Z"),
			},
			branchPulls: []map[string]any{
				makePR(53, "closed", headSHA, baseSHA, "feature/ios-app", "dealforest/ikesu", repo, "2026-12-27T10:00:30Z"),
				makePR(99, "open", headSHA, otherBase, "feature/ios-app", "dealforest/ikesu", repo, "2026-12-27T10:01:00Z"),
			},
			priorStatus:    "success",
			wantOK:         false,
			wantFinalState: "failure",
		},
		{
			name:       "fork_original_head_updated_after_run_start_rejected",
			pullsJSON:  "[]",
			headRepo:   "dealforest/ikesu",
			headBranch: "feature/ios-app",
			openPulls: []map[string]any{
				makePR(99, "open", headSHA, otherBase, "feature/ios-app", "dealforest/ikesu", repo, "2026-12-27T09:59:00Z"),
			},
			branchPulls: []map[string]any{
				makePR(53, "closed", otherSHA, baseSHA, "feature/ios-app", "dealforest/ikesu", repo, "2026-12-27T10:01:00Z"),
				makePR(99, "open", headSHA, otherBase, "feature/ios-app", "dealforest/ikesu", repo, "2026-12-27T09:59:00Z"),
			},
			priorStatus:    "success",
			wantOK:         false,
			wantFinalState: "failure",
		},
		{
			name:           "fork_missing_head_repo_rejected",
			pullsJSON:      "[]",
			headRepo:       "",
			headBranch:     "feature/ios-app",
			openPulls:      []map[string]any{fork53},
			branchPulls:    []map[string]any{fork53},
			priorStatus:    "success",
			wantOK:         false,
			wantFinalState: "failure",
		},
		{
			name:       "fork_deleted_head_repo_null_rejected",
			pullsJSON:  "[]",
			headRepo:   "dealforest/ikesu",
			headBranch: "feature/ios-app",
			openPulls: []map[string]any{
				makePR(53, "open", headSHA, baseSHA, "feature/ios-app", "", repo, "2026-12-27T09:59:00Z"),
			},
			branchPulls: []map[string]any{
				makePR(53, "open", headSHA, baseSHA, "feature/ios-app", "", repo, "2026-12-27T09:59:00Z"),
			},
			priorStatus:    "success",
			wantOK:         false,
			wantFinalState: "failure",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			td := t.TempDir()
			ghEnvPath := filepath.Join(td, "github_env")
			if err := os.WriteFile(ghEnvPath, nil, 0o600); err != nil {
				t.Fatal(err)
			}
			statusesPath := filepath.Join(td, "statuses.log")
			if tc.priorStatus != "" {
				if err := os.WriteFile(statusesPath, []byte(tc.priorStatus+"\n"), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			openPath := filepath.Join(td, "open.json")
			branchPath := filepath.Join(td, "branch.json")
			if err := os.WriteFile(openPath, []byte(mustJSON([][]map[string]any{tc.openPulls})), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(branchPath, []byte(mustJSON([][]map[string]any{tc.branchPulls})), 0o600); err != nil {
				t.Fatal(err)
			}
			forbid := "0"
			if tc.forbidPullsAPI {
				forbid = "1"
			}
			fakeBin := filepath.Join(td, "bin")
			if err := os.MkdirAll(fakeBin, 0o700); err != nil {
				t.Fatal(err)
			}
			fakeGH := filepath.Join(fakeBin, "gh")
			ghScript := `#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == *"state=open"* ]]; then
  [[ "` + forbid + `" == "0" ]] || { echo "unexpected pulls API call" >&2; exit 98; }
  cat "` + openPath + `"
elif [[ "$*" == *"state=all"* ]]; then
  [[ "` + forbid + `" == "0" ]] || { echo "unexpected pulls API call" >&2; exit 98; }
  cat "` + branchPath + `"
elif [[ "$*" == *"/statuses/"* ]]; then
  for arg in "$@"; do
    if [[ "$arg" == state=* ]]; then
      echo "${arg#state=}" >> "` + statusesPath + `"
    fi
  done
else
  echo "unexpected gh call: $*" >&2
  exit 99
fi
`
			if err := os.WriteFile(fakeGH, []byte(ghScript), 0o700); err != nil {
				t.Fatal(err)
			}

			baseEnv := append(os.Environ(),
				"PATH="+fakeBin+":"+os.Getenv("PATH"),
				"GITHUB_REPOSITORY="+repo,
				"GITHUB_ENV="+ghEnvPath,
				"GH_TOKEN=dummy",
				"PULLS="+tc.pullsJSON,
				"ASSURE_HEAD="+headSHA,
				"HEAD_REPO="+tc.headRepo,
				"HEAD_BRANCH="+tc.headBranch,
				"RUN_CREATED_AT="+runCreated,
				"RUN_URL=https://github.com/kazuph/ikesu/actions/runs/999",
			)

			cmd := exec.Command("bash", "-euo", "pipefail", "-c", identifyRun)
			cmd.Env = baseEnv
			out, err := cmd.CombinedOutput()
			gotOK := err == nil
			if gotOK != tc.wantOK {
				t.Fatalf("identify ok=%v want=%v err=%v out=%s", gotOK, tc.wantOK, err, string(out))
			}

			envData, err := os.ReadFile(ghEnvPath)
			if err != nil {
				t.Fatal(err)
			}
			if tc.wantOK {
				if !strings.Contains(string(envData), "ASSURE_PR="+tc.wantPR+"\n") ||
					!strings.Contains(string(envData), "ASSURE_BASE="+tc.wantBase+"\n") ||
					!strings.Contains(string(envData), "ASSURE_MERGE_REF=refs/pull/"+tc.wantPR+"/merge\n") {
					t.Fatalf("unexpected GITHUB_ENV:\n%s", string(envData))
				}
			}

			// Always run the Report step just as GitHub Actions does under `if: always() && env.ASSURE_HEAD != ''`.
			jobStatus := "failure"
			if gotOK {
				jobStatus = "success"
			}
			repCmd := exec.Command("bash", "-euo", "pipefail", "-c", reportRun)
			repCmd.Env = append(baseEnv, "JOB_STATUS="+jobStatus)
			if repOut, err := repCmd.CombinedOutput(); err != nil {
				t.Fatalf("report step failed: %v\n%s", err, string(repOut))
			}

			statusBytes, err := os.ReadFile(statusesPath)
			if err != nil {
				t.Fatal(err)
			}
			lines := strings.Split(strings.TrimSpace(string(statusBytes)), "\n")
			last := lines[len(lines)-1]
			if last != tc.wantFinalState {
				t.Fatalf("final commit status=%q want=%q (history=%v)", last, tc.wantFinalState, lines)
			}
		})
	}
}

func TestAssureDeltaWorkflowForkCheckoutAndEnvHardening(t *testing.T) {
	wfPath := filepath.Join("..", "..", "..", "..", ".github", "workflows", "assure-delta.yml")
	raw, err := os.ReadFile(wfPath)
	if err != nil {
		t.Fatal(err)
	}
	wf, err := yamlMap(raw)
	if err != nil {
		t.Fatalf("parse assure-delta.yml: %v", err)
	}
	jobs := child(wf, "jobs")
	job, _ := jobs["assure-delta"].(map[string]any)
	env := child(job, "env")
	if got := env["GOPROXY"]; got != "https://proxy.golang.org" {
		t.Errorf("jobs.assure-delta.env.GOPROXY = %#v, want %q", got, "https://proxy.golang.org")
	}
	if got := env["GOVCS"]; got != "*:off" {
		t.Errorf("jobs.assure-delta.env.GOVCS = %#v, want %q", got, "*:off")
	}

	steps := workflowSteps(job["steps"])
	var baseCount, mergedCount int
	for _, s := range steps {
		uses, _ := s.fields["uses"].(string)
		if !strings.HasPrefix(uses, "actions/checkout@") {
			continue
		}
		with := child(s.fields, "with")
		path, _ := with["path"].(string)
		ref, _ := with["ref"].(string)
		allow, hasAllow := with["allow-unsafe-pr-checkout"]
		switch path {
		case "base":
			baseCount++
			if ref != "${{ env.ASSURE_BASE }}" {
				t.Errorf("base checkout ref = %q, want %q", ref, "${{ env.ASSURE_BASE }}")
			}
			if hasAllow {
				t.Errorf("base checkout must not set allow-unsafe-pr-checkout (got %#v)", allow)
			}
		case "merged":
			mergedCount++
			if ref != "${{ env.ASSURE_MERGE_REF }}" {
				t.Errorf("merged checkout ref = %q, want %q", ref, "${{ env.ASSURE_MERGE_REF }}")
			}
			if !hasAllow || allow != true {
				t.Errorf("merged checkout must set allow-unsafe-pr-checkout: true (present=%v, got %#v)", hasAllow, allow)
			}
		default:
			if hasAllow {
				t.Errorf("unexpected checkout step %q sets allow-unsafe-pr-checkout=%#v", path, allow)
			}
		}
	}
	if baseCount != 1 || mergedCount != 1 {
		t.Fatalf("expected exactly one base and one merged checkout step (base=%d, merged=%d)", baseCount, mergedCount)
	}
}
