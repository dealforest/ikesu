package android

import (
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/creack/pty"
	"github.com/kazuph/ikesu/internal/kitty"
)

func TestPTYScreenEnvEnablesRemoteKittyImagesAndStripsMultiplexer(t *testing.T) {
	base := []string{
		"PATH=/usr/bin",
		"IKESU_PANE_ID=p1",
		"IKESU_SELECTION_FILE=/tmp/old.json",
		"IKESU_CONFIG=/tmp/old.toml",
		"TERM=xterm-256color",
		"TERM_PROGRAM=tmux",
		"COLORTERM=24bit",
		"KITTY_WINDOW_ID=99",
		"TMUX=/tmp/tmux-1000/default,123,0",
		"STY=1234.pts-0.host",
	}
	env := ptyScreenEnv(base, "/tmp/nested.toml", "/tmp/dev.json")

	for _, unexpectedPrefix := range []string{"IKESU_PANE_ID=", "KITTY_WINDOW_ID=", "TERM=xterm-256color", "TERM_PROGRAM=tmux", "TMUX=", "STY="} {
		for _, kv := range env {
			if kv == unexpectedPrefix || len(kv) >= len(unexpectedPrefix) && kv[:len(unexpectedPrefix)] == unexpectedPrefix {
				t.Fatalf("unexpected inherited env %q in %v", kv, env)
			}
		}
	}
	for _, want := range []string{
		"PATH=/usr/bin",
		"TERM=xterm-ghostty",
		"TERM_PROGRAM=ghostty",
		"COLORTERM=truecolor",
		"IKESU_REMOTE_SCREEN=1",
		"IKESU_CONFIG=/tmp/nested.toml",
		"IKESU_SELECTION_FILE=/tmp/dev.json",
	} {
		if !slices.Contains(env, want) {
			t.Fatalf("missing %q in %v", want, env)
		}
	}

	// Verify actual kitty capability behavior when applying ptyScreenEnv entries directly.
	for _, key := range []string{"TERM_PROGRAM", "TERM", "KITTY_WINDOW_ID", "SSH_CONNECTION", "SSH_TTY", "IKESU_REMOTE_SCREEN", "TMUX", "STY"} {
		t.Setenv(key, "")
		os.Unsetenv(key)
	}
	for _, kv := range env {
		if k, v, ok := strings.Cut(kv, "="); ok {
			t.Setenv(k, v)
		}
	}
	master, terminal, err := pty.Open()
	if err != nil {
		t.Fatal(err)
	}
	defer master.Close()
	defer terminal.Close()
	if !kitty.SupportsImages(terminal, terminal) {
		t.Error("expected kitty.SupportsImages == true under ptyScreenEnv")
	}
	if kitty.SupportsTerminal(terminal, terminal, false) {
		t.Error("expected kitty.SupportsTerminal == false under ptyScreenEnv")
	}
}

func TestAllowedTerminalReplyValidation(t *testing.T) {
	allowed := [][]byte{
		[]byte("\x1b[6;32;16t"),
		[]byte("\x1b[4;720;1280t"),
		[]byte("\x1b[0n"),
		[]byte("\x1b[12;34R"),
		[]byte("\x1b[12;34R\x1b[6;32;16t"),
		[]byte("\x1b[?62;22c"),
		[]byte("\x1b[>1;10;0c"),
		[]byte("\x1b]10;rgb:ffff/ffff/ffff\x07"),
		[]byte("\x1b]11;rgb:0000/0000/0000\x1b\\"),
		[]byte("\x1b_Gi=42;OK\x1b\\"),
		[]byte("\x1b[6;32;16t\x1b[0n"),
	}
	for _, b := range allowed {
		if !isAllowedTerminalReply(b) {
			t.Fatalf("expected allowed terminal reply for %q", b)
		}
	}

	disallowed := [][]byte{
		nil,
		[]byte(""),
		[]byte("ls\r"),
		[]byte("\x1b[?1016;2$y"),
		[]byte("\x1b]52;c;aGVsbG8=\x07"),
		[]byte("\x1b[A"),
		[]byte("\x1b[6;32;16tls"),
		[]byte("\x1b]10;abc\ndef\x07"),
		[]byte("\x1b_Pbad\x1b\\"),
	}
	for _, b := range disallowed {
		if isAllowedTerminalReply(b) {
			t.Fatalf("expected disallowed terminal reply for %q", b)
		}
	}
}
