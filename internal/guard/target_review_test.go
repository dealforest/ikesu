package guard

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestReviewedCloudOptionOperands(t *testing.T) {
	t.Parallel()
	runTierCases(t, []tierCase{
		{line: "helm --burst-limit 100 list", decision: "deny", rule: "target-required"},
		{line: "helm --qps 20 list", decision: "deny", rule: "target-required"},
		{line: "helm --qps=20 list", decision: "deny", rule: "target-required"},
		{line: "helm --future-option 20 list", decision: "deny", rule: "target-required"},
		{line: "helm --future-option 20 repo list", decision: "deny", rule: "target-required"},
		{line: "kubectl create configmap demo --from-literal --context=dev", decision: "deny", rule: "target-required"},
		{line: "kubectl --future-option --context=dev get pods", decision: "deny", rule: "target-required"},
		{line: "kubectl --as --help get pods", decision: "deny", rule: "target-required"},
		allowLine("helm --burst-limit=100 --kube-context dev list"),
		allowLine("helm --debug list --kube-context=dev"),
		allowLine("kubectl --context dev create configmap demo --from-literal=name=value"),
		allowLine("kubectl create configmap demo --from-literal name=value --context=dev"),
	})
}

func TestReviewedCloudPackageRunners(t *testing.T) {
	t.Parallel()
	var cases []tierCase
	for _, runner := range []string{"npm exec --package=wrangler -- wrangler", "npm exec --package wrangler -- wrangler", "pnpm dlx wrangler", "bunx --package wrangler wrangler", "npx --package wrangler -- wrangler"} {
		body := runner + " d1 execute db"
		cases = append(cases,
			tierCase{line: body + " --remote --command 'UPDATE t SET x=1'", decision: "deny", rule: "target-required"},
			askCase(body+" --remote --env live --command 'UPDATE t SET x=1'", "d1-sql-write", TierL3, ""),
			allowLine(body+" --local --command 'UPDATE t SET x=1'"),
		)
	}
	cases = append(cases,
		tierCase{line: "npx firebase-tools deploy", decision: "deny", rule: "target-required"},
		tierCase{line: "npm exec --package=firebase-tools -- firebase deploy", decision: "deny", rule: "target-required"},
		askCase("npx firebase-tools deploy --project dev", "danger-word-line", TierL3, ""),
		allowLine("npm exec --package wrangler -- echo wrangler d1 execute db"),
	)
	runTierCases(t, cases)
}

func TestReviewedCloudEnvAndChildShell(t *testing.T) {
	t.Parallel()
	runTierCases(t, []tierCase{
		{line: "env -- FOO=x /opt/homebrew/bin/aws s3 ls", decision: "deny", rule: "target-required"},
		{line: "env -- TF_WORKSPACE=dev tofu apply", decision: "deny", rule: "target-required"},
		{line: "env -i sh -c 'aws s3 ls'", decision: "deny", rule: "target-required"},
		{line: "env -u BASH_ENV bash -c 'echo deploy; kubectl get pods'", decision: "deny", rule: "target-required"},
		askCase("env -i sh -c 'aws --profile dev s3 ls'", "shell-line", TierL3, ""),
		askCase("env -i sh -c 'echo ok'", "shell-line", TierL3, ""),
		askCase("env -u BASH_ENV bash -c 'echo ok' 'aws s3 ls'", "shell-line", TierL3, ""),
	})
}

func TestReviewedCloudDisplayOnly(t *testing.T) {
	t.Parallel()
	runTierCases(t, []tierCase{
		allowLine("kubectl --help"),
		allowLine("fly --help"),
		allowLine("heroku --help"),
		allowLine("gcloud compute instances list --help"),
		allowLine("wrangler d1 execute db --help"),
		allowLine("npm exec --package=wrangler -- wrangler d1 execute db -h"),
		{line: "kubectl exec pod -- echo --help", decision: "deny", rule: "target-required"},
		{line: "wrangler --version deploy", decision: "deny", rule: "target-required"},
		{line: "wrangler d1 execute db --command --help", decision: "deny", rule: "target-required"},
	})
}

func TestReviewedAWSLoopback(t *testing.T) {
	t.Parallel()
	runTierCases(t, []tierCase{
		askCase("aws --endpoint-url http://localhost:4566 eks update-kubeconfig --name t", "aws", TierL3, ""),
		askCase("aws --endpoint-url http://localhost:4566 s3 cp s3://b/key ./local", "aws", TierL3, ""),
		{line: "aws --endpoint-url http://localhost:4566 deploy list-applications", decision: "allow", rule: awsEmulatorRule, dest: DestEmulator},
		{line: "aws --endpoint-url http://localhost:4566 s3 ls", decision: "allow", rule: awsEmulatorRule, dest: DestEmulator},
		askCase("aws --endpoint-url http://localhost:4566 deploy list-applications; printf deploy", "danger-word-line", TierL3, ""),
		{line: "printf '%n' HTTPS_PROXY; aws --endpoint-url https://localhost:4566 s3 ls", decision: "deny", rule: "target-required"},
		askCase("aws --endpoint-url http://localhost:4566 deploy list-applications # publish", "danger-word-line", TierL1, ""),
		{line: "aws --endpoint-url http://localhost:4566 deploy list-applications; kubectl get pods", decision: "deny", rule: "target-required"},
		{line: "AWS_ENDPOINT_URL=http://localhost:4566 aws dynamodb list-tables", decision: "deny", rule: "target-required"},
		askCase("AWS_ENDPOINT_URL=http://localhost:4566 aws --profile p dynamodb list-tables", "aws", TierL3, DestUnknown),
	})
}

