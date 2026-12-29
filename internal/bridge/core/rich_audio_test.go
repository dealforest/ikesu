package core

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

func TestDiscoverRichContentFindsAudio(t *testing.T) {
	body := "音声: /tmp/demo/voice.m4a\n" +
		"録音 `/tmp/demo/take 2.wav` と \"/tmp/demo/a.MP3\"\n" +
		"ほか /tmp/demo/b.flac と /tmp/demo/c.aiff、/tmp/demo/d.aif /tmp/demo/e.aac /tmp/demo/f.caf\n" +
		"動画: /tmp/demo/clip.mp4\nhttps://example.com/podcast.mp3"
	rc := DiscoverRichContent("確認", body, nil)
	want := []string{
		"/tmp/demo/voice.m4a", "/tmp/demo/take 2.wav", "/tmp/demo/a.MP3",
		"/tmp/demo/b.flac",
	}
	if len(rc.Audios) != RichMaxImages {
		t.Fatalf("audios = %v, want the first %d", rc.Audios, RichMaxImages)
	}
	for i, w := range want {
		if rc.Audios[i] != w {
			t.Fatalf("audios[%d] = %q, want %q (all %v)", i, rc.Audios[i], w, rc.Audios)
		}
	}
	if len(rc.Videos) != 1 || rc.Videos[0] != "/tmp/demo/clip.mp4" {
		t.Fatalf("videos = %v", rc.Videos)
	}
	for _, v := range append(append([]string{}, rc.Images...), rc.Videos...) {
		if IsAudioPath(v) {
			t.Fatalf("audio %q sorted as image or video", v)
		}
	}
	if !IsAudioPath("https://example.com/podcast.mp3?x=1") || IsAudioPath("/tmp/a.mp4") || IsAudioPath("/tmp/a.ogg") {
		t.Fatal("IsAudioPath: wrong classification")
	}
}

// All media paths stay in the body shown by the panel, and the spec lists
// them as media sources for the right-hand tabs.
func TestBuildDialogSpecKeepsAudioLineInBody(t *testing.T) {
	body := "聞いてください。\n音声: /tmp/demo/voice.m4a\n動画: /tmp/demo/clip.mp4"
	dec := api.Decision{DecisionID: "d1", Kind: "agent_prompt", Title: "確認", Body: &body}
	spec := BuildDialogSpec(dec, Machine{ID: "local"}, 0, DefaultLaterDuration, time.Now())
	if spec.Body != body {
		t.Fatalf("Body = %q, want %q", spec.Body, body)
	}
	foundAudio, foundVideo := false, false
	for _, s := range spec.MediaSources {
		if s == "/tmp/demo/voice.m4a" {
			foundAudio = true
		}
		if s == "/tmp/demo/clip.mp4" {
			foundVideo = true
		}
	}
	if !foundAudio || !foundVideo {
		t.Fatalf("MediaSources = %v", spec.MediaSources)
	}
}

func TestRichServicePublishesLocalAudioCopy(t *testing.T) {
	dir := t.TempDir()
	audio := filepath.Join(dir, "voice memo.m4a")
	content := []byte("not really aac, only bytes to copy")
	if err := os.WriteFile(audio, content, 0o600); err != nil {
		t.Fatal(err)
	}
	missing := filepath.Join(dir, "gone.wav")
	rs := NewRichService("test", "", filepath.Join(dir, "state"), nil)
	var mu sync.Mutex
	var events []map[string]any
	rs.Load(context.Background(), DialogSpec{Title: "確認", Body: "音声: " + audio + "\n" + missing}, "local", func(msg map[string]any) {
		mu.Lock()
		events = append(events, msg)
		mu.Unlock()
	})
	mu.Lock()
	defer mu.Unlock()
	var ok, failed map[string]any
	for _, ev := range events {
		switch {
		case ev["status"] == "rich_audio" && ev["source"] == audio:
			ok = ev
		case ev["status"] == "rich_error" && ev["source"] == missing:
			failed = ev
		case ev["status"] == "rich_card":
			t.Fatalf("an audio file became a link card: %v", ev)
		}
	}
	if ok == nil {
		t.Fatalf("no rich_audio event in %v", events)
	}
	cached, _ := ok["path"].(string)
	if cached == "" || cached == audio || filepath.Ext(cached) != ".m4a" {
		t.Fatalf("expected a private .m4a copy, got %q", cached)
	}
	if got, err := os.ReadFile(cached); err != nil || string(got) != string(content) {
		t.Fatalf("cached copy = %q, %v", got, err)
	}
	if msg, _ := failed["message"].(string); !strings.HasPrefix(msg, "音声を表示できません") {
		t.Fatalf("missing audio should be a rich_error: %v", events)
	}
}
