package core

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

func TestBuildDialogSpecKeepsMediaPathsAndOmitsDisplayBody(t *testing.T) {
	body := strings.Join([]string{
		"確認をお願いします。",
		"",
		"動画ファイル（15.0秒）",
		"/Users/example/src/github.com/example/media-studio/2026-12-29_chibi_talk/out/x_post.mp4",
		"動画: /tmp/demo/demo.mp4",
		"画像: `/tmp/demo/shot.png`",
		`音声: "/tmp/demo/voice.m4a"`,
		"資料: [確認 資料](/tmp/demo/確認%20資料.html)",
		"文中の /tmp/demo/inline.png と https://example.com/a.mp4 も残る。",
	}, "\n")
	rc := DiscoverRichContent("確認", body, nil)
	if len(rc.Pages) != 1 || rc.Pages[0] != "/tmp/demo/確認 資料.html" {
		t.Fatalf("pages = %v", rc.Pages)
	}
	if len(rc.Videos) != 3 || rc.Videos[0] != "/Users/example/src/github.com/example/media-studio/2026-12-29_chibi_talk/out/x_post.mp4" || rc.Videos[1] != "/tmp/demo/demo.mp4" || rc.Videos[2] != "https://example.com/a.mp4" {
		t.Fatalf("videos = %v", rc.Videos)
	}
	if len(rc.Images) != 2 || rc.Images[0] != "/tmp/demo/shot.png" || rc.Images[1] != "/tmp/demo/inline.png" {
		t.Fatalf("images = %v", rc.Images)
	}
	if len(rc.Audios) != 1 || rc.Audios[0] != "/tmp/demo/voice.m4a" {
		t.Fatalf("audios = %v", rc.Audios)
	}

	// BuildDialogSpec keeps the full body and never emits display_body, so
	// both updated panels and older Ikesu.app (display_body ?? body) show paths.
	dec := api.Decision{DecisionID: "d1", Kind: "agent_prompt", Title: "確認", Body: &body}
	spec := BuildDialogSpec(dec, Machine{ID: "local"}, 0, DefaultLaterDuration, time.Now())
	if spec.Body != body {
		t.Fatalf("spec.Body changed:\ngot:  %q\nwant: %q", spec.Body, body)
	}
	raw, err := json.Marshal(spec)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), `"display_body"`) {
		t.Fatalf("DialogSpec JSON unexpectedly includes display_body: %s", raw)
	}
	guardDec := api.Decision{DecisionID: "d2", Kind: "command_guard", Title: "承認", Body: &body}
	guardSpec := BuildDialogSpec(guardDec, Machine{ID: "local"}, 0, DefaultLaterDuration, time.Now())
	if guardSpec.Body != body {
		t.Fatalf("command_guard body changed: %q", guardSpec.Body)
	}
}

func TestRichServicePublishesLocalHTMLPageCopy(t *testing.T) {
	dir := t.TempDir()
	page := filepath.Join(dir, "review.html")
	content := "<!doctype html><title>Review</title><p>hello</p>"
	if err := os.WriteFile(page, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}

	rs := NewRichService("test", "", filepath.Join(dir, "state"), nil)
	var mu sync.Mutex
	var events []map[string]any
	spec := DialogSpec{
		Title: "確認",
		Body:  "資料: " + page,
	}
	rs.Load(context.Background(), spec, "local", func(msg map[string]any) {
		mu.Lock()
		events = append(events, msg)
		mu.Unlock()
	})

	mu.Lock()
	defer mu.Unlock()
	var found map[string]any
	for _, ev := range events {
		if ev["status"] == "rich_page" {
			found = ev
			break
		}
	}
	if found == nil {
		t.Fatalf("no rich_page event in %v", events)
	}
	if found["source"] != page {
		t.Fatalf("source = %v, want %q", found["source"], page)
	}
	cachedPath, _ := found["path"].(string)
	if cachedPath == "" || cachedPath == page {
		t.Fatalf("expected private copy path, got %q", cachedPath)
	}
	got, err := os.ReadFile(cachedPath)
	if err != nil {
		t.Fatalf("read cached page: %v", err)
	}
	if string(got) != content {
		t.Fatalf("cached content = %q, want %q", got, content)
	}
}
