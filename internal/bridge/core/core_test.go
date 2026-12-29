package core

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"image"
	"image/color"
	"image/png"
	"io"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

func strPtr(s string) *string { return &s }

func TestBuildDialogSpecAndApprovalParsing(t *testing.T) {
	body := "対象プロジェクト: ikesu\n必要な理由: テスト確認\n実施内容: git status を実行\n確認済み: diff を目視\n戻し方: git restore\nスクショ: `/tmp/proof.png`\nレポート: [html](</tmp/a%20b.html>)\n詳細: https://example.com/report"
	cmd := "git status && echo ok"
	d := api.Decision{
		DecisionID: "dec-1",
		Kind:       "command_guard",
		Title:      "危険コマンドの承認",
		Body:       strPtr(body),
		AllowText:  true,
		Options: []api.DecisionOption{
			{ID: "allow", Label: "許可", Description: strPtr("1回実行"), Preview: strPtr("preview\n")},
		},
		Origin: &api.DecisionOrigin{
			Machine:        "mini",
			WorkspaceLabel: "ikesu",
			PaneLabel:      "main",
			Agent:          "codex",
			Cwd:            "/Users/sample/src/ikesu",
			Command:        cmd,
			TargetCommand:  "git status",
			CommandUnits: []api.CommandUnit{
				{Op: "", Text: "git status", Label: "読む", Verdict: "allow"},
				{Op: "&&", Text: "echo ok", Label: "実行", Verdict: "ask", Rule: "r1", Reason: "need confirm", Variables: []string{"$temp = /tmp/x"}},
			},
			CommandVariables: []string{"$x は空です"},
		},
	}
	spec := BuildDialogSpec(d, Machine{ID: "mini", Label: "Mac mini"}, 2, 10*time.Minute, time.Unix(1700000000, 0))
	if spec.WindowTitle != "ikesu 判断待ち — ikesu" {
		t.Fatalf("WindowTitle = %q", spec.WindowTitle)
	}
	if spec.ApprovalTargetRange == nil || spec.ApprovalTargetRange.Start != 0 || spec.ApprovalTargetRange.Length != len("git status") {
		t.Fatalf("ApprovalTargetRange = %+v", spec.ApprovalTargetRange)
	}
	if spec.ApprovalUnitsHeading != "2行のうち 2行目が確認対象" {
		t.Fatalf("ApprovalUnitsHeading = %q", spec.ApprovalUnitsHeading)
	}
	// The Mac panel and the phone read these names from the JSON.
	if text, _ := json.Marshal(spec); !strings.Contains(string(text), `"variables":["$temp = /tmp/x"]`) || !strings.Contains(string(text), `"approval_variables":["$x は空です"]`) {
		t.Fatalf("variables are missing: %s", text)
	}
	if len(spec.ApprovalFields) != 5 {
		t.Fatalf("ApprovalFields len = %d, want 5", len(spec.ApprovalFields))
	}
	if len(spec.MediaSources) != 3 {
		t.Fatalf("MediaSources = %v", spec.MediaSources)
	}
	if spec.Options[0].Preview != "preview" {
		t.Fatalf("Preview = %q", spec.Options[0].Preview)
	}
}

