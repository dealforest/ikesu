package main

import (
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

// expectedAuditStepsYAML defines the exact ordered steps (every field verbatim)
// permitted in the read-only assure-delta job. Comparing the entire step list
// structurally blocks any bypass such as shell overrides, continue-on-error,
// bootstrap tampering, or injected steps that mutate PATH or env.
const expectedAuditStepsYAML = `
steps:
  - uses: actions/checkout@v4
    with:
      ref: ${{ env.ASSURE_BASE }}
      path: base
      fetch-depth: 0
      persist-credentials: false
  - uses: actions/checkout@v4
    with:
      ref: ${{ env.ASSURE_MERGE_REF }}
      path: merged
      fetch-depth: 0
      persist-credentials: false
      allow-unsafe-pr-checkout: true
  - name: Record the audited PR tree
    shell: bash
    run: |
      merged="$GITHUB_WORKSPACE/merged"
      test "$(git -C "$merged" rev-parse HEAD^1)" = "$ASSURE_BASE"
      test "$(git -C "$merged" rev-parse HEAD^2)" = "$ASSURE_HEAD"
      ASSURE_MERGE=$(git -C "$merged" rev-parse HEAD)
      echo "ASSURE_MERGE=$ASSURE_MERGE" >> "$GITHUB_ENV"
      jq -n --arg repo "$GITHUB_REPOSITORY" --argjson pr "$ASSURE_PR" \
        --arg base "$ASSURE_BASE" --arg head "$ASSURE_HEAD" --arg merge "$ASSURE_MERGE" \
        --argjson run "$GITHUB_RUN_ID" --argjson attempt "$GITHUB_RUN_ATTEMPT" \
        '{repo: $repo, pr: $pr, base: $base, head: $head, merge: $merge, run: $run, attempt: $attempt}' \
        > "$RUNNER_TEMP/assure-run-identity.json"
  - uses: actions/upload-artifact@v4
    with:
      name: assure-run-identity-${{ github.run_attempt }}
      path: ${{ runner.temp }}/assure-run-identity.json
      if-no-files-found: error
      retention-days: 30
  - name: Check bootstrap eligibility
    id: bootstrap
    working-directory: base
    shell: bash
    run: |
      test "$(git rev-parse HEAD)" = "$ASSURE_BASE"
      tools=$(git ls-tree "$ASSURE_BASE" -- tools/assure)
      if [[ -z $tools ]]; then
        history=$(git log --full-history --format=%H -1 "$ASSURE_BASE" -- tools/assure)
        test -z "$history" || { echo 'assure was previously present'; exit 1; }
        echo 'bootstrap: base has no assure history' | tee -a "$GITHUB_STEP_SUMMARY"
        echo 'skip=true' >> "$GITHUB_OUTPUT"
      else
        test -f docs/formal/TRUST_LEDGER.json
      fi
  - uses: actions/setup-go@v5
    if: steps.bootstrap.outputs.skip != 'true'
    with:
      go-version-file: base/go.mod
      cache: false
  - name: Build analyzers from base and classify TCB paths
    if: steps.bootstrap.outputs.skip != 'true'
    working-directory: base/tools/assure
    shell: bash
    run: |
      go build -o "$RUNNER_TEMP/ikesu-ledger" ./cmd/ikesu-ledger
      go build -o "$RUNNER_TEMP/ikesu-vet" ./cmd/ikesu-vet
      merged="$GITHUB_WORKSPACE/merged"
      test "$(git -C "$merged" rev-parse HEAD)" = "$ASSURE_MERGE"
      test "$(git -C "$merged" rev-parse HEAD^1)" = "$ASSURE_BASE"
      test "$(git -C "$merged" rev-parse HEAD^2)" = "$ASSURE_HEAD"
      "$RUNNER_TEMP/ikesu-ledger" tcb --root "$merged" --base "$ASSURE_BASE" --head "$ASSURE_MERGE" | tee -a "$GITHUB_STEP_SUMMARY"
  - name: Type check the PR merge tree using the base analyzer
    if: steps.bootstrap.outputs.skip != 'true'
    shell: bash
    run: |
      "$GITHUB_WORKSPACE/base/scripts/assure.sh" vet "$RUNNER_TEMP/ikesu-vet" "$GITHUB_WORKSPACE/merged" "$RUNNER_TEMP"
  - name: Compare the independently generated trust ledger
    if: steps.bootstrap.outputs.skip != 'true'
    shell: bash
    run: |
      "$RUNNER_TEMP/ikesu-ledger" delta --root "$GITHUB_WORKSPACE/merged" \
        --base "$ASSURE_BASE" --head "$ASSURE_MERGE" \
        --vet-json "linux/amd64=$RUNNER_TEMP/linux.json" --vet-json "darwin/arm64=$RUNNER_TEMP/darwin.json"
`

func expectedAuditSteps() ([]any, error) {
	doc, err := yamlMap([]byte(expectedAuditStepsYAML))
	if err != nil {
		return nil, err
	}
	steps, ok := doc["steps"].([]any)
	if !ok {
		return nil, fmt.Errorf("expectedAuditStepsYAML did not decode to a step list")
	}
	return steps, nil
}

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

func checkNoContinueOnErrorKey(where string, fields map[string]any) error {
	if _, ok := fields["continue-on-error"]; ok {
		return fmt.Errorf("%s must not declare continue-on-error", where)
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

// validateAssureDeltaWorkflowLayout enforces the strict 3-job split layout
// (identify -> read-only assure-delta -> report), rejecting the legacy 1-job
// layout and any hybrid, broadened-permission, or audit-bypass shape.
func validateAssureDeltaWorkflowLayout(wf map[string]any) error {
	if _, hasDefaults := wf["defaults"]; hasDefaults {
		return fmt.Errorf("workflow must not declare top-level defaults")
	}
	wfPerm, wfHasPerm := wf["permissions"]
	if err := checkPermExact(wfPerm, wfHasPerm, map[string]int{}); err != nil {
		return fmt.Errorf("workflow: %w", err)
	}
	jobs := child(wf, "jobs")
	jobNames := slices.Sorted(maps.Keys(jobs))
	if !slices.Equal(jobNames, []string{"assure-delta", "identify", "report"}) {
		return fmt.Errorf("unexpected job layout %v, want [assure-delta identify report]", jobNames)
	}

	// 1. identify job (no checkout; pull-requests: read, statuses: write)
	identifyJob, _ := jobs["identify"].(map[string]any)
	if err := checkNoContinueOnErrorKey("identify job", identifyJob); err != nil {
		return err
	}
	if _, hasDefaults := identifyJob["defaults"]; hasDefaults {
		return fmt.Errorf("identify job must not declare defaults")
	}
	if identifyJob["if"] != "github.event.workflow_run.event == 'pull_request'" {
		return fmt.Errorf("identify job if = %#v, want pull_request event guard", identifyJob["if"])
	}
	idPerm, idHasPerm := identifyJob["permissions"]
	if err := checkPermExact(idPerm, idHasPerm, map[string]int{"pull-requests": 1, "statuses": 2}); err != nil {
		return fmt.Errorf("identify job: %w", err)
	}
	if hasCheckoutStep(identifyJob) {
		return fmt.Errorf("identify job must not run actions/checkout")
	}
	idEnv := child(identifyJob, "env")
	if len(idEnv) != 1 || idEnv["ASSURE_HEAD"] != "${{ github.event.workflow_run.head_sha }}" {
		return fmt.Errorf("identify job env = %#v, want only ASSURE_HEAD from workflow_run.head_sha", idEnv)
	}
	idOutputs := child(identifyJob, "outputs")
	if len(idOutputs) != 4 {
		return fmt.Errorf("identify job outputs = %#v, want exactly 4 outputs", idOutputs)
	}
	for _, key := range []string{"head", "pr", "base", "merge_ref"} {
		want := "${{ steps.identify.outputs." + key + " }}"
		if got := idOutputs[key]; got != want {
			return fmt.Errorf("identify output %q = %#v, want %q", key, got, want)
		}
	}
	idSteps := workflowSteps(identifyJob["steps"])
	if len(idSteps) != 2 {
		return fmt.Errorf("identify job: expected 2 steps (identify + failure report), got %d", len(idSteps))
	}
	if err := checkNoContinueOnErrorKey("identify step", idSteps[0].fields); err != nil {
		return err
	}
	if idSteps[0].fields["id"] != "identify" {
		return fmt.Errorf("identify step id = %#v, want %q", idSteps[0].fields["id"], "identify")
	}
	if cond, hasCond := idSteps[0].fields["if"]; hasCond {
		return fmt.Errorf("identify step must not be conditional: if=%#v", cond)
	}
	if _, overridden := child(idSteps[0].fields, "env")["ASSURE_HEAD"]; overridden {
		return fmt.Errorf("identify step must not override ASSURE_HEAD")
	}
	if _, ok := idSteps[0].fields["run"].(string); !ok {
		return fmt.Errorf("identify step must be run script")
	}
	if err := checkNoContinueOnErrorKey("identify failure step", idSteps[1].fields); err != nil {
		return err
	}
	idFailIf, _ := idSteps[1].fields["if"].(string)
	if idFailIf != "(failure() || cancelled()) && env.ASSURE_HEAD != ''" {
		return fmt.Errorf("identify failure step if = %q, want %q", idFailIf, "(failure() || cancelled()) && env.ASSURE_HEAD != ''")
	}
	if _, overridden := child(idSteps[1].fields, "env")["ASSURE_HEAD"]; overridden {
		return fmt.Errorf("identify failure step must not override ASSURE_HEAD")
	}
	if _, ok := idSteps[1].fields["run"].(string); !ok {
		return fmt.Errorf("identify failure step must be run script")
	}

	// 2. assure-delta job (read-only contents: read; exact env & exact steps)
	auditJob, _ := jobs["assure-delta"].(map[string]any)
	if err := checkNoContinueOnErrorKey("assure-delta job", auditJob); err != nil {
		return err
	}
	if _, hasOutputs := auditJob["outputs"]; hasOutputs {
		return fmt.Errorf("assure-delta job must not declare outputs")
	}
	if _, hasDefaults := auditJob["defaults"]; hasDefaults {
		return fmt.Errorf("assure-delta job must not declare defaults")
	}
	auditPerm, auditHasPerm := auditJob["permissions"]
	if err := checkPermExact(auditPerm, auditHasPerm, map[string]int{"contents": 1}); err != nil {
		return fmt.Errorf("assure-delta job: %w", err)
	}
	if !slices.Equal(scalars(auditJob["needs"]), []string{"identify"}) {
		return fmt.Errorf("assure-delta job needs = %v, want [identify]", auditJob["needs"])
	}
	if auditJob["if"] != "github.event.workflow_run.event == 'pull_request'" {
		return fmt.Errorf("assure-delta job if = %#v, want pull_request event guard", auditJob["if"])
	}
	wantAuditEnv := map[string]any{
		"ASSURE_HEAD":      "${{ needs.identify.outputs.head }}",
		"ASSURE_PR":        "${{ needs.identify.outputs.pr }}",
		"ASSURE_BASE":      "${{ needs.identify.outputs.base }}",
		"ASSURE_MERGE_REF": "${{ needs.identify.outputs.merge_ref }}",
		"GOTOOLCHAIN":      "local",
		"GOWORK":           "off",
		"GOFLAGS":          "-mod=readonly",
		"CGO_ENABLED":      "0",
		"GOPROXY":          "https://proxy.golang.org",
		"GOVCS":            "*:off",
	}
	if !reflect.DeepEqual(child(auditJob, "env"), wantAuditEnv) {
		return fmt.Errorf("assure-delta job env mismatch:\ngot:  %#v\nwant: %#v", child(auditJob, "env"), wantAuditEnv)
	}
	wantSteps, err := expectedAuditSteps()
	if err != nil {
		return err
	}
	if !reflect.DeepEqual(auditJob["steps"], wantSteps) {
		return fmt.Errorf("assure-delta job steps differ from expected exact audit pipeline")
	}

	// 3. report job (no checkout; statuses: write only; only needs.assure-delta.result)
	reportJob, _ := jobs["report"].(map[string]any)
	if err := checkNoContinueOnErrorKey("report job", reportJob); err != nil {
		return err
	}
	if _, hasDefaults := reportJob["defaults"]; hasDefaults {
		return fmt.Errorf("report job must not declare defaults")
	}
	repPerm, repHasPerm := reportJob["permissions"]
	if err := checkPermExact(repPerm, repHasPerm, map[string]int{"statuses": 2}); err != nil {
		return fmt.Errorf("report job: %w", err)
	}
	repNeeds := slices.Sorted(slices.Values(scalars(reportJob["needs"])))
	if !slices.Equal(repNeeds, []string{"assure-delta", "identify"}) {
		return fmt.Errorf("report job needs = %v, want [assure-delta identify]", repNeeds)
	}
	repJobIf, _ := reportJob["if"].(string)
	if repJobIf != "always() && github.event.workflow_run.event == 'pull_request'" {
		return fmt.Errorf("report job if = %q, want exact always()+pull_request guard", repJobIf)
	}
	if hasCheckoutStep(reportJob) {
		return fmt.Errorf("report job must not run actions/checkout")
	}
	if err := checkNoUntrustedAuditRefs(reportJob); err != nil {
		return err
	}
	repEnv := child(reportJob, "env")
	if len(repEnv) != 1 || repEnv["ASSURE_HEAD"] != "${{ needs.identify.outputs.head }}" {
		return fmt.Errorf("report job env = %#v, want only ASSURE_HEAD from identify output", repEnv)
	}
	repSteps := workflowSteps(reportJob["steps"])
	if len(repSteps) != 2 {
		return fmt.Errorf("report job: expected exactly download + report steps, got %d", len(repSteps))
	}
	dlStep := repSteps[0].fields
	if err := checkNoContinueOnErrorKey("report download step", dlStep); err != nil {
		return err
	}
	dlUses, _ := dlStep["uses"].(string)
	dlWith := child(dlStep, "with")
	dlIf, _ := dlStep["if"].(string)
	if !strings.HasPrefix(dlUses, "actions/download-artifact@") ||
		len(dlWith) != 2 ||
		dlWith["name"] != "assure-run-identity-${{ github.run_attempt }}" ||
		dlWith["path"] != "${{ runner.temp }}/identity" ||
		dlIf != "needs.identify.result == 'success' && needs.assure-delta.result == 'success'" {
		return fmt.Errorf("report download step mismatch: uses=%q if=%q with=%#v", dlUses, dlIf, dlWith)
	}
	reportStep := repSteps[1].fields
	if err := checkNoContinueOnErrorKey("report step", reportStep); err != nil {
		return err
	}
	reportIf, _ := reportStep["if"].(string)
	if reportIf != "always() && env.ASSURE_HEAD != ''" {
		return fmt.Errorf("report step if = %q, want %q", reportIf, "always() && env.ASSURE_HEAD != ''")
	}
	repStepEnv := child(reportStep, "env")
	if _, overridden := repStepEnv["ASSURE_HEAD"]; overridden {
		return fmt.Errorf("report step must not override ASSURE_HEAD")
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
			return fmt.Errorf("report step env.%s = %#v, want %q", k, got, want)
		}
	}
	return nil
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
	if err := validateAssureDeltaWorkflowLayout(wf); err != nil {
		t.Fatalf("invalid workflow layout: %v", err)
	}
	jobs := child(wf, "jobs")
	idJob, _ := jobs["identify"].(map[string]any)
	repJob, _ := jobs["report"].(map[string]any)
	idSteps := workflowSteps(idJob["steps"])
	repSteps := workflowSteps(repJob["steps"])
	identifyRun, _ := idSteps[0].fields["run"].(string)
	identifyFailRun, _ := idSteps[1].fields["run"].(string)
	reportRun, _ := repSteps[1].fields["run"].(string)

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
			ghOutPath := filepath.Join(td, "github_output")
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

			if !gotOK {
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

	t.Run("identify_failure_step_skips_invalid_head", func(t *testing.T) {
		td := t.TempDir()
		statusesPath := filepath.Join(td, "statuses.log")
		fakeBin := filepath.Join(td, "bin")
		if err := os.MkdirAll(fakeBin, 0o700); err != nil {
			t.Fatal(err)
		}
		makeFakeGH(t, fakeBin, "", "", statusesPath, true)
		failCmd := exec.Command("bash", "-euo", "pipefail", "-c", identifyFailRun)
		failCmd.Env = append(os.Environ(),
			"PATH="+fakeBin+":"+os.Getenv("PATH"),
			"GITHUB_REPOSITORY="+repo,
			"GH_TOKEN=dummy",
			"ASSURE_HEAD=not-a-40-hex-sha",
			"RUN_URL="+runURL,
		)
		if out, err := failCmd.CombinedOutput(); err != nil {
			t.Fatalf("unexpected error: %v\n%s", err, string(out))
		}
		if _, err := os.Stat(statusesPath); !os.IsNotExist(err) {
			t.Fatalf("invalid head must not post any status")
		}
	})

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
	if err := validateAssureDeltaWorkflowLayout(wf); err != nil {
		t.Fatal(err)
	}
}

func TestAssureDeltaWorkflowLayoutRejectsInvalidShapes(t *testing.T) {
	t.Parallel()
	wfPath := filepath.Join("..", "..", "..", "..", ".github", "workflows", "assure-delta.yml")
	rawCurrent, err := os.ReadFile(wfPath)
	if err != nil {
		t.Fatal(err)
	}
	validSplit := string(rawCurrent)
	curWF, err := yamlMap(rawCurrent)
	if err != nil {
		t.Fatal(err)
	}
	if err := validateAssureDeltaWorkflowLayout(curWF); err != nil {
		t.Fatalf("current workflow must pass: %v", err)
	}

	// Legacy single-job layout is now rejected.
	legacySingle := `name: Assure delta
on:
  workflow_run:
    workflows: [CI]
    types: [completed]
permissions:
  contents: read
  pull-requests: read
  statuses: write
jobs:
  assure-delta:
    runs-on: ubuntu-24.04
    steps:
      - run: echo legacy
`
	if m, err := yamlMap([]byte(legacySingle)); err != nil {
		t.Fatal(err)
	} else if err := validateAssureDeltaWorkflowLayout(m); err == nil {
		t.Fatal("legacy single-job layout must be rejected after split")
	}

	for _, tc := range []struct {
		name, old, next string
	}{
		{"missing_report_job", "  report:\n" + strings.Split(validSplit, "  report:\n")[1], ""},
		{"extra_job", "  report:\n", "  extra:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo x\n  report:\n"},
		{"workflow_permissions_not_empty", "permissions: {}", "permissions:\n  statuses: write"},
		{"workflow_top_level_defaults", "permissions: {}", "permissions: {}\ndefaults:\n  run:\n    shell: bash {0} || true"},
		{"unknown_permission_scope", "    permissions:\n      contents: read", "    permissions:\n      contents: read\n      artifact-metadata: write"},
		{"audit_has_statuses_write", "    permissions:\n      contents: read", "    permissions:\n      contents: read\n      statuses: write"},
		{"audit_has_outputs", "    permissions:\n      contents: read", "    permissions:\n      contents: read\n    outputs:\n      ok: true"},
		{"audit_has_defaults_shell", "    permissions:\n      contents: read", "    permissions:\n      contents: read\n    defaults:\n      run:\n        shell: bash {0} || true"},
		{"audit_job_continue_on_error", "    permissions:\n      contents: read", "    permissions:\n      contents: read\n    continue-on-error: false"},
		{"identify_missing_assure_head_env", "    env:\n      ASSURE_HEAD: ${{ github.event.workflow_run.head_sha }}\n", ""},
		{"identify_job_if_weakened", "  identify:\n    if: github.event.workflow_run.event == 'pull_request'", "  identify:\n    if: false"},
		{"identify_first_step_conditional", "      - name: Identify the pull request and mark the audit pending\n        id: identify", "      - name: Identify the pull request and mark the audit pending\n        id: identify\n        if: false"},
		{"identify_checks_out_code", "      - name: Identify the pull request and mark the audit pending", "      - uses: actions/checkout@v4\n      - name: Identify the pull request and mark the audit pending"},
		{"identify_output_mismatch", "      head: ${{ steps.identify.outputs.head }}", "      head: ${{ steps.other.outputs.head }}"},
		{"identify_missing_failure_step", "      - name: Report identification failure on the PR head\n" + strings.Split(strings.Split(validSplit, "      - name: Report identification failure on the PR head\n")[1], "\n  assure-delta:")[0], ""},
		{"identify_failure_step_missing_cancelled", "        if: (failure() || cancelled()) && env.ASSURE_HEAD != ''", "        if: failure() && env.ASSURE_HEAD != ''"},
		{"audit_extra_step_inserted", "      - name: Type check the PR merge tree using the base analyzer", "      - name: Tamper PATH\n        run: echo ok\n      - name: Type check the PR merge tree using the base analyzer"},
		{"audit_step_shell_or_true", "      - name: Type check the PR merge tree using the base analyzer\n        if: steps.bootstrap.outputs.skip != 'true'\n        shell: bash", "      - name: Type check the PR merge tree using the base analyzer\n        if: steps.bootstrap.outputs.skip != 'true'\n        shell: bash {0} || true"},
		{"audit_bootstrap_always_skip", "          test -f docs/formal/TRUST_LEDGER.json", "          echo 'skip=true' >> \"$GITHUB_OUTPUT\""},
		{"record_drops_parent_check", `          test "$(git -C "$merged" rev-parse HEAD^1)" = "$ASSURE_BASE"` + "\n", ""},
		{"vet_continue_on_error", "      - name: Type check the PR merge tree using the base analyzer\n", "      - name: Type check the PR merge tree using the base analyzer\n        continue-on-error: false\n"},
		{"vet_or_true_bypass", `          "$GITHUB_WORKSPACE/base/scripts/assure.sh" vet "$RUNNER_TEMP/ikesu-vet" "$GITHUB_WORKSPACE/merged" "$RUNNER_TEMP"`, `          "$GITHUB_WORKSPACE/base/scripts/assure.sh" vet "$RUNNER_TEMP/ikesu-vet" "$GITHUB_WORKSPACE/merged" "$RUNNER_TEMP" || true`},
		{"delta_or_true_bypass", `            --vet-json "linux/amd64=$RUNNER_TEMP/linux.json" --vet-json "darwin/arm64=$RUNNER_TEMP/darwin.json"`, `            --vet-json "linux/amd64=$RUNNER_TEMP/linux.json" --vet-json "darwin/arm64=$RUNNER_TEMP/darwin.json" || true`},
		{"delta_wrong_if", "      - name: Compare the independently generated trust ledger\n        if: steps.bootstrap.outputs.skip != 'true'", "      - name: Compare the independently generated trust ledger\n        if: false"},
		{"audit_missing_upload", "          if-no-files-found: error", "          if-no-files-found: ignore"},
		{"report_checks_out_code", "      - name: Download the audited PR identity", "      - uses: actions/checkout@v4\n      - name: Download the audited PR identity"},
		{"report_head_from_event_not_identify", "    env:\n      ASSURE_HEAD: ${{ needs.identify.outputs.head }}\n    steps:\n      - name: Download the audited PR identity", "    env:\n      ASSURE_HEAD: ${{ github.event.workflow_run.head_sha }}\n    steps:\n      - name: Download the audited PR identity"},
		{"report_job_env_extra_audit_output", "    env:\n      ASSURE_HEAD: ${{ needs.identify.outputs.head }}\n    steps:\n      - name: Download the audited PR identity", "    env:\n      ASSURE_HEAD: ${{ needs.identify.outputs.head }}\n      LEAK: ${{ needs.assure-delta.outputs.head }}\n    steps:\n      - name: Download the audited PR identity"},
		{"report_run_reads_audit_output", "          state=failure", "          # ${{ needs.assure-delta.outputs.ok }}\n          state=failure"},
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
			if err := validateAssureDeltaWorkflowLayout(m); err == nil {
				t.Fatalf("expected invalid shape %s to fail", tc.name)
			}
		})
	}
}