func TestReviewedAWSProfileAbbreviation(t *testing.T) {
	t.Parallel()
	runTierCases(t, []tierCase{
		{line: "aws --profile team-ro --prof other-ro s3 ls", decision: "deny", rule: "target-required"},
		{line: "aws --pro=other-ro --profile=team-ro s3 ls", decision: "deny", rule: "target-required"},
		{line: "aws --prof team-ro s3 ls", decision: "deny", rule: "target-required"},
		askCase("aws --profile team-ro --prof team-ro s3 ls", "aws", TierL3, DestUnknown),
		askCase("aws --profile team-ro --prof \"$PROFILE\" s3 ls", "aws", TierL3, ""),
		askCase("aws --profile team-ro --prof=\"$PROFILE\" s3 ls", "aws", TierL3, ""),
	})
}

func TestReviewedCloudAuditKinds(t *testing.T) {
	t.Parallel()
	if got := RuleKind(awsEmulatorRule); got != "ローカル" {
		t.Errorf("emulator category = %q", got)
	}
	if got := RuleKind("cloud-target"); got != KindOther {
		t.Errorf("retired category = %q", got)
	}
}

func TestReviewedTerraformWorkspaceShell(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	for _, shell := range []string{"/bin/bash", "/bin/zsh"} {
		for _, tool := range []string{"terraform", "tofu"} {
			t.Run(filepath.Base(shell)+"/"+tool, func(t *testing.T) {
				t.Parallel()
				root := t.TempDir()
				fake := filepath.Join(root, "fakebin")
				if err := os.Mkdir(fake, 0700); err != nil {
					t.Fatal(err)
				}
				if err := WriteExecutableForTest(filepath.Join(fake, tool), []byte("#!/bin/sh\nprintf 'ran:%s\\n' \"$TF_WORKSPACE\"\n"), 0700); err != nil {
					t.Fatal(err)
				}
				env := prepareGuardOptionsFixture(t, root, binary, shell, "PATH="+fake+":/usr/bin:/bin", "TF_WORKSPACE=inherited")
				for _, tc := range []struct {
					line string
					want string
				}{
					{line: tool + " plan"},
					{line: "TF_WORKSPACE=dev " + tool + " plan", want: "ran:dev"},
					{line: "export TF_WORKSPACE=other\n" + tool + " apply"},
					{line: "TF_WORKSPACE= " + tool + " apply"},
				} {
					err, output := runGuardOptionsScript(t, root, shell, env, nil, tc.line+"\n")
					if tc.want != "" {
						if err != nil || !strings.Contains(output, tc.want) {
							t.Errorf("%q: %v %s", tc.line, err, output)
						}
					} else if err == nil || strings.Contains(output, "ran:") || !strings.Contains(output, "TF_WORKSPACE=<名前>") {
						t.Errorf("%q was not stopped by the workspace rule: %v %s", tc.line, err, output)
					}
				}
			})
		}
	}
}

func TestFinalReviewKubernetesContextOperands(t *testing.T) {
	t.Parallel()
	cases := []tierCase{
		allowLine("kubectl logs pod-a -f --context=prod"),
		allowLine("kubectl logs pod-a -p --context=prod"),
		allowLine("kubectl logs pod-a -fp --context=prod"),
		allowLine("kubectl logs pod-a --follow=false --previous --context=prod"),
		allowLine("kubectl logs pod-a --since 10m --timestamps --context=prod"),
		allowLine("kubectl delete pod pod-a --now --context=prod"),
		allowLine("kubectl delete pod pod-a --cascade=foreground --context=prod"),
		allowLine("kubectl delete pod pod-a --dry-run --context=prod"),
		allowLine("kubectl --context dev get pods --as-user-extra --context=literal"),
		allowLine("kubectl delete -f manifest.yml --context=dev"),
		allowLine("kubectl create configmap demo --from-literal --context=literal --context=dev"),
		allowLine("kubectl exec -it pod --context=dev -- echo --context=prod"),
		allowLine("helm template ./chart --show-only templates/service.yaml"),
		allowLine("helm template ./chart -s templates/service.yaml"),
		allowLine("helm template ./chart --future-option data"),
		allowLine("kubectl config view --minify --flatten"),
		allowLine("kubectl config view --future-option data"),
	}
	for _, line := range []string{
		"kubectl --context dev logs pod-a -f --context=prod",
		"kubectl --context dev logs pod-a -p --context prod",
		"kubectl --context dev logs pod-a -fp --context=prod",
		"kubectl --context dev logs pod-a --since 10m --timestamps --context=prod",
		"kubectl --context dev delete pod pod-a --now --context prod",
		"kubectl --context dev delete pod pod-a --interactive --context prod",
		"kubectl --context dev delete pod pod-a --cascade --context=prod",
		"kubectl --context dev apply -f manifest.yml --dry-run --context=prod",
		"kubectl --context dev apply -f manifest.yml --validate --context=prod",
		"kubectl --context dev get pods --future-option --context=prod",
		"kubectl --context dev get pods --future-option --context prod",
		"kubectl --context dev get pods --future-option --namespace --context=prod",
		"kubectl get pods --future-option --namespace --help",
		"kubectl --context dev -f --context=prod logs pod-a",
		"helm list --kube-context dev --future-option --kube-context=prod",
		"kubectl create configmap demo --from-literal --context=dev",
		"kubectl delete -f --context=dev",
		"helm --future-option may-be-data template ./chart",
		"kubectl --future-option may-be-data config view",
	} {
		cases = append(cases, tierCase{line: line, decision: "deny", rule: "target-required"})
	}
	runTierCases(t, cases)
}

