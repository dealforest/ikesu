package main

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestBridgeCLIDispatch(t *testing.T) {
	t.Parallel()

	tmpDir := t.TempDir()
	binPath := filepath.Join(tmpDir, "ikesu")

	buildCtx, buildCancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer buildCancel()

	buildCmd := exec.CommandContext(buildCtx, "go", "build", "-o", binPath, ".")
	if out, err := buildCmd.CombinedOutput(); err != nil {
		t.Fatalf("go build failed: %v\n%s", err, string(out))
	}

	homeDir := filepath.Join(tmpDir, "home")
	cfgDir := filepath.Join(tmpDir, "config")
	stateDir := filepath.Join(tmpDir, "state")
	for _, dir := range []string{homeDir, cfgDir, stateDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
	}

	env := append(os.Environ(),
		"HOME="+homeDir,
		"IKESU_PLUGIN_CONFIG_DIR="+cfgDir,
		"IKESU_PLUGIN_STATE_DIR="+stateDir,
		"SLACK_DECISIONS_SABERA_SOCK="+filepath.Join(tmpDir, "missing-sabera.sock"),
	)

	cases := []struct {
		name           string
		args           []string
		wantStdoutPart string
	}{
		{
			name:           "bridge help",
			args:           []string{"bridge", "help"},
			wantStdoutPart: "ikesu bridge android",
		},
		{
			name:           "bridge mac-dialog help",
			args:           []string{"bridge", "mac-dialog", "help"},
			wantStdoutPart: "Usage: ikesu bridge mac-dialog",
		},
		{
			name:           "bridge slack help",
			args:           []string{"bridge", "slack", "help"},
			wantStdoutPart: "Usage: ikesu bridge slack",
		},
		{
			name:           "bridge slack check-sabera",
			args:           []string{"bridge", "slack", "check-sabera"},
			wantStdoutPart: `"glasses":null`,
		},
		{
			name:           "bridge android devices",
			args:           []string{"bridge", "android", "devices"},
			wantStdoutPart: "登録済みの端末はありません",
		},
	}

	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			runCtx, runCancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer runCancel()

			cmd := exec.CommandContext(runCtx, binPath, tc.args...)
			cmd.Env = env
			cmd.Stdin = nil
			var stdout, stderr bytes.Buffer
			cmd.Stdout = &stdout
			cmd.Stderr = &stderr

			if err := cmd.Run(); err != nil {
				t.Fatalf("ikesu %v failed: %v\nstdout: %s\nstderr: %s", tc.args, err, stdout.String(), stderr.String())
			}
			if !strings.Contains(stdout.String(), tc.wantStdoutPart) {
				t.Fatalf("ikesu %v stdout = %q, want substring %q (stderr: %q)", tc.args, stdout.String(), tc.wantStdoutPart, stderr.String())
			}
		})
	}
}
