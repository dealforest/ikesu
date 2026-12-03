package cli

import (
	"bytes"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"testing"

	"github.com/kazuph/ikesu/internal/api"
	bridgecore "github.com/kazuph/ikesu/internal/bridge/core"
)

func TestDecisionSpecCLIOutputsCanonicalDialogSpec(t *testing.T) {
	t.Parallel()
	tmpDir, err := os.MkdirTemp("/tmp", "ikesu-spec-*")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(tmpDir) })
	sock := filepath.Join(tmpDir, "s.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		var req api.Request
		if err := json.NewDecoder(conn).Decode(&req); err != nil {
			return
		}
		body := "対象コマンド：rm -rf /tmp/foo"
		res, _ := json.Marshal(api.DecisionResult{
			Type: "decision",
			Decision: api.Decision{
				DecisionID: "d-spec-1",
				Kind:       "command_guard",
				Status:     "pending",
				Title:      "実行確認: rm",
				Body:       &body,
				AllowText:  true,
				Origin: &api.DecisionOrigin{
					WorkspaceLabel: "ikesu",
					TabLabel:       "boss",
					PaneID:         "p5",
					Agent:          "claude",
				},
				Options: []api.DecisionOption{
					{ID: "approve", Label: "承認", Role: "approve"},
					{ID: "deny", Label: "却下", Role: "deny"},
				},
			},
		})
		_ = json.NewEncoder(conn).Encode(api.Response{ID: req.ID, Result: res})
	}()

	var out, errBuf bytes.Buffer
	code := Run([]string{"decision", "spec", "d-spec-1", "--queue-remaining", "2"}, Options{
		Stdout: &out,
		Stderr: &errBuf,
		Getenv: func(k string) string {
			if k == "IKESU_SOCKET_PATH" {
				return sock
			}
			return ""
		},
	})
	if code != 0 {
		t.Fatalf("decision spec exited %d: stderr=%s stdout=%s", code, errBuf.String(), out.String())
	}
	var spec bridgecore.DialogSpec
	if err := json.Unmarshal(out.Bytes(), &spec); err != nil {
		t.Fatalf("invalid DialogSpec JSON: %v\n%s", err, out.String())
	}
	if spec.Kind != "command_guard" || spec.Title != "実行確認: rm" || spec.QueueRemaining != 2 || len(spec.Options) != 2 {
		t.Fatalf("unexpected spec: %+v", spec)
	}
}