func TestFinalReviewWranglerWorkspaceRunners(t *testing.T) {
	t.Parallel()
	var cases []tierCase
	for _, runner := range []string{
		"npm exec -w app -- wrangler",
		"npm exec --workspace app -- wrangler",
		"npm exec -w=app -- wrangler",
		"npm --loglevel warn exec --userconfig /tmp/fixture.npmrc -- wrangler",
		"npm exec --workspace=app -- wrangler",
		"npm -w app exec --workspace=second -- wrangler",
		"npm --workspace app x -w second -- wrangler",
		"npm exec -w app -w second --package wrangler -- wrangler",
		"npm exec --ws -- wrangler",
		"npx --workspace app -- wrangler",
		"pnpm --filter app exec wrangler",
		"pnpm --filter-prod app --filter second exec wrangler",
		"pnpm -w exec wrangler",
		"bun x --package wrangler wrangler",
		"yarn dlx --package wrangler wrangler",
		"yarn exec wrangler",
	} {
		body := runner + " d1 execute db"
		cases = append(cases,
			tierCase{line: body + " --remote --command 'UPDATE t SET x=1'", decision: "deny", rule: "target-required"},
			askCase(body+" --remote --env live --command 'UPDATE t SET x=1'", "d1-sql-write", TierL3, ""),
			allowLine(body+" --local --command 'UPDATE t SET x=1'"),
		)
	}
	cases = append(cases,
		allowLine("npm exec --workspace wrangler -- echo wrangler d1 execute db"),
		allowLine("pnpm --filter wrangler exec echo wrangler d1 execute db"),
	)
	runTierCases(t, cases)
}

func TestFinalReviewAWSLocalReads(t *testing.T) {
	t.Parallel()
	const aws = "aws --endpoint-url http://localhost:4566 "
	var cases []tierCase
	for _, operation := range []string{
		"sts get-caller-identity",
		"dynamodb get-item --table-name t --key '{}'",
		"dynamodb batch-get-item --request-items '{}'",
		"dynamodb query --table-name t",
		"dynamodb scan --table-name t",
		"sqs get-queue-url --queue-name jobs",
		"s3api head-object --bucket b --key k",
	} {
		cases = append(cases, tierCase{line: aws + operation, decision: "allow", rule: awsEmulatorRule, dest: DestEmulator})
	}
	cases = append(cases,
		askCase(aws+"s3api get-object --bucket b --key k ./out", "aws", TierL3, DestEmulator),
		askCase(aws+"sts assume-role --role-arn example --role-session-name test", "aws", TierL3, DestEmulator),
		askCase(aws+"eks update-kubeconfig --name t", "aws", TierL3, DestEmulator),
		tierCase{line: "HTTPS_PROXY=http://proxy.example.com " + aws + "sts get-caller-identity", decision: "deny", rule: "target-required"},
	)
	runTierCases(t, cases)
}

func TestFinalReviewLoginShellCloudDenials(t *testing.T) {
	t.Parallel()
	runTierCases(t, []tierCase{
		{line: "env -i bash -lc 'aws s3 ls'", decision: "deny", rule: "target-required"},
		{line: "env -i bash -ilc 'aws s3 ls'", decision: "deny", rule: "target-required"},
		{line: "env -i bash --login -c 'aws s3 ls'", decision: "deny", rule: "target-required"},
		{line: "env -i bash -l -o errexit -c 'kubectl get pods'", decision: "deny", rule: "target-required"},
		{line: "env -u BASH_ENV bash -cl 'aws s3 ls'", decision: "deny", rule: "target-required"},
		askCase("env -i bash -lc 'aws --profile dev s3 ls'", "shell-line", TierL3, ""),
		askCase("env -i bash -lc 'echo ok' 'aws s3 ls'", "shell-line", TierL3, ""),
		askCase("env -i bash -nlc 'aws s3 ls'", "shell-line", TierL3, ""),
		askCase("env -i bash -l -o noexec -c 'aws s3 ls'", "shell-line", TierL3, ""),
	})
}
