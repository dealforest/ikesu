package main

import (
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// checkPermExact verifies that a permissions block is an explicit mapping
// matching want on every known scope and granting nothing (not even unknown
// scopes such as artifact-metadata) outside want.
func checkPermExact(got any, present bool, want map[string]int) error {
	if !present {
		return fmt.Errorf("permissions block must be explicitly present")
	}
	m, ok := got.(map[string]any)
	if !ok {
		return fmt.Errorf("permissions must be an explicit mapping, got %T (%#v)", got, got)
	}
	for scope, level := range m {
		wantLevel := want[scope]
		if wantLevel == 0 {
			if fmt.Sprint(level) != "none" {
				return fmt.Errorf("unexpected permission scope %q: %v", scope, level)
			}
			continue
		}
		if fmt.Sprint(level) != permissionLevels[wantLevel] {
			return fmt.Errorf("permission %s = %v, want %s", scope, level, permissionLevels[wantLevel])
		}
	}
	for _, scope := range slices.Sorted(maps.Keys(want)) {
		wantLevel := want[scope]
		if wantLevel == 0 {
			continue
		}
		v, exists := m[scope]
		if !exists || fmt.Sprint(v) != permissionLevels[wantLevel] {
			return fmt.Errorf("permission %s = %v (present=%v), want %s", scope, v, exists, permissionLevels[wantLevel])
		}
	}
	return nil
}

func checkAssureDeltaCheckoutAndEnv(job map[string]any) error {
	env := child(job, "env")
	if got := env["GOPROXY"]; got != "https://proxy.golang.org" {
		return fmt.Errorf("jobs.assure-delta.env.GOPROXY = %#v, want %q", got, "https://proxy.golang.org")
	}
	if got := env["GOVCS"]; got != "*:off" {
		return fmt.Errorf("jobs.assure-delta.env.GOVCS = %#v, want %q", got, "*:off")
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
				return fmt.Errorf("base checkout ref = %q, want %q", ref, "${{ env.ASSURE_BASE }}")
			}
			if hasAllow {
				return fmt.Errorf("base checkout must not set allow-unsafe-pr-checkout (got %#v)", allow)
			}
		case "merged":
			mergedCount++
			if ref != "${{ env.ASSURE_MERGE_REF }}" {
				return fmt.Errorf("merged checkout ref = %q, want %q", ref, "${{ env.ASSURE_MERGE_REF }}")
			}
			if !hasAllow || allow != true {
				return fmt.Errorf("merged checkout must set allow-unsafe-pr-checkout: true (present=%v, got %#v)", hasAllow, allow)
			}
		default:
			if hasAllow {
				return fmt.Errorf("unexpected checkout step %q sets allow-unsafe-pr-checkout=%#v", path, allow)
			}
		}
	}
	if baseCount != 1 || mergedCount != 1 {
		return fmt.Errorf("expected exactly one base and one merged checkout step (base=%d, merged=%d)", baseCount, mergedCount)
	}
	return nil
}

func checkAuditRequiredSteps(job map[string]any) error {
	steps := workflowSteps(job["steps"])
	var hasRecord, hasUpload, hasVet, hasDelta bool
	for _, s := range steps {
		name, _ := s.fields["name"].(string)
		uses, _ := s.fields["uses"].(string)
		run, _ := s.fields["run"].(string)
		if name == "Record the audited PR tree" && strings.Contains(run, "assure-run-identity.json") {
			hasRecord = true
		}
		if strings.HasPrefix(uses, "actions/upload-artifact@") {
			with := child(s.fields, "with")
			if with["name"] == "assure-run-identity-${{ github.run_attempt }}" {
				hasUpload = true
			}
		}
		if strings.Contains(run, "scripts/assure.sh") && strings.Contains(run, " vet ") {
			hasVet = true
		}
		if strings.Contains(run, "ikesu-ledger") && strings.Contains(run, " delta ") {
			hasDelta = true
		}
	}
	if !hasRecord || !hasUpload || !hasVet || !hasDelta {
		return fmt.Errorf("assure-delta job missing required audit steps (record=%v upload=%v vet=%v delta=%v)",
			hasRecord, hasUpload, hasVet, hasDelta)
	}
	return nil
}

