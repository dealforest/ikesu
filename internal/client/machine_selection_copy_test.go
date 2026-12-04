package client

import (
	"encoding/base64"
	"errors"
	"os"
	"runtime"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/endpoint"
)

func TestMachineSelectionCopyUsesLocalPasteboard(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("local pasteboard is macOS-only")
	}
	for _, key := range []string{"SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"} {
		t.Setenv(key, "")
	}
	const text = "日本語\nsecond line"
	for _, id := range []string{"local", "remote"} {
		t.Run(id, func(t *testing.T) {
			var written string
			m := &machineClient{
				active:          "local",
				endpoints:       map[string]*managedEndpoint{"local": {}},
				writePasteboard: func(text string) error { written = text; return nil },
			}
			m.endpoints[id] = &managedEndpoint{connection: &endpointConnection{writer: &writer{
				available: endpoint.Generation, methods: []string{endpoint.CopySelectionMessage},
			}}}
			event := endpointEvent{id: id, message: msg{
				Type: endpoint.CopySelectionMessage, Data: base64.StdEncoding.EncodeToString([]byte(text)),
			}}
			m.event(event)
			if written != text || m.notice != "" {
				t.Fatalf("pasteboard = %q, notice = %q", written, m.notice)
			}
			// An unavailable pasteboard falls back to OSC 52, as in the tui.
			path := t.TempDir() + "/terminal"
			out, err := os.Create(path)
			if err != nil {
				t.Fatal(err)
			}
			defer out.Close()
			m.out = out
			m.writePasteboard = func(string) error { return errors.New("pbcopy failed") }
			m.event(event)
			got, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if want := "\x1b]52;c;" + base64.StdEncoding.EncodeToString([]byte(text)) + "\a"; string(got) != want || m.notice != "" {
				t.Fatalf("terminal = %q, notice = %q", got, m.notice)
			}
		})
	}
}

func TestMachineSelectionCopyWithSSH(t *testing.T) {
	for _, key := range []string{"SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"} {
		t.Setenv(key, "")
	}
	for _, key := range []string{"SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"} {
		t.Run(key, func(t *testing.T) {
			t.Setenv(key, "test-ssh")
			path := t.TempDir() + "/terminal"
			out, err := os.Create(path)
			if err != nil {
				t.Fatal(err)
			}
			defer out.Close()
			m := &machineClient{
				active: "local", out: out,
				endpoints: map[string]*managedEndpoint{
					"remote": {connection: &endpointConnection{writer: &writer{
						available: endpoint.Generation, methods: []string{endpoint.CopySelectionMessage},
					}}},
				},
				writePasteboard: func(string) error { t.Fatal("SSH copy used pbcopy"); return nil },
			}
			encoded := base64.StdEncoding.EncodeToString([]byte("日本語\nsecond line"))
			m.event(endpointEvent{id: "remote", message: msg{Type: endpoint.CopySelectionMessage, Data: encoded}})
			written, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if string(written) != "\x1b]52;c;"+encoded+"\a" || m.notice != "" {
				t.Fatalf("terminal = %q, notice = %q", written, m.notice)
			}
		})
	}
}

func TestMachineSelectionCopyLimitsAndFailures(t *testing.T) {
	t.Setenv("SSH_CONNECTION", "test-ssh")
	const failure = "コピーできませんでした: "
	for _, tc := range []struct {
		name, data, reason, notice string
		closed, legacy, write      bool
	}{
		{name: "exact limit", data: base64.StdEncoding.EncodeToString(make([]byte, endpoint.MaxClipboardBytes)), write: true},
		{name: "over limit", data: base64.StdEncoding.EncodeToString(make([]byte, endpoint.MaxClipboardBytes+1)), notice: failure + "選択範囲が 1 MiB の上限を超えています"},
		{name: "server rejection", reason: "選択範囲が 1 MiB の上限を超えています", notice: failure + "選択範囲が 1 MiB の上限を超えています"},
		{name: "invalid base64", data: "!!!!", notice: failure + "illegal base64 data"},
		{name: "terminal failure", data: "eA==", closed: true, notice: failure + "write "},
		{name: "unnegotiated", data: "eA==", legacy: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			path := t.TempDir() + "/terminal"
			out, err := os.Create(path)
			if err != nil {
				t.Fatal(err)
			}
			defer out.Close()
			if tc.closed {
				if err := out.Close(); err != nil {
					t.Fatal(err)
				}
			}
			w := &writer{available: endpoint.Generation}
			if !tc.legacy {
				w.methods = []string{endpoint.CopySelectionMessage}
			}
			m := &machineClient{
				active: "local", out: out,
				endpoints:       map[string]*managedEndpoint{"local": {}, "remote": {connection: &endpointConnection{writer: w}}},
				writePasteboard: func(string) error { t.Fatal("SSH copy used pbcopy"); return nil },
			}
			m.event(endpointEvent{id: "remote", message: msg{Type: endpoint.CopySelectionMessage, Data: tc.data, Reason: tc.reason}})
			if (tc.notice == "" && m.notice != "") || !strings.HasPrefix(m.notice, tc.notice) {
				t.Fatalf("notice = %q, want prefix %q", m.notice, tc.notice)
			}
			written, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			want := ""
			if tc.write {
				want = "\x1b]52;c;" + tc.data + "\a"
			}
			if string(written) != want {
				t.Fatalf("terminal output has %d bytes, want %d matching bytes", len(written), len(want))
			}
		})
	}
}