func TestApprovalTargetRangeUTF16AndRunes(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name           string
		decision       api.Decision
		wantUTF16      *ApprovalRange
		wantRuneLength int
	}{
		{
			name: "japanese-whole-command",
			decision: api.Decision{
				Kind:   "command_guard",
				Origin: &api.DecisionOrigin{Command: "echo こんにちは"},
			},
			wantUTF16:      &ApprovalRange{Start: 0, Length: 10}, // UTF-8 is 20 bytes, UTF-16 is 10 units
			wantRuneLength: 10,
		},
		{
			name: "japanese-prefix",
			decision: api.Decision{
				Kind: "command_guard",
				Origin: &api.DecisionOrigin{
					Command:       "rm /outside/日本語.md && echo 完了",
					TargetCommand: "rm /outside/日本語.md",
				},
			},
			wantUTF16:      &ApprovalRange{Start: 0, Length: 18},
			wantRuneLength: 18,
		},
		{
			name: "emoji-surrogate-pair-whole",
			decision: api.Decision{
				Kind:   "command_guard",
				Origin: &api.DecisionOrigin{Command: "echo 🎉"},
			},
			wantUTF16:      &ApprovalRange{Start: 0, Length: 7}, // "echo " (5) + U+1F389 (2 UTF-16 units)
			wantRuneLength: 6,
		},
		{
			name: "emoji-surrogate-pair-prefix",
			decision: api.Decision{
				Kind: "command_guard",
				Origin: &api.DecisionOrigin{
					Command:       "rm /outside/🔥.txt && echo ok",
					TargetCommand: "rm /outside/🔥.txt",
				},
			},
			wantUTF16:      &ApprovalRange{Start: 0, Length: 18}, // 12 + 2 + 4
			wantRuneLength: 17,
		},
		{
			name: "claude-tool-permission-unicode",
			decision: api.Decision{
				Kind: "tool_permission",
				Origin: &api.DecisionOrigin{
					Agent:   "claude",
					Tool:    "Bash",
					Command: "echo こんにちは 🎉",
				},
			},
			wantUTF16:      &ApprovalRange{Start: 0, Length: 13}, // 5 + 5 + 1 + 2
			wantRuneLength: 12,
		},
		{
			name: "multibyte-leading-command-prefix",
			decision: api.Decision{
				Kind: "command_guard",
				Origin: &api.DecisionOrigin{
					Command:       "日本語コマンド && echo ok",
					TargetCommand: "日本語コマンド",
				},
			},
			wantUTF16:      &ApprovalRange{Start: 0, Length: 7},
			wantRuneLength: 7,
		},
		{
			name: "multibyte-duplicate-target-rejected",
			decision: api.Decision{
				Kind: "command_guard",
				Origin: &api.DecisionOrigin{
					Command:       "日本語 && 日本語",
					TargetCommand: "日本語",
				},
			},
			wantUTF16: nil,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			got := ApprovalTargetRange(tc.decision)
			gotRune := ApprovalTargetRuneRange(tc.decision)
			if tc.wantUTF16 == nil {
				if got != nil || gotRune != nil {
					t.Fatalf("got UTF16=%+v rune=%+v, want nil", got, gotRune)
				}
				return
			}
			if got == nil || *got != *tc.wantUTF16 {
				t.Fatalf("ApprovalTargetRange = %+v, want %+v", got, tc.wantUTF16)
			}
			if gotRune == nil || gotRune.Start != 0 || gotRune.Length != tc.wantRuneLength {
				t.Fatalf("ApprovalTargetRuneRange = %+v, want {Start:0 Length:%d}", gotRune, tc.wantRuneLength)
			}
		})
	}
}

func TestDiscoverRichContent(t *testing.T) {
	body := "画像: `/tmp/a.png`\n動画: /var/tmp/b.mp4\nHTML: [doc](/tmp/dir%201/c.html)\nMask /tmp/***/secret.png\nSite: https://example.org/docs"
	rc := DiscoverRichContent("Title", body, nil)
	if len(rc.Images) != 1 || rc.Images[0] != "/tmp/a.png" {
		t.Fatalf("Images = %v", rc.Images)
	}
	if len(rc.Videos) != 1 || rc.Videos[0] != "/var/tmp/b.mp4" {
		t.Fatalf("Videos = %v", rc.Videos)
	}
	if len(rc.Pages) != 1 || rc.Pages[0] != "/tmp/dir 1/c.html" {
		t.Fatalf("Pages = %v", rc.Pages)
	}
	if len(rc.Links) != 1 || rc.Links[0] != "https://example.org/docs" {
		t.Fatalf("Links = %v", rc.Links)
	}
}

