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

const (
	wantVetRun   = `"$GITHUB_WORKSPACE/base/scripts/assure.sh" vet "$RUNNER_TEMP/ikesu-vet" "$GITHUB_WORKSPACE/merged" "$RUNNER_TEMP"`
	wantDeltaRun = "\"$RUNNER_TEMP/ikesu-ledger\" delta --root \"$GITHUB_WORKSPACE/merged\" \\\n  --base \"$ASSURE_BASE\" --head \"$ASSURE_MERGE\" \\\n  --vet-json \"linux/amd64=$RUNNER_TEMP/linux.json\" --vet-json \"darwin/arm64=$RUNNER_TEMP/darwin.json\""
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

func checkNoContinueOnErrorKey(where string, fields map[string]any) error {
	if _, ok := fields["continue-on-error"]; ok {
		return fmt.Errorf("%s must not declare continue-on-error", where)
	}
	return nil
}

func checkAuditRequiredSteps(job map[string]any) error {
	if err := checkNoContinueOnErrorKey("assure-delta job", job); err != nil {
		return err
	}
	if _, hasOutputs := job["outputs"]; hasOutputs {
		return fmt.Errorf("assure-delta job must not declare outputs")
	}
	steps := workflowSteps(job["steps"])
	var hasRecord, hasUpload, hasVet, hasDelta bool
	for _, s := range steps {
		if err := checkNoContinueOnErrorKey("assure-delta step "+s.id, s.fields); err != nil {
			return err
		}
		name, _ := s.fields["name"].(string)
		uses, _ := s.fields["uses"].(string)
		run, _ := s.fields["run"].(string)
		trimmedRun := strings.TrimSpace(run)
		cond, hasCond := s.fields["if"]
		if name == "Record the audited PR tree" {
			if hasCond {
				return fmt.Errorf("Record step must not be conditional: if=%v", cond)
			}
			if strings.Contains(run, "rev-parse HEAD^1") &&
				strings.Contains(run, "rev-parse HEAD^2") &&
				strings.Contains(run, "assure-run-identity.json") {
				hasRecord = true
			}
		}
		if strings.HasPrefix(uses, "actions/upload-artifact@") {
			if hasCond {
				return fmt.Errorf("upload-artifact step must not be conditional: if=%v", cond)
			}
			with := child(s.fields, "with")
			if with["name"] == "assure-run-identity-${{ github.run_attempt }}" &&
				with["path"] == "${{ runner.temp }}/assure-run-identity.json" &&
				with["if-no-files-found"] == "error" {
				hasUpload = true
			}
		}
		if name == "Type check the PR merge tree using the base analyzer" {
			if cond != "steps.bootstrap.outputs.skip != 'true'" {
				return fmt.Errorf("vet step if = %#v, want bootstrap skip guard", cond)
			}
			if trimmedRun != wantVetRun {
				return fmt.Errorf("vet step run = %q, want exact %q", trimmedRun, wantVetRun)
			}
			hasVet = true
		}
		if name == "Compare the independently generated trust ledger" {
			if cond != "steps.bootstrap.outputs.skip != 'true'" {
				return fmt.Errorf("delta step if = %#v, want bootstrap skip guard", cond)
			}
			if trimmedRun != wantDeltaRun {
				return fmt.Errorf("delta step run = %q, want exact %q", trimmedRun, wantDeltaRun)
			}
			hasDelta = true
		}
	}
	if !hasRecord || !hasUpload || !hasVet || !hasDelta {
		return fmt.Errorf("assure-delta job missing required audit steps (record=%v upload=%v vet=%v delta=%v)",
			hasRecord, hasUpload, hasVet, hasDelta)
	}
	return nil
}

// checkNoUntrustedAuditRefs walks every string anywhere in reportJob and
// rejects any expression referencing assure-delta other than
// needs.assure-delta.result (including bracket notation or outputs).
func checkNoUntrustedAuditRefs(v any) error {
	switch x := v.(type) {
	case map[string]any:
		for k, val := range x {
			if err := checkNoUntrustedAuditRefs(k); err != nil {
				return err
			}
			if err := checkNoUntrustedAuditRefs(val); err != nil {
				return err
			}
		}
	case []any:
		for _, item := range x {
			if err := checkNoUntrustedAuditRefs(item); err != nil {
				return err
			}
		}
	case string:
		lower := strings.ToLower(x)
		if strings.Contains(lower, "needs['assure-delta']") || strings.Contains(lower, `needs["assure-delta"]`) {
			return fmt.Errorf("report job must not index needs.assure-delta with bracket notation: %q", x)
		}
		for rest := lower; ; {
			idx := strings.Index(rest, "needs.assure-delta")
			if idx < 0 {
				break
			}
			after := rest[idx+len("needs.assure-delta"):]
			if !strings.HasPrefix(after, ".result") {
				return fmt.Errorf("report job may only reference needs.assure-delta.result, found: %q", x)
			}
			rest = after[len(".result"):]
		}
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
		if len(idSteps) != 2 {
			return "", fmt.Errorf("split layout identify job: expected 2 steps (identify + failure report), got %d", len(idSteps))
		}
		if idSteps[0].fields["id"] != "identify" {
			return "", fmt.Errorf("split layout identify step id = %#v, want %q", idSteps[0].fields["id"], "identify")
		}
		if _, ok := idSteps[0].fields["run"].(string); !ok {
			return "", fmt.Errorf("split layout identify step must be run script")
		}
		idFailIf, _ := idSteps[1].fields["if"].(string)
		if idFailIf != "(failure() || cancelled()) && env.ASSURE_HEAD != ''" {
			return "", fmt.Errorf("split layout identify failure step if = %q, want %q", idFailIf, "(failure() || cancelled()) && env.ASSURE_HEAD != ''")
		}
		if _, ok := idSteps[1].fields["run"].(string); !ok {
			return "", fmt.Errorf("split layout identify failure step must be run script")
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
		if err := checkNoContinueOnErrorKey("report job", reportJob); err != nil {
			return "", err
		}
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
		if err := checkNoUntrustedAuditRefs(reportJob); err != nil {
			return "", err
		}
		repEnv := child(reportJob, "env")
		if len(repEnv) != 1 || repEnv["ASSURE_HEAD"] != "${{ needs.identify.outputs.head }}" {
			return "", fmt.Errorf("split layout report job env = %#v, want only ASSURE_HEAD from identify output", repEnv)
		}
		repSteps := workflowSteps(reportJob["steps"])
		if len(repSteps) != 2 {
			return "", fmt.Errorf("split layout report job: expected exactly download + report steps, got %d", len(repSteps))
		}
		dlStep := repSteps[0].fields
		if err := checkNoContinueOnErrorKey("report download step", dlStep); err != nil {
			return "", err
		}
		dlUses, _ := dlStep["uses"].(string)
		dlWith := child(dlStep, "with")
		dlIf, _ := dlStep["if"].(string)
		if !strings.HasPrefix(dlUses, "actions/download-artifact@") ||
			len(dlWith) != 2 ||
			dlWith["name"] != "assure-run-identity-${{ github.run_attempt }}" ||
			dlWith["path"] != "${{ runner.temp }}/identity" ||
			dlIf != "needs.identify.result == 'success' && needs.assure-delta.result == 'success'" {
			return "", fmt.Errorf("split layout report download step mismatch: uses=%q if=%q with=%#v", dlUses, dlIf, dlWith)
		}
		reportStep := repSteps[1].fields
		if err := checkNoContinueOnErrorKey("report step", reportStep); err != nil {
			return "", err
		}
		reportIf, _ := reportStep["if"].(string)
		if reportIf != "always() && env.ASSURE_HEAD != ''" {
			return "", fmt.Errorf("split layout report step if = %q, want %q", reportIf, "always() && env.ASSURE_HEAD != ''")
		}
		repStepEnv := child(reportStep, "env")
		if _, overridden := repStepEnv["ASSURE_HEAD"]; overridden {
			return "", fmt.Errorf("split layout report step must not override ASSURE_HEAD")
		}
		for k, want := range map[string]string{
			"IDENTIFY_RESULT": "${{ needs.identify.result }}",
			"AUDIT_RESULT":    "${{ needs.assure-delta.result }}",
			"ASSURE_PR":       "${{ needs.identify.outputs.pr }}",
			"ASSURE_BASE":     "${{ needs.identify.outputs.base }}",
			"IDENTITY_FILE":   "${{ runner.temp }}/identity/assure-run-identity.json",
			"RUN_ID":          "${{ github.run_id }}",
			"RUN_ATTEMPT":     "${{ github.run_attempt }}",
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
	var identifyRun, identifyFailRun, reportRun string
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
		identifyFailRun, _ = idSteps[1].fields["run"].(string)
		reportRun, _ = repSteps[len(repSteps)-1].fields["run"].(string)
	}

	const (
		repo       = "kazuph/ikesu"
		headSHA    = "a786f314a28fb6bb15fc76f49101b7ed80e84003"
		otherSHA   = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
		baseSHA    = "32f2a1bcd6c3904c1e0a5ff80e53d792835651de"
		otherBase  = "4444444444444444444444444444444444444444"
		mergeSHA   = "d61da44cd17c98163fbbb460411b49bb83515265"
		runURL     = "https://github.com/kazuph/ikesu/actions/runs/999"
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
  ctx=""
  turl=""
  for arg in "$@"; do
    if [[ "$arg" == *"/statuses/"* ]]; then
      target="$arg"
    elif [[ "$arg" == state=* ]]; then
      st="${arg#state=}"
    elif [[ "$arg" == context=* ]]; then
      ctx="${arg#context=}"
    elif [[ "$arg" == target_url=* ]]; then
      turl="${arg#target_url=}"
    fi
  done
  echo "${target} ${ctx} ${turl} ${st}" >> "` + statusesPath + `"
else
  echo "unexpected gh call: $*" >&2
  exit 99
fi
`
		if err := os.WriteFile(fakeGH, []byte(ghScript), 0o700); err != nil {
			t.Fatal(err)
		}
	}

	wantPrefix := "repos/" + repo + "/statuses/" + headSHA + " assure-delta " + runURL + " "
	checkAllStatuses := func(t *testing.T, statusesPath string, wantStates []string) {
		t.Helper()
		statusBytes, err := os.ReadFile(statusesPath)
		if err != nil {
			t.Fatal(err)
		}
		lines := strings.Split(strings.TrimSpace(string(statusBytes)), "\n")
		if len(lines) != len(wantStates) {
			t.Fatalf("status count=%d want=%d (lines=%v)", len(lines), len(wantStates), lines)
		}
		for i, wantState := range wantStates {
			if lines[i] != wantPrefix+wantState {
				t.Fatalf("status[%d]=%q want=%q (all=%v)", i, lines[i], wantPrefix+wantState, lines)
			}
		}
	}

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
			var wantStates []string
			if tc.priorStatus != "" {
				if err := os.WriteFile(statusesPath, []byte(wantPrefix+tc.priorStatus+"\n"), 0o600); err != nil {
					t.Fatal(err)
				}
				wantStates = append(wantStates, tc.priorStatus)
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
				"RUN_URL="+runURL,
			)

			cmd := exec.Command("bash", "-euo", "pipefail", "-c", identifyRun)
			cmd.Env = baseEnv
			out, err := cmd.CombinedOutput()
			gotOK := err == nil
			if gotOK != tc.wantOK {
				t.Fatalf("identify ok=%v want=%v err=%v out=%s", gotOK, tc.wantOK, err, string(out))
			}
			if tc.wantOK {
				wantStates = append(wantStates, "pending")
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
			} else if !gotOK {
				// On identify failure, GitHub Actions may leave needs.identify.outputs empty,
				// so the identify job's own failure step overwrites any prior success on ASSURE_HEAD.
				failCmd := exec.Command("bash", "-euo", "pipefail", "-c", identifyFailRun)
				failCmd.Env = baseEnv
				if failOut, err := failCmd.CombinedOutput(); err != nil {
					t.Fatalf("identify failure step failed: %v\n%s", err, string(failOut))
				}
			} else {
				outData, err := os.ReadFile(ghOutPath)
				if err != nil {
					t.Fatal(err)
				}
				outStr := string(outData)
				if !strings.Contains(outStr, "head="+headSHA+"\n") ||
					!strings.Contains(outStr, "pr="+tc.wantPR+"\n") ||
					!strings.Contains(outStr, "base="+tc.wantBase+"\n") ||
					!strings.Contains(outStr, "merge_ref=refs/pull/"+tc.wantPR+"/merge\n") {
					t.Fatalf("unexpected GITHUB_OUTPUT:\n%s", outStr)
				}
				identityPath := filepath.Join(td, "assure-run-identity.json")
				idJSON := fmt.Sprintf(`{"repo":%q,"pr":%s,"base":%q,"head":%q,"merge":%q,"run":999,"attempt":1}`,
					repo, tc.wantPR, tc.wantBase, headSHA, mergeSHA)
				if err := os.WriteFile(identityPath, []byte(idJSON), 0o600); err != nil {
					t.Fatal(err)
				}
				repCmd := exec.Command("bash", "-euo", "pipefail", "-c", reportRun)
				repCmd.Env = append(baseEnv,
					"IDENTIFY_RESULT=success",
					"AUDIT_RESULT=success",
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

			wantStates = append(wantStates, tc.wantFinalState)
			checkAllStatuses(t, statusesPath, wantStates)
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
			{"identity_repo_mismatch", "success", "success", fmt.Sprintf(`{"repo":"other/ikesu","pr":53,"base":%q,"head":%q,"merge":%q,"run":999,"attempt":1}`, baseSHA, headSHA, mergeSHA), "failure", true},
			{"identity_head_mismatch", "success", "success", fmt.Sprintf(`{"repo":%q,"pr":53,"base":%q,"head":%q,"merge":%q,"run":999,"attempt":1}`, repo, baseSHA, otherSHA, mergeSHA), "failure", true},
			{"identity_pr_mismatch", "success", "success", fmt.Sprintf(`{"repo":%q,"pr":99,"base":%q,"head":%q,"merge":%q,"run":999,"attempt":1}`, repo, baseSHA, headSHA, mergeSHA), "failure", true},
			{"identity_base_mismatch", "success", "success", fmt.Sprintf(`{"repo":%q,"pr":53,"base":%q,"head":%q,"merge":%q,"run":999,"attempt":1}`, repo, otherBase, headSHA, mergeSHA), "failure", true},
			{"identity_run_mismatch", "success", "success", fmt.Sprintf(`{"repo":%q,"pr":53,"base":%q,"head":%q,"merge":%q,"run":888,"attempt":1}`, repo, baseSHA, headSHA, mergeSHA), "failure", true},
			{"identity_attempt_mismatch", "success", "success", fmt.Sprintf(`{"repo":%q,"pr":53,"base":%q,"head":%q,"merge":%q,"run":999,"attempt":2}`, repo, baseSHA, headSHA, mergeSHA), "failure", true},
			{"identity_invalid_merge_sha", "success", "success", fmt.Sprintf(`{"repo":%q,"pr":53,"base":%q,"head":%q,"merge":"not-a-sha","run":999,"attempt":1}`, repo, baseSHA, headSHA), "failure", true},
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
					"RUN_URL="+runURL,
				)
				out, err := repCmd.CombinedOutput()
				if (err != nil) != rc.wantErr {
					t.Fatalf("err=%v wantErr=%v out=%s", err, rc.wantErr, string(out))
				}
				checkAllStatuses(t, statusesPath, []string{rc.wantState})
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
      - name: Report identification failure
        if: (failure() || cancelled()) && env.ASSURE_HEAD != ''
        run: echo fail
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
        run: |
          test "$(git -C "$merged" rev-parse HEAD^1)" = "$ASSURE_BASE"
          test "$(git -C "$merged" rev-parse HEAD^2)" = "$ASSURE_HEAD"
          echo "{}" > "$RUNNER_TEMP/assure-run-identity.json"
      - uses: actions/upload-artifact@v4
        with:
          name: assure-run-identity-${{ github.run_attempt }}
          path: ${{ runner.temp }}/assure-run-identity.json
          if-no-files-found: error
      - name: Type check the PR merge tree using the base analyzer
        if: steps.bootstrap.outputs.skip != 'true'
        run: |
          "$GITHUB_WORKSPACE/base/scripts/assure.sh" vet "$RUNNER_TEMP/ikesu-vet" "$GITHUB_WORKSPACE/merged" "$RUNNER_TEMP"
      - name: Compare the independently generated trust ledger
        if: steps.bootstrap.outputs.skip != 'true'
        run: |
          "$RUNNER_TEMP/ikesu-ledger" delta --root "$GITHUB_WORKSPACE/merged" \
            --base "$ASSURE_BASE" --head "$ASSURE_MERGE" \
            --vet-json "linux/amd64=$RUNNER_TEMP/linux.json" --vet-json "darwin/arm64=$RUNNER_TEMP/darwin.json"
  report:
    needs: [identify, assure-delta]
    if: always() && github.event.workflow_run.event == 'pull_request'
    runs-on: ubuntu-24.04
    permissions:
      statuses: write
    env:
      ASSURE_HEAD: ${{ needs.identify.outputs.head }}
    steps:
      - name: Download the audited PR identity
        if: needs.identify.result == 'success' && needs.assure-delta.result == 'success'
        uses: actions/download-artifact@v4
        with:
          name: assure-run-identity-${{ github.run_attempt }}
          path: ${{ runner.temp }}/identity
      - name: Report the audit result on the PR head
        if: always() && env.ASSURE_HEAD != ''
        env:
          IDENTIFY_RESULT: ${{ needs.identify.result }}
          AUDIT_RESULT: ${{ needs.assure-delta.result }}
          ASSURE_PR: ${{ needs.identify.outputs.pr }}
          ASSURE_BASE: ${{ needs.identify.outputs.base }}
          IDENTITY_FILE: ${{ runner.temp }}/identity/assure-run-identity.json
          RUN_ID: ${{ github.run_id }}
          RUN_ATTEMPT: ${{ github.run_attempt }}
        run: echo report-ok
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
		{"audit_has_outputs", "    permissions:\n      contents: read", "    permissions:\n      contents: read\n    outputs:\n      ok: true"},
		{"audit_job_continue_on_error", "    permissions:\n      contents: read", "    permissions:\n      contents: read\n    continue-on-error: false"},
		{"identify_checks_out_code", "      - name: Identify", "      - uses: actions/checkout@v4\n      - name: Identify"},
		{"identify_output_mismatch", "      head: ${{ steps.identify.outputs.head }}", "      head: ${{ steps.other.outputs.head }}"},
		{"identify_missing_failure_step", "      - name: Report identification failure\n        if: (failure() || cancelled()) && env.ASSURE_HEAD != ''\n        run: echo fail\n", ""},
		{"identify_failure_step_missing_cancelled", "        if: (failure() || cancelled()) && env.ASSURE_HEAD != ''", "        if: failure() && env.ASSURE_HEAD != ''"},
		{"record_drops_parent_check", `          test "$(git -C "$merged" rev-parse HEAD^1)" = "$ASSURE_BASE"` + "\n", ""},
		{"vet_continue_on_error", "      - name: Type check the PR merge tree using the base analyzer\n", "      - name: Type check the PR merge tree using the base analyzer\n        continue-on-error: false\n"},
		{"vet_or_true_bypass", wantVetRun, wantVetRun + " || true"},
		{"delta_or_true_bypass", `--vet-json "darwin/arm64=$RUNNER_TEMP/darwin.json"`, `--vet-json "darwin/arm64=$RUNNER_TEMP/darwin.json" || true`},
		{"delta_wrong_if", "      - name: Compare the independently generated trust ledger\n        if: steps.bootstrap.outputs.skip != 'true'", "      - name: Compare the independently generated trust ledger\n        if: false"},
		{"audit_missing_upload", "          if-no-files-found: error", "          if-no-files-found: ignore"},
		{"report_checks_out_code", "      - name: Download the audited PR identity", "      - uses: actions/checkout@v4\n      - name: Download the audited PR identity"},
		{"report_head_from_event_not_identify", "    env:\n      ASSURE_HEAD: ${{ needs.identify.outputs.head }}\n    steps:\n      - name: Download the audited PR identity", "    env:\n      ASSURE_HEAD: ${{ github.event.workflow_run.head_sha }}\n    steps:\n      - name: Download the audited PR identity"},
		{"report_job_env_extra_audit_output", "    env:\n      ASSURE_HEAD: ${{ needs.identify.outputs.head }}\n    steps:\n      - name: Download the audited PR identity", "    env:\n      ASSURE_HEAD: ${{ needs.identify.outputs.head }}\n      LEAK: ${{ needs.assure-delta.outputs.head }}\n    steps:\n      - name: Download the audited PR identity"},
		{"report_run_reads_audit_output", "        run: echo report-ok", "        run: echo ${{ needs.assure-delta.outputs.ok }}"},
		{"report_bracket_audit_ref", "          AUDIT_RESULT: ${{ needs.assure-delta.result }}", "          AUDIT_RESULT: ${{ needs['assure-delta'].outputs.ok }}"},
		{"report_step_overrides_head", "          ASSURE_BASE: ${{ needs.identify.outputs.base }}", "          ASSURE_BASE: ${{ needs.identify.outputs.base }}\n          ASSURE_HEAD: ${{ needs.assure-delta.outputs.head }}"},
		{"report_identity_path_mismatch", "          IDENTITY_FILE: ${{ runner.temp }}/identity/assure-run-identity.json", "          IDENTITY_FILE: ${{ runner.temp }}/other/assure-run-identity.json"},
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
