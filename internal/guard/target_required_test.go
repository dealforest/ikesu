package guard

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

func TestCloudTargetRequired(t *testing.T) {
	t.Parallel()
	var cases []tierCase
	for _, line := range []string{
		"aws s3 ls",
		"AWS_PROFILE=p aws s3 ls",
		"aws deploy list-applications",
		"aws s3 ls # deploy",
		"aws s3 cp ./file help",
		"aws s3 cp ./file s3://bucket/ --query help",
		"aws s3 ls -- --profile dev",
		"aws --query --profile s3 ls",
		"aws --profile a --profile b s3 ls",
		"aws --profile= --profile p s3 ls",
		"aws --profile a --profile \"$P\" --profile b s3 ls",
		"gcloud compute instances list",
		"CLOUDSDK_CORE_PROJECT=dev gcloud compute instances list",
		"gcloud --format project compute instances list --project=",
		"npx wrangler deploy",
		"npx --yes --prefix /tmp wrangler@4 deploy",
		"npx --package wrangler wrangler deploy",
		"bunx wrangler@4 deploy",
		"pnpm -C /tmp exec wrangler deploy",
		"wrangler pages deploy ./dist --env stage",
		"wrangler d1 execute db --remote --command 'SELECT 1'",
		"wrangler d1 execute db --remote --local --command 'SELECT 1'",
		"wrangler d1 execute db --command --local",
		"wrangler d1 execute db --local=",
		"wrangler deploy --local",
		"wrangler deploy --env stage -e production",
		"kubectl get pods",
		"kubectl exec pod -- echo --context dev",
		"kubectl --namespace --context dev get pods",
		"kubectl version",
		"helm install x ./c",
		"TF_WORKSPACE= terraform apply",
		"terraform apply -var-file=dev.tfvars",
		"terraform -chdir ./infra plan",
		"export TF_WORKSPACE=dev; terraform plan",
		"TF_WORKSPACE=dev; terraform plan",
		"env TF_WORKSPACE=dev tofu apply",
		"TF_WORKSPACE=dev env -u TF_WORKSPACE terraform apply",
		"pulumi up",
		"firebase deploy",
		"fly deploy",
		"heroku ps",
		"heroku apps info",
		"az vm list",
		"bq query 'select 1'",
		"aws --endpoint-url https://localhost.example.com s3 ls",
		"aws --endpoint-url http://localhost:4566 --endpoint-url https://example.com s3 ls",
		"aws --endpoint-url http://localhost:4566 --endpoint-url http://localhost:4566 s3 ls",
		"aws --endpoint-url http://user@localhost:4566 s3 ls",
		"aws --endpoint-url http://[::1%25lo0]:4566 s3 ls",
		"HTTPS_PROXY=http://proxy.example.com aws --endpoint-url https://localhost:4566 s3 ls",
		"export https_proxy=http://proxy.example.com; aws --endpoint-url https://localhost:4566 s3 ls",
		"aws --endpoint-url \"$E\" s3 ls",
		"aws --endpoint-url http://localhost:4566 s3 ls; kubectl get pods",
		"npx wrangler deploy --env stage; aws s3 ls",
		"ikesu guard sandbox --net -- aws s3 ls",
	} {
		cases = append(cases, tierCase{line: line, decision: "deny", rule: "target-required"})
	}
	// With the target written, the command goes on to the rules it had before
	// (no new approval for naming an environment).
	cases = append(cases,
		askCase("aws --profile default s3 ls", "aws", TierL2, DestAWSProfile),
		askCase("aws --profile \"$P\" s3 ls", "aws", TierL3, ""),
		askCase("aws --version", "aws", TierL3, ""),
		askCase("aws s3 help", "aws", TierL3, ""),
		askCase("aws s3 cp help", "aws", TierL3, ""),
		askCase("aws --endpoint-url http://localhost:4566 s3 sync . s3://b --delete", "aws", TierL3, DestEmulator),
		allowLine("gcloud --project=p compute instances list"),
		allowLine("bq --project_id=p query 'select 1'"),
		allowLine("kubectl --context kind-test get pods"),
		// The line knows CTX is unset here, so kubectl would use its default context.
		tierCase{line: "kubectl --context=\"$CTX\" get pods", decision: "deny", rule: "target-required"},
		askCase("wrangler d1 execute db --env live --command=DELETE --command=SELECT", "d1-sql-write", TierL3, ""),
		askCase("wrangler deploy --env stage", "", TierL3, ""),
		askCase("wrangler deploy -estage", "", TierL3, ""),
		askCase("wrangler pages deploy ./dist --project-name my-pages", "", TierL3, ""),
		allowLine("pulumi up -sdev"),
		askCase("firebase deploy -Pdev", "", TierL3, ""),
		askCase("flyctl deploy -adev", "", TierL3, ""),
		allowLine("heroku ps -a dev"),
		allowLine("az --subscription=dev vm list"),
		tierCase{line: "aws --endpoint-url http://localhost:4566 s3 ls", decision: "allow", rule: "aws-emulator", dest: DestEmulator},
		tierCase{line: "aws --endpoint-url http://127.0.0.1:4566 --profile x s3 ls", decision: "allow", rule: "aws-emulator", dest: DestEmulator},
		tierCase{line: "aws --endpoint-url='http://[::1]:4566' s3 ls", decision: "allow", rule: "aws-emulator", dest: DestEmulator},
		allowLine("TF_WORKSPACE=dev terraform plan"),
		allowLine("TF_WORKSPACE=dev tofu plan"),
		allowLine("TF_WORKSPACE=\"$WS\" terraform plan"),
		allowLine("helm template ./c"),
		allowLine("kubectl config get-contexts"),
		allowLine("kubectl version --client"),
		allowLine("gcloud auth login"),
		allowLine("gcloud projects list"),
		allowLine("fly apps create example"),
		allowLine("heroku apps"),
		allowLine("npx wrangler dev --local"),
		allowLine("bunx wrangler@4 d1 execute db --local --command 'DROP TABLE x'"),
		allowLine("npx wrangler d1 execute --help"),
	)
	runTierCases(t, cases)
}

