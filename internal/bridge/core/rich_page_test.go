package core

import (
	"context"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

func TestDisplayBodyAndHTMLPageDiscovery(t *testing.T) {
	body := "確認をお願いします。\n\nHTML: /tmp/demo/確認 資料.html\n動画: /tmp/demo/demo.mp4\n文中の /tmp/demo/inline.png と https://example.com/a.mp4 は残る。"
	rc := DiscoverRichContent("確認", body, nil)
	if len(rc.Pages) != 1 || rc.Pages[0] != "/tmp/demo/確認 資料.html" {
		t.Fatalf("pages = %v", rc.Pages)
	}
	if len(rc.Videos) != 2 || rc.Videos[0] != "/tmp/demo/demo.mp4" || rc.Videos[1] != "https://example.com/a.mp4" {
		t.Fatalf("videos = %v", rc.Videos)
	}

	shown := DisplayBody(body, append(append([]string(nil), rc.Images...), append(rc.Videos, rc.Pages...)...))
	want := "確認をお願いします。\n\n文中の /tmp/demo/inline.png と https://example.com/a.mp4 は残る。"
	if shown != want {
		t.Fatalf("DisplayBody:\ngot:  %q\nwant: %q", shown, want)
	}

	// BuildDialogSpec populates display_body for normal prompts, but leaves command_guard untouched.
	dec := api.Decision{DecisionID: "d1", Kind: "agent_prompt", Title: "確認", Body: &body}
	spec := BuildDialogSpec(dec, Machine{ID: "local"}, 0, DefaultLaterDuration, time.Now())
	if spec.DisplayBody != want {
		t.Fatalf("spec.DisplayBody = %q, want %q", spec.DisplayBody, want)
	}
	guardDec := api.Decision{DecisionID: "d2", Kind: "command_guard", Title: "承認", Body: &body}
	guardSpec := BuildDialogSpec(guardDec, Machine{ID: "local"}, 0, DefaultLaterDuration, time.Now())
	if guardSpec.DisplayBody != "" {
		t.Fatalf("command_guard should not omit body lines, got %q", guardSpec.DisplayBody)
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