func hasCheckoutStep(job map[string]any) bool {
	for _, s := range workflowSteps(job["steps"]) {
		uses, _ := s.fields["uses"].(string)
		if strings.HasPrefix(uses, "actions/checkout@") {
			return true
		}
	}
	return false
}

// validateAssureDeltaWorkflowLayout accepts only the exact legacy single-job
// layout ("single") or the exact 3-job split layout ("split": identify ->
// assure-delta -> report), rejecting any hybrid or weakened layout.
func validateAssureDeltaWorkflowLayout(wf map[string]any) (string, error) {
	jobs := child(wf, "jobs")
	jobNames := slices.Sorted(maps.Keys(jobs))
	switch {
	case slices.Equal(jobNames, []string{"assure-delta"}):
		wfPerm, wfHasPerm := wf["permissions"]
		if err := checkPermExact(wfPerm, wfHasPerm, map[string]int{"contents": 1, "pull-requests": 1, "statuses": 2}); err != nil {
			return "", fmt.Errorf("single layout workflow: %w", err)
		}
		job, _ := jobs["assure-delta"].(map[string]any)
		if _, hasJobPerm := job["permissions"]; hasJobPerm {
			return "", fmt.Errorf("single layout assure-delta job must not override permissions")
		}
		if err := checkAssureDeltaCheckoutAndEnv(job); err != nil {
			return "", err
		}
		if err := checkAuditRequiredSteps(job); err != nil {
			return "", err
		}
		steps := workflowSteps(job["steps"])
		if len(steps) < 2 {
			return "", fmt.Errorf("single layout: unexpected step count: %d", len(steps))
		}
		if _, ok := steps[0].fields["run"].(string); !ok {
			return "", fmt.Errorf("single layout: first step must be identify run script")
		}
		reportStep := steps[len(steps)-1].fields
		reportIf, _ := reportStep["if"].(string)
		if reportIf != "always() && env.ASSURE_HEAD != ''" {
			return "", fmt.Errorf("single layout: report step if = %q, want %q", reportIf, "always() && env.ASSURE_HEAD != ''")
		}
		repStepEnv := child(reportStep, "env")
		if _, overridden := repStepEnv["ASSURE_HEAD"]; overridden {
			return "", fmt.Errorf("single layout: report step must not override ASSURE_HEAD")
		}
		return "single", nil

	case slices.Equal(jobNames, []string{"assure-delta", "identify", "report"}):
		wfPerm, wfHasPerm := wf["permissions"]
		if err := checkPermExact(wfPerm, wfHasPerm, map[string]int{}); err != nil {
			return "", fmt.Errorf("split layout workflow: %w", err)
		}

		identifyJob, _ := jobs["identify"].(map[string]any)
		idPerm, idHasPerm := identifyJob["permissions"]
		if err := checkPermExact(idPerm, idHasPerm, map[string]int{"pull-requests": 1, "statuses": 2}); err != nil {
			return "", fmt.Errorf("split layout identify job: %w", err)
		}
		if hasCheckoutStep(identifyJob) {
			return "", fmt.Errorf("split layout identify job must not run actions/checkout")
		}
		idOutputs := child(identifyJob, "outputs")
		for _, key := range []string{"head", "pr", "base", "merge_ref"} {
			want := "${{ steps.identify.outputs." + key + " }}"
			if got := idOutputs[key]; got != want {
				return "", fmt.Errorf("split layout identify output %q = %#v, want %q", key, got, want)
			}
		}
		idSteps := workflowSteps(identifyJob["steps"])
		if len(idSteps) != 1 {
			return "", fmt.Errorf("split layout identify job: expected 1 step, got %d", len(idSteps))
		}
		if idSteps[0].fields["id"] != "identify" {
			return "", fmt.Errorf("split layout identify step id = %#v, want %q", idSteps[0].fields["id"], "identify")
		}
		if _, ok := idSteps[0].fields["run"].(string); !ok {
			return "", fmt.Errorf("split layout identify job step must be run script")
		}

		auditJob, _ := jobs["assure-delta"].(map[string]any)
		auditPerm, auditHasPerm := auditJob["permissions"]
		if err := checkPermExact(auditPerm, auditHasPerm, map[string]int{"contents": 1}); err != nil {
			return "", fmt.Errorf("split layout assure-delta job: %w", err)
		}
		if !slices.Equal(scalars(auditJob["needs"]), []string{"identify"}) {
			return "", fmt.Errorf("split layout assure-delta job needs = %v, want [identify]", auditJob["needs"])
		}
		if err := checkAssureDeltaCheckoutAndEnv(auditJob); err != nil {
			return "", err
		}
		if err := checkAuditRequiredSteps(auditJob); err != nil {
			return "", err
		}
		auditEnv := child(auditJob, "env")
		for k, want := range map[string]string{
			"ASSURE_HEAD":      "${{ needs.identify.outputs.head }}",
			"ASSURE_PR":        "${{ needs.identify.outputs.pr }}",
			"ASSURE_BASE":      "${{ needs.identify.outputs.base }}",
			"ASSURE_MERGE_REF": "${{ needs.identify.outputs.merge_ref }}",
		} {
			if got := auditEnv[k]; got != want {
				return "", fmt.Errorf("split layout assure-delta env.%s = %#v, want %q", k, got, want)
			}
		}

		reportJob, _ := jobs["report"].(map[string]any)
		repPerm, repHasPerm := reportJob["permissions"]
		if err := checkPermExact(repPerm, repHasPerm, map[string]int{"statuses": 2}); err != nil {
			return "", fmt.Errorf("split layout report job: %w", err)
		}
		repNeeds := slices.Sorted(slices.Values(scalars(reportJob["needs"])))
		if !slices.Equal(repNeeds, []string{"assure-delta", "identify"}) {
			return "", fmt.Errorf("split layout report job needs = %v, want [assure-delta identify]", repNeeds)
		}
		repJobIf, _ := reportJob["if"].(string)
		if repJobIf != "always() && github.event.workflow_run.event == 'pull_request'" {
			return "", fmt.Errorf("split layout report job if = %q, want exact always()+pull_request guard", repJobIf)
		}
		if hasCheckoutStep(reportJob) {
			return "", fmt.Errorf("split layout report job must not run actions/checkout")
		}
		repEnv := child(reportJob, "env")
		if got := repEnv["ASSURE_HEAD"]; got != "${{ needs.identify.outputs.head }}" {
			return "", fmt.Errorf("split layout report env.ASSURE_HEAD = %#v, want identify output", got)
		}
		repSteps := workflowSteps(reportJob["steps"])
		if len(repSteps) != 2 {
			return "", fmt.Errorf("split layout report job: expected exactly download + report steps, got %d", len(repSteps))
		}
		dlStep := repSteps[0].fields
		dlUses, _ := dlStep["uses"].(string)
		dlWith := child(dlStep, "with")
		dlIf, _ := dlStep["if"].(string)
		if !strings.HasPrefix(dlUses, "actions/download-artifact@") ||
			dlWith["name"] != "assure-run-identity-${{ github.run_attempt }}" ||
			dlIf != "needs.identify.result == 'success' && needs.assure-delta.result == 'success'" {
			return "", fmt.Errorf("split layout report download step mismatch: uses=%q if=%q name=%#v", dlUses, dlIf, dlWith["name"])
		}
		reportStep := repSteps[1].fields
		reportIf, _ := reportStep["if"].(string)
		if reportIf != "always() && env.ASSURE_HEAD != ''" {
			return "", fmt.Errorf("split layout report step if = %q, want %q", reportIf, "always() && env.ASSURE_HEAD != ''")
		}
		repStepEnv := child(reportStep, "env")
		if _, overridden := repStepEnv["ASSURE_HEAD"]; overridden {
			return "", fmt.Errorf("split layout report step must not override ASSURE_HEAD")
		}
		for k, v := range repStepEnv {
			if strings.Contains(fmt.Sprint(v), "needs.assure-delta.outputs") {
				return "", fmt.Errorf("split layout report step env.%s must not read assure-delta outputs: %v", k, v)
			}
		}
		for k, want := range map[string]string{
			"IDENTIFY_RESULT": "${{ needs.identify.result }}",
			"AUDIT_RESULT":    "${{ needs.assure-delta.result }}",
			"ASSURE_PR":       "${{ needs.identify.outputs.pr }}",
			"ASSURE_BASE":     "${{ needs.identify.outputs.base }}",
		} {
			if got := repStepEnv[k]; got != want {
				return "", fmt.Errorf("split layout report step env.%s = %#v, want %q", k, got, want)
			}
		}
		return "split", nil

	default:
		return "", fmt.Errorf("unexpected job layout %v (want [assure-delta] or [assure-delta identify report])", jobNames)
	}
}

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
	mode, err := validateAssureDeltaWorkflowLayout(wf)
	if err != nil {
		t.Fatalf("invalid workflow layout: %v", err)
	}
	jobs := child(wf, "jobs")
	var identifyRun, reportRun string
	if mode == "single" {
		job, _ := jobs["assure-delta"].(map[string]any)
		steps := workflowSteps(job["steps"])
		identifyRun, _ = steps[0].fields["run"].(string)
		reportRun, _ = steps[len(steps)-1].fields["run"].(string)
	} else {
		idJob, _ := jobs["identify"].(map[string]any)
		repJob, _ := jobs["report"].(map[string]any)
		idSteps := workflowSteps(idJob["steps"])
		repSteps := workflowSteps(repJob["steps"])
		identifyRun, _ = idSteps[0].fields["run"].(string)
		reportRun, _ = repSteps[len(repSteps)-1].fields["run"].(string)
	}

	const (
		repo       = "kazuph/ikesu"
		headSHA    = "a786f314a28fb6bb15fc76f49101b7ed80e84003"
		otherSHA   = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
		baseSHA    = "32f2a1bcd6c3904c1e0a5ff80e53d792835651de"
		otherBase  = "4444444444444444444444444444444444444444"
		mergeSHA   = "d61da44cd17c98163fbbb460411b49bb83515265"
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

	makeFakeGH := func(t *testing.T, fakeBin, openPath, branchPath, statusesPath string, forbidPullsAPI bool) {
		t.Helper()
		forbid := "0"
		if forbidPullsAPI {
			forbid = "1"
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
  target=""
  st=""
  for arg in "$@"; do
    if [[ "$arg" == *"/statuses/"* ]]; then
      target="$arg"
    elif [[ "$arg" == state=* ]]; then
      st="${arg#state=}"
    fi
  done
  echo "${target} ${st}" >> "` + statusesPath + `"
else
  echo "unexpected gh call: $*" >&2
  exit 99
fi
`
		if err := os.WriteFile(fakeGH, []byte(ghScript), 0o700); err != nil {
			t.Fatal(err)
		}
	}

	wantStatusLine := "repos/" + repo + "/statuses/" + headSHA + " "
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			td := t.TempDir()
			ghEnvPath := filepath.Join(td, "github_env")
			ghOutPath := filepath.Join(td, "github_output")
			if err := os.WriteFile(ghEnvPath, nil, 0o600); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(ghOutPath, nil, 0o600); err != nil {
				t.Fatal(err)
			}
			statusesPath := filepath.Join(td, "statuses.log")
			if tc.priorStatus != "" {
				if err := os.WriteFile(statusesPath, []byte(wantStatusLine+tc.priorStatus+"\n"), 0o600); err != nil {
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
			fakeBin := filepath.Join(td, "bin")
			if err := os.MkdirAll(fakeBin, 0o700); err != nil {
				t.Fatal(err)
			}
			makeFakeGH(t, fakeBin, openPath, branchPath, statusesPath, tc.forbidPullsAPI)

			baseEnv := append(os.Environ(),
				"PATH="+fakeBin+":"+os.Getenv("PATH"),
				"GITHUB_REPOSITORY="+repo,
				"GITHUB_ENV="+ghEnvPath,
				"GITHUB_OUTPUT="+ghOutPath,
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

			if mode == "single" {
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
				jobStatus := "failure"
				if gotOK {
					jobStatus = "success"
				}
				repCmd := exec.Command("bash", "-euo", "pipefail", "-c", reportRun)
				repCmd.Env = append(baseEnv, "JOB_STATUS="+jobStatus)
				if repOut, err := repCmd.CombinedOutput(); err != nil {
					t.Fatalf("report step failed: %v\n%s", err, string(repOut))
				}
			} else {
				outData, err := os.ReadFile(ghOutPath)
				if err != nil {
					t.Fatal(err)
				}
				outStr := string(outData)
				if !strings.Contains(outStr, "head="+headSHA+"\n") {
					t.Fatalf("identify must emit validated head to GITHUB_OUTPUT:\n%s", outStr)
				}
				if tc.wantOK {
					if !strings.Contains(outStr, "pr="+tc.wantPR+"\n") ||
						!strings.Contains(outStr, "base="+tc.wantBase+"\n") ||
						!strings.Contains(outStr, "merge_ref=refs/pull/"+tc.wantPR+"/merge\n") {
						t.Fatalf("unexpected GITHUB_OUTPUT:\n%s", outStr)
					}
				}
				idResult, auditResult := "failure", "skipped"
				identityPath := filepath.Join(td, "assure-run-identity.json")
				if gotOK {
					idResult, auditResult = "success", "success"
					idJSON := fmt.Sprintf(`{"repo":%q,"pr":%s,"base":%q,"head":%q,"merge":%q,"run":999,"attempt":1}`,
						repo, tc.wantPR, tc.wantBase, headSHA, mergeSHA)
					if err := os.WriteFile(identityPath, []byte(idJSON), 0o600); err != nil {
						t.Fatal(err)
					}
				}
				repCmd := exec.Command("bash", "-euo", "pipefail", "-c", reportRun)
				repCmd.Env = append(baseEnv,
					"IDENTIFY_RESULT="+idResult,
					"AUDIT_RESULT="+auditResult,
					"ASSURE_PR="+tc.wantPR,
					"ASSURE_BASE="+tc.wantBase,
					"IDENTITY_FILE="+identityPath,
					"RUN_ID=999",
					"RUN_ATTEMPT=1",
				)
				if repOut, err := repCmd.CombinedOutput(); err != nil {
					t.Fatalf("report step failed: %v\n%s", err, string(repOut))
				}
			}

			statusBytes, err := os.ReadFile(statusesPath)
			if err != nil {
				t.Fatal(err)
			}
			lines := strings.Split(strings.TrimSpace(string(statusBytes)), "\n")
			last := lines[len(lines)-1]
			if last != wantStatusLine+tc.wantFinalState {
				t.Fatalf("final commit status=%q want=%q (history=%v)", last, wantStatusLine+tc.wantFinalState, lines)
			}
		})
	}

	if mode == "split" {
		for _, rc := range []struct {
			name        string
			idResult    string
			auditResult string
			idJSON      string // empty means missing file
			wantState   string
			wantErr     bool
		}{
			{"audit_failed", "success", "failure", "", "failure", false},
			{"audit_cancelled", "success", "cancelled", "", "failure", false},
			{"audit_skipped", "success", "skipped", "", "failure", false},
			{"identity_missing_on_success", "success", "success", "", "failure", true},
			{"identity_head_mismatch", "success", "success", fmt.Sprintf(`{"repo":%q,"pr":53,"base":%q,"head":%q,"merge":%q,"run":999,"attempt":1}`, repo, baseSHA, otherSHA, mergeSHA), "failure", true},
			{"identity_pr_mismatch", "success", "success", fmt.Sprintf(`{"repo":%q,"pr":99,"base":%q,"head":%q,"merge":%q,"run":999,"attempt":1}`, repo, baseSHA, headSHA, mergeSHA), "failure", true},
			{"identity_base_mismatch", "success", "success", fmt.Sprintf(`{"repo":%q,"pr":53,"base":%q,"head":%q,"merge":%q,"run":999,"attempt":1}`, repo, otherBase, headSHA, mergeSHA), "failure", true},
		} {
			t.Run("split_report_"+rc.name, func(t *testing.T) {
				td := t.TempDir()
				statusesPath := filepath.Join(td, "statuses.log")
				fakeBin := filepath.Join(td, "bin")
				if err := os.MkdirAll(fakeBin, 0o700); err != nil {
					t.Fatal(err)
				}
				makeFakeGH(t, fakeBin, "", "", statusesPath, true)
				identityPath := filepath.Join(td, "assure-run-identity.json")
				if rc.idJSON != "" {
					if err := os.WriteFile(identityPath, []byte(rc.idJSON), 0o600); err != nil {
						t.Fatal(err)
					}
				}
				repCmd := exec.Command("bash", "-euo", "pipefail", "-c", reportRun)
				repCmd.Env = append(os.Environ(),
					"PATH="+fakeBin+":"+os.Getenv("PATH"),
					"GITHUB_REPOSITORY="+repo,
					"GH_TOKEN=dummy",
					"ASSURE_HEAD="+headSHA,
					"IDENTIFY_RESULT="+rc.idResult,
					"AUDIT_RESULT="+rc.auditResult,
					"ASSURE_PR=53",
					"ASSURE_BASE="+baseSHA,
					"IDENTITY_FILE="+identityPath,
					"RUN_ID=999",
					"RUN_ATTEMPT=1",
					"RUN_URL=https://github.com/kazuph/ikesu/actions/runs/999",
				)
				out, err := repCmd.CombinedOutput()
				if (err != nil) != rc.wantErr {
					t.Fatalf("err=%v wantErr=%v out=%s", err, rc.wantErr, string(out))
				}
				statusBytes, err := os.ReadFile(statusesPath)
				if err != nil {
					t.Fatal(err)
				}
				got := strings.TrimSpace(string(statusBytes))
				if got != wantStatusLine+rc.wantState {
					t.Fatalf("status=%q want=%q", got, wantStatusLine+rc.wantState)
				}
			})
		}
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
	if _, err := validateAssureDeltaWorkflowLayout(wf); err != nil {
		t.Fatal(err)
	}
}

func TestAssureDeltaWorkflowLayoutRejectsInvalidShapes(t *testing.T) {
	t.Parallel()
	const validSplit = `name: Assure delta
on:
  workflow_run:
    workflows: [CI]
    types: [completed]
permissions: {}
jobs:
  identify:
    if: github.event.workflow_run.event == 'pull_request'
    runs-on: ubuntu-24.04
    permissions:
      pull-requests: read
      statuses: write
    outputs:
      head: ${{ steps.identify.outputs.head }}
      pr: ${{ steps.identify.outputs.pr }}
      base: ${{ steps.identify.outputs.base }}
      merge_ref: ${{ steps.identify.outputs.merge_ref }}
    steps:
      - name: Identify
        id: identify
        run: echo ok
  assure-delta:
    needs: identify
    if: github.event.workflow_run.event == 'pull_request'
    runs-on: ubuntu-24.04
    permissions:
      contents: read
    env:
      ASSURE_HEAD: ${{ needs.identify.outputs.head }}
      ASSURE_PR: ${{ needs.identify.outputs.pr }}
      ASSURE_BASE: ${{ needs.identify.outputs.base }}
      ASSURE_MERGE_REF: ${{ needs.identify.outputs.merge_ref }}
      GOPROXY: https://proxy.golang.org
      GOVCS: '*:off'
    steps:
      - uses: actions/checkout@v4
        with:
          ref: ${{ env.ASSURE_BASE }}
          path: base
      - uses: actions/checkout@v4
        with:
          ref: ${{ env.ASSURE_MERGE_REF }}
          path: merged
          allow-unsafe-pr-checkout: true
      - name: Record the audited PR tree
        run: echo assure-run-identity.json
      - uses: actions/upload-artifact@v4
        with:
          name: assure-run-identity-${{ github.run_attempt }}
          path: ${{ runner.temp }}/assure-run-identity.json
      - name: Type check
        run: base/scripts/assure.sh vet a b c
      - name: Compare
        run: ikesu-ledger delta --root merged
  report:
    needs: [identify, assure-delta]
    if: always() && github.event.workflow_run.event == 'pull_request'
    runs-on: ubuntu-24.04
    permissions:
      statuses: write
    env:
      ASSURE_HEAD: ${{ needs.identify.outputs.head }}
    steps:
      - name: Download
        if: needs.identify.result == 'success' && needs.assure-delta.result == 'success'
        uses: actions/download-artifact@v4
        with:
          name: assure-run-identity-${{ github.run_attempt }}
          path: ${{ runner.temp }}/identity
      - name: Report
        if: always() && env.ASSURE_HEAD != ''
        env:
          IDENTIFY_RESULT: ${{ needs.identify.result }}
          AUDIT_RESULT: ${{ needs.assure-delta.result }}
          ASSURE_PR: ${{ needs.identify.outputs.pr }}
          ASSURE_BASE: ${{ needs.identify.outputs.base }}
        run: echo ok
`
	wf, err := yamlMap([]byte(validSplit))
	if err != nil {
		t.Fatal(err)
	}
	if mode, err := validateAssureDeltaWorkflowLayout(wf); err != nil || mode != "split" {
		t.Fatalf("validSplit: got (%q, %v), want (split, nil)", mode, err)
	}

	wfPath := filepath.Join("..", "..", "..", "..", ".github", "workflows", "assure-delta.yml")
	rawCurrent, err := os.ReadFile(wfPath)
	if err != nil {
		t.Fatal(err)
	}
	curWF, err := yamlMap(rawCurrent)
	if err != nil {
		t.Fatal(err)
	}
	if mode, err := validateAssureDeltaWorkflowLayout(curWF); err != nil || (mode != "single" && mode != "split") {
		t.Fatalf("current workflow: got (%q, %v)", mode, err)
	}

	for _, tc := range []struct {
		name, old, next string
	}{
		{"missing_report_job", "  report:\n" + strings.Split(validSplit, "  report:\n")[1], ""},
		{"extra_job", "  report:\n", "  extra:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo x\n  report:\n"},
		{"workflow_permissions_not_empty", "permissions: {}", "permissions:\n  statuses: write"},
		{"unknown_permission_scope", "    permissions:\n      contents: read", "    permissions:\n      contents: read\n      artifact-metadata: write"},
		{"audit_has_statuses_write", "    permissions:\n      contents: read", "    permissions:\n      contents: read\n      statuses: write"},
		{"identify_checks_out_code", "      - name: Identify", "      - uses: actions/checkout@v4\n      - name: Identify"},
		{"identify_output_mismatch", "      head: ${{ steps.identify.outputs.head }}", "      head: ${{ steps.other.outputs.head }}"},
		{"audit_missing_vet", "      - name: Type check\n        run: base/scripts/assure.sh vet a b c\n", ""},
		{"audit_missing_upload", "      - uses: actions/upload-artifact@v4\n        with:\n          name: assure-run-identity-${{ github.run_attempt }}\n          path: ${{ runner.temp }}/assure-run-identity.json\n", ""},
		{"report_checks_out_code", "      - name: Download", "      - uses: actions/checkout@v4\n      - name: Download"},
		{"report_head_from_event_not_identify", "    env:\n      ASSURE_HEAD: ${{ needs.identify.outputs.head }}\n    steps:\n      - name: Download", "    env:\n      ASSURE_HEAD: ${{ github.event.workflow_run.head_sha }}\n    steps:\n      - name: Download"},
		{"report_step_overrides_head", "          ASSURE_BASE: ${{ needs.identify.outputs.base }}", "          ASSURE_BASE: ${{ needs.identify.outputs.base }}\n          ASSURE_HEAD: ${{ needs.assure-delta.outputs.head }}"},
		{"report_job_if_weakened", "    if: always() && github.event.workflow_run.event == 'pull_request'", "    if: always() && false"},
		{"report_step_if_weakened", "        if: always() && env.ASSURE_HEAD != ''", "        if: always() && env.ASSURE_HEAD != '' && false"},
		{"base_checkout_allows_unsafe", "          path: base", "          path: base\n          allow-unsafe-pr-checkout: true"},
		{"goproxy_allows_direct", "GOPROXY: https://proxy.golang.org", "GOPROXY: https://proxy.golang.org,direct"},
		{"govcs_not_off", "GOVCS: '*:off'", "GOVCS: 'public:git'"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			mutated := strings.Replace(validSplit, tc.old, tc.next, 1)
			if mutated == validSplit {
				t.Fatalf("mutation %s did not change fixture", tc.name)
			}
			m, err := yamlMap([]byte(mutated))
			if err != nil {
				t.Fatalf("parse mutated YAML: %v", err)
			}
			if mode, err := validateAssureDeltaWorkflowLayout(m); err == nil {
				t.Fatalf("expected invalid shape %s to fail, got mode=%q", tc.name, mode)
			}
		})
	}
}