func TestPublicAddressAndFetchPublicSSRF(t *testing.T) {
	cases := []struct {
		ip   string
		want bool
	}{
		{"8.8.8.8", true},
		{"1.1.1.1", true},
		{"127.0.0.1", false},
		{"10.0.0.1", false},
		{"172.16.0.1", false},
		{"192.168.1.1", false},
		{"169.254.169.254", false},
		{"100.64.0.1", false},
		{"::1", false},
		{"fe80::1", false},
		{"2001:db8::1", false},
		{"2606:4700:4700::1111", true},
	}
	for _, tc := range cases {
		addr := netip.MustParseAddr(tc.ip)
		if got := PublicAddress(addr); got != tc.want {
			t.Fatalf("PublicAddress(%s) = %v, want %v", tc.ip, got, tc.want)
		}
	}

	if _, err := FetchPublic(context.Background(), "http://localhost/test", 1024); err == nil {
		t.Fatal("expected localhost rejection")
	}
	if _, err := FetchPublic(context.Background(), "https://app.ts.net/test", 1024); err == nil {
		t.Fatal("expected ts.net rejection")
	}
	if _, err := FetchPublic(context.Background(), "https://example.com/x?token=abc", 1024); err == nil {
		t.Fatal("expected credential query rejection")
	}

	// Private DNS result is rejected before making a socket connection.
	_, err := fetchPublicWithLookup(context.Background(), "https://evil.example/img.png", 1024,
		func(context.Context, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("10.0.0.5")}, nil
		}, nil)
	if err == nil {
		t.Fatal("expected private IP rejection")
	}

	// Valid public lookup succeeds with custom roundTripper.
	resp, err := fetchPublicWithLookup(context.Background(), "https://example.com/ok", 1024,
		func(context.Context, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("93.184.216.34")}, nil
		},
		func(netip.Addr) http.RoundTripper {
			return roundTripFunc(func(*http.Request) (*http.Response, error) {
				return &http.Response{
					StatusCode: 200,
					Header:     http.Header{"Content-Type": []string{"text/html"}},
					Body:       io.NopCloser(strings.NewReader("<h1>ok</h1>")),
				}, nil
			})
		},
	)
	if err != nil || string(resp.Data) != "<h1>ok</h1>" {
		t.Fatalf("fetchPublicWithLookup failed: resp=%+v err=%v", resp, err)
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestAttachmentStoreAndImageValidation(t *testing.T) {
	dir := t.TempDir()
	store := NewAttachmentStore(dir, nil)
	draft, err := store.DraftDirectory("local", "d1")
	if err != nil {
		t.Fatal(err)
	}
	img := image.NewRGBA(image.Rect(0, 0, 2, 2))
	img.Set(0, 0, color.RGBA{R: 255, A: 255})
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	srcFile := filepath.Join(draft, "sample.png")
	if err := os.WriteFile(srcFile, buf.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
	if ext, err := ValidateImageBytes(buf.Bytes()); err != nil || ext != ".png" {
		t.Fatalf("ValidateImageBytes = (%q, %v)", ext, err)
	}
	saved, err := store.Save("local", "d1", []string{srcFile})
	if err != nil || len(saved) != 1 {
		t.Fatalf("Save = (%v, %v)", saved, err)
	}
	now := time.Now().UnixMilli()
	if _, err := store.QueueResolution("local", "d1", "answered", now); err != nil {
		t.Fatal(err)
	}
	recs, err := store.PendingResolutions("local")
	if err != nil || len(recs) != 1 {
		t.Fatalf("PendingResolutions = (%+v, %v)", recs, err)
	}
	if err := store.Resolve("local", "d1", "answered", now); err != nil {
		t.Fatal(err)
	}
	if err := store.FinishResolution("local", "d1"); err != nil {
		t.Fatal(err)
	}
	if _, err := store.Cleanup(now + RichRetentionDuration.Milliseconds() + 1); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(saved[0]); !os.IsNotExist(err) {
		t.Fatalf("expected expired attachment removal, got %v", err)
	}
	_ = base64.StdEncoding // keep import usage symmetrical if needed
}

func TestAcquireDaemonLock(t *testing.T) {
	dir := t.TempDir()
	unlock, err := AcquireDaemonLock(dir)
	if err != nil || unlock == nil {
		t.Fatalf("AcquireDaemonLock failed: %v", err)
	}
	if !LockHeld(dir) {
		t.Fatal("expected LockHeld true")
	}
	second, err := AcquireDaemonLock(dir)
	if !errors.Is(err, ErrLockHeld) || second != nil {
		t.Fatalf("expected second lock nil, got non-nil=%v err=%v", second != nil, err)
	}
	unlock()
	if LockHeld(dir) {
		t.Fatal("expected LockHeld false after unlock")
	}
}

func TestDisplayedByFocusedClient(t *testing.T) {
	dir := t.TempDir()
	sock := filepath.Join(dir, "default", "ikesu.sock")
	if err := os.MkdirAll(filepath.Dir(sock), 0700); err != nil {
		t.Fatal(err)
	}
	cv := NewClientViews(func(k string) string {
		if k == "IKESU_SOCKET_PATH" {
			return sock
		}
		return ""
	})
	d := api.Decision{
		Kind: "agent_prompt",
		Origin: &api.DecisionOrigin{
			Reason: "screen_prompt",
			PaneID: "p30",
		},
	}
	focused := true
	views := []api.ClientView{
		{
			Focused:          &focused,
			MachineID:        "local",
			Session:          "default",
			WorkspaceID:      "s1",
			WorkspacePaneIDs: []string{"p30", "p31"},
		},
	}
	if !DisplayedByFocusedClient(d, "local", cv, views) {
		t.Fatal("expected DisplayedByFocusedClient true")
	}

	// A command approval is answered in its pane's approval view: no dialog
	// while that pane is on screen in a focused client.
	views[0].PaneIDs = []string{"p30"}
	guardAsk := api.Decision{Kind: "command_guard", Origin: &api.DecisionOrigin{PaneID: "p30"}}
	if !DisplayedByFocusedClient(guardAsk, "local", cv, views) {
		t.Fatal("command approval of a visible pane in a focused client should not raise a dialog")
	}
	// The pane is in the space but not on screen (another tab): show it.
	hidden := guardAsk
	hidden.Origin = &api.DecisionOrigin{PaneID: "p31"}
	if DisplayedByFocusedClient(hidden, "local", cv, views) {
		t.Fatal("command approval of a pane not on screen should raise a dialog")
	}
	outside := guardAsk
	outside.Origin = &api.DecisionOrigin{PaneID: "p30", OutsidePane: true}
	if DisplayedByFocusedClient(outside, "local", cv, views) {
		t.Fatal("command approval from outside panes should raise a dialog")
	}
	// A client that reports its focused pane: the approval view opens only
	// there, so a command approval of another on-screen pane raises a dialog.
	views[0].PaneIDs = []string{"p30", "p32"}
	views[0].FocusedPaneID = "p30"
	if !DisplayedByFocusedClient(guardAsk, "local", cv, views) {
		t.Fatal("command approval of the focused pane should not raise a dialog")
	}
	side := guardAsk
	side.Origin = &api.DecisionOrigin{PaneID: "p32"}
	if DisplayedByFocusedClient(side, "local", cv, views) {
		t.Fatal("command approval of an on-screen pane that is not focused should raise a dialog")
	}
	views[0].FocusedPaneID = ""
	unfocused := false
	views[0].Focused = &unfocused
	if DisplayedByFocusedClient(guardAsk, "local", cv, views) {
		t.Fatal("command approval should raise a dialog when no client is focused")
	}
}

func TestExtractPageMetadataAndNamedLock(t *testing.T) {
	htmlDoc := []byte(`<!doctype html><html><head>
		<meta content="Example &amp; Co" property="og:site_name">
		<meta property="og:title" content="Deploy &lt;Guide&gt;">
		<meta property='og:image' content='/assets/card.png'>
		<title>Fallback Title</title>
	</head></html>`)
	meta := ExtractPageMetadata(htmlDoc, "https://example.com/docs/page")
	if meta.Title != "Deploy <Guide>" || meta.Site != "Example & Co" || meta.Image != "https://example.com/assets/card.png" {
		t.Fatalf("unexpected ExtractPageMetadata: %+v", meta)
	}
	fallback := ExtractPageMetadata([]byte(`<title>  Plain Title  </title>`), "https://sub.example.com/a")
	if fallback.Title != "Plain Title" || fallback.Site != "sub.example.com" || fallback.Image != "" {
		t.Fatalf("unexpected fallback metadata: %+v", fallback)
	}

	dir := t.TempDir()
	unlock, err := AcquireNamedLock(dir, "run.lock")
	if err != nil || unlock == nil {
		t.Fatalf("AcquireNamedLock failed: %v", err)
	}
	second, err := AcquireNamedLock(dir, "run.lock")
	if !errors.Is(err, ErrLockHeld) || second != nil {
		t.Fatalf("expected second named lock nil, got non-nil=%v err=%v", second != nil, err)
	}
	unlock()
}