func TestCloudTargetAuthorization(t *testing.T) {
	t.Parallel()
	i, _, marker := tierPane(t, false)
	root := filepath.Dir(filepath.Dir(filepath.Dir(marker)))
	i.Env["AI_GUARD_REQUEST_REASON"] = "対象確認のテスト"
	i.Env["TF_WORKSPACE"] = "inherited"
	await := func(api.DecisionCreateParams, time.Duration) (api.Decision, error) {
		t.Fatal("target denial and emulator allow must not request approval")
		return api.Decision{}, nil
	}
	for _, line := range []string{"aws deploy list-applications", "terraform apply", "npx wrangler deploy"} {
		var out bytes.Buffer
		if AuthorizeLine(Config{}, root, i, line, &out, await) || !strings.Contains(out.String(), "承認を出さずに止めます") {
			t.Errorf("%q: %s", line, out.String())
		}
	}
	i.Command, i.Args = "aws", []string{"s3", "ls"}
	var out bytes.Buffer
	if Authorize(Config{}, root, i, "shim", &out, await) || !strings.Contains(out.String(), "承認を出さずに止めます") {
		t.Errorf("shim: %s", out.String())
	}
	out.Reset()
	if !AuthorizeLine(Config{}, root, i, "aws --endpoint-url http://localhost:4566 s3 ls", &out, await) {
		t.Fatalf("local emulator was stopped: %s", out.String())
	}
	log, err := os.ReadFile(filepath.Join(root, "guard", "decisions.jsonl"))
	if err != nil || !bytes.Contains(log, []byte(`"rule":"aws-emulator"`)) {
		t.Fatalf("local emulator decision missing from audit log: %v\n%s", err, log)
	}
}
