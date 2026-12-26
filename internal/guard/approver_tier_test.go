package guard

import "testing"

// 2026-12-14: approver の鍵を作る・信頼する・外す操作は、手元でも ssh 越しでも L3（ペインの AI が
// 自分の鍵を信頼させ、ほかのマシンの承認を自分で署名しないように）。読むだけの操作は止めない。
func TestTierTableGuardApprover(t *testing.T) {
	t.Parallel()
	var cases []tierCase
	for _, l := range []string{
		`ssh mini ikesu guard approver trust ed25519:AAAA`,
		`ssh -t mini 'ikesu --session x guard approver trust ed25519:AAAA --label mac'`,
		`ssh linux-bench "~/.local/bin/ikesu guard approver remove ed25519:AAAA"`,
		`ikesu guard approver trust ed25519:AAAA`,
		`ikesu --session x guard approver init --force`,
		`ikesu guard approver init`,
		`ikesu guard approver remove ed25519:AAAA`,
		`ikesu guard approver something-new`,
	} {
		cases = append(cases, askCase(l, "guard-boundary", 3, ""))
	}
	for _, l := range []string{
		`ikesu guard approver list`,
		`ikesu guard approver show`,
		`ikesu guard approver machine-id`,
	} {
		cases = append(cases, allowLine(l))
	}
	runTierCases(t, cases)
}
