package guard

import (
	"path/filepath"
	"testing"
)

func TestShellNoExecSyntaxCheckAllowedWithoutExecutingScript(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	script := filepath.Join(dir, "build.sh")
	if err := WriteExecutableForTest(script, []byte("#!/bin/sh\nrm -rf /etc/hosts\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	i := Input{Cwd: dir, Env: map[string]string{"PATH": "/usr/bin:/bin", "HOME": dir}}

	allowCases := []string{
		"bash -n build.sh",
		"sh -n build.sh",
		"zsh -n build.sh",
		"bash -o noexec build.sh",
		"bash -en build.sh",
		"bash -n -- build.sh",
		"cd '" + dir + "' && bash -n build.sh && echo sh-ok; command -v blender",
	}
	for _, line := range allowCases {
		_, v, _ := lineVerdict(Config{}, i, line)
		if v.Decision != "allow" {
			t.Fatalf("%q: got (%s, %s, %q), want allow", line, v.Decision, v.Rule, v.Reason)
		}
	}

	// Executing the same script without -n must still require approval.
	_, v, _ := lineVerdict(Config{}, i, "bash build.sh")
	if v.Decision != "ask" {
		t.Fatalf("bash build.sh: got (%s, %s, %q), want ask", v.Decision, v.Rule, v.Reason)
	}

	// Attempting to turn noexec back off (+n / +o noexec) must be rejected as an unknown shell option.
	for _, line := range []string{
		"bash -n +n build.sh",
		"bash -n +o noexec build.sh",
		"bash -o noexec +o noexec build.sh",
	} {
		_, v, _ := lineVerdict(Config{}, i, line)
		if v.Decision != "ask" || v.Rule != "shell-line" {
			t.Fatalf("%q: got (%s, %s, %q), want (ask, shell-line)", line, v.Decision, v.Rule, v.Reason)
		}
	}
}
