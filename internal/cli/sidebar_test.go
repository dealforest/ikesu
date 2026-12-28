package cli

import (
	"bufio"
	"bytes"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

func serveOneSidebarResponse(t *testing.T, res api.SidebarListResult) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "ikesu-sidebar-cli-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sock := filepath.Join(dir, "ikesu.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				req, err := api.ReadRequest(bufio.NewReader(c))
				if err != nil {
					return
				}
				_ = api.WriteResponse(c, api.Success(req.ID, res))
			}(conn)
		}
	}()
	return sock
}

func TestSidebarCLIFormattingSanitizeAndExitCodes(t *testing.T) {
	t.Parallel()
	updated := time.Date(2026, 12, 27, 9, 1, 30, 0, time.UTC)
	updatedStr := updated.Format(time.RFC3339)
	wantLocal := updated.Local().Format("15:04:05")

	sock := serveOneSidebarResponse(t, api.SidebarListResult{
		Type:    "sidebar_list",
		Enabled: true,
		Plugins: []api.SidebarPluginItem{
			{
				File:            "\x1b[31mresources\x07.1m.sh",
				Title:           "\x1b[32mマシン\x00",
				Position:        "left",
				IntervalSeconds: 60,
				Ran:             true,
				UpdatedAt:       &updatedStr,
				Error:           "時間切れ（10s）\x1b[31m\x07",
				Lines:           []string{"CPU ████░░ 65%"},
			},
		},
	})

	run := func(args ...string) (int, string, string) {
		var out, errOut bytes.Buffer
		code := Run(append([]string{"sidebar"}, args...), Options{
			Stdout: &out,
			Stderr: &errOut,
			Getenv: func(k string) string {
				if k == "IKESU_SOCKET_PATH" {
					return sock
				}
				return ""
			},
		})
		return code, out.String(), errOut.String()
	}

	// Help documents exit status 1 on failed sections.
	code, out, errOut := run("help")
	if code != 0 || errOut != "" || !strings.Contains(out, "Exits with status 1") {
		t.Fatalf("help: code=%d out=%q err=%q", code, out, errOut)
	}

	// Text output shows local updated time, sanitizes ANSI/control chars from title/file/error,
	// preserves previous output, and exits 1.
	code, out, errOut = run()
	if code != 1 || errOut != "" {
		t.Fatalf("text: code=%d out=%q err=%q", code, out, errOut)
	}
	if strings.Contains(out, "\x1b") || strings.Contains(out, "\x07") || strings.Contains(out, "\x00") {
		t.Fatalf("control/ANSI leaked into text output: %q", out)
	}
	wantHeading := "マシン (resources.1m.sh, left, 1m, updated " + wantLocal + ")"
	if !strings.Contains(out, wantHeading) || !strings.Contains(out, "error: 時間切れ（10s）") || !strings.Contains(out, "CPU ████░░ 65%") {
		t.Fatalf("unexpected text output:\n%s", out)
	}

	// Explicit empty name must not fall back to listing all sections.
	code, out, errOut = run("")
	if code != 1 || out != "" || !strings.Contains(errOut, "not found") {
		t.Fatalf("empty name: code=%d out=%q err=%q", code, out, errOut)
	}
	code, out, errOut = run("", "extra")
	if code != 2 || out != "" || !strings.Contains(errOut, "usage:") {
		t.Fatalf("empty name + extra: code=%d out=%q err=%q", code, out, errOut)
	}
}
