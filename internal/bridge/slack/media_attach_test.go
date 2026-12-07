package slack

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
)

func TestLocalMediaPathsAndAttachableMedia(t *testing.T) {
	if got := LocalPagePaths("【確認する項目】\n1. 流れ\n\nHTML: /Users/u/out put/確認 資料.html"); !reflect.DeepEqual(got, []string{"/Users/u/out put/確認 資料.html"}) {
		t.Fatalf("labelled with spaces: got %v", got)
	}
	if got := LocalPagePaths("参照：/Users/x/a.html、/Users/x/b.htm と https://example.test/c.html"); !reflect.DeepEqual(got, []string{"/Users/x/a.html", "/Users/x/b.htm"}) {
		t.Fatalf("in sentence: got %v", got)
	}
	if got := LocalPagePaths("/a/1.html\n/a/1.html\n/a/2.html\n/a/3.html\n/a/4.html\n/a/5.html"); !reflect.DeepEqual(got, []string{"/a/1.html", "/a/2.html", "/a/3.html", "/a/4.html"}) {
		t.Fatalf("limit 4: got %v", got)
	}
	if got := LocalPagePaths("動画: /Users/x/a.mp4\n秘密 /Users/x/***.html"); len(got) != 0 {
		t.Fatalf("masked/video excluded from pages: got %v", got)
	}
	if got := LocalMediaPaths("動画: /Users/x/r36 out/全編.mp4\nHTML: /Users/x/a.html\n画像: /Users/x/a.png\nhttps://example.test/b.mp4 と /Users/x/c.MOV、/Users/x/d.webm と /Users/x/e.m4v"); !reflect.DeepEqual(got, []string{"/Users/x/r36 out/全編.mp4", "/Users/x/a.html", "/Users/x/c.MOV", "/Users/x/d.webm"}) {
		t.Fatalf("mixed media: got %v", got)
	}

	root := t.TempDir()
	page := filepath.Join(root, "確認 資料.html")
	if err := os.WriteFile(page, []byte("<!doctype html><title>x</title>"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "empty.html"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(page, filepath.Join(root, "link.html")); err != nil {
		t.Fatal(err)
	}
	body := "HTML: " + page + "\nHTML: " + filepath.Join(root, "empty.html") + "\nHTML: " + filepath.Join(root, "link.html") + "\nHTML: " + filepath.Join(root, "missing.html")
	if got := AttachablePages(body); !reflect.DeepEqual(got, []string{page}) {
		t.Fatalf("attachable pages: got %v, want [%s]", got, page)
	}

	video := filepath.Join(root, "短い 映像.mp4")
	if err := os.WriteFile(video, make([]byte, 21*1024*1024), 0o600); err != nil {
		t.Fatal(err)
	}
	bigHTML := filepath.Join(root, "big.html")
	if err := os.WriteFile(bigHTML, make([]byte, 21*1024*1024), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := AttachableMedia("動画: " + video + "\nHTML: " + bigHTML + "\nHTML: " + page); !reflect.DeepEqual(got, []string{video, page}) {
		t.Fatalf("attachable media limits: got %v", got)
	}
}

func TestUploadFileToThreadSendsThreadTS(t *testing.T) {
	var completed []map[string]any
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/files.getUploadURLExternal":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":         true,
				"upload_url": srv.URL + "/upload-bin",
				"file_id":    "F123",
			})
		case "/upload-bin":
			w.WriteHeader(http.StatusOK)
		case "/files.completeUploadExternal":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			completed = append(completed, body)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":    true,
				"files": []map[string]any{{"id": "F123"}},
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	page := filepath.Join(t.TempDir(), "test.html")
	if err := os.WriteFile(page, []byte("<!doctype html>"), 0o600); err != nil {
		t.Fatal(err)
	}

	client := &Client{Token: "xoxb-fake", Channel: "CFAKE", APIBase: srv.URL}
	res, err := client.UploadFileToThread(context.Background(), page, "", "", "111.222")
	if err != nil {
		t.Fatalf("UploadFileToThread: %v", err)
	}
	if res.MessageTS != "" || len(completed) != 1 || completed[0]["thread_ts"] != "111.222" {
		t.Fatalf("unexpected thread upload: res=%+v completed=%v", res, completed)
	}
	if _, err := client.UploadFile(context.Background(), page, "", ""); err != nil {
		t.Fatalf("UploadFile: %v", err)
	}
	if _, hasThread := completed[1]["thread_ts"]; hasThread {
		t.Fatalf("UploadFile without thread should not set thread_ts: %v", completed[1])
	}
}

func TestLoadConfigAttachLocalMediaDefaultsOffAndOptIn(t *testing.T) {
	home := t.TempDir()
	cfgPath := filepath.Join(home, "config.json")

	// Default (no file, no env) -> false.
	cfg, err := LoadConfig("0.4.244", func(k string) string {
		if k == "HOME" {
			return home
		}
		if k == "SLACK_DECISIONS_CONFIG" {
			return cfgPath
		}
		return ""
	})
	if err != nil {
		t.Fatalf("LoadConfig default: %v", err)
	}
	if cfg.AttachLocalMedia {
		t.Fatal("AttachLocalMedia must default to false")
	}

	// Disk config true -> true, env 0 overrides -> false.
	if err := os.WriteFile(cfgPath, []byte(`{"attach_local_media": true}`), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err = LoadConfig("0.4.244", func(k string) string {
		if k == "HOME" {
			return home
		}
		if k == "SLACK_DECISIONS_CONFIG" {
			return cfgPath
		}
		return ""
	})
	if err != nil {
		t.Fatalf("LoadConfig disk true: %v", err)
	}
	if !cfg.AttachLocalMedia {
		t.Fatal("AttachLocalMedia should be true from config.json")
	}

	cfg, err = LoadConfig("0.4.244", func(k string) string {
		switch k {
		case "HOME":
			return home
		case "SLACK_DECISIONS_CONFIG":
			return cfgPath
		case "SLACK_DECISIONS_ATTACH_LOCAL_MEDIA":
			return "0"
		default:
			return ""
		}
	})
	if err != nil {
		t.Fatalf("LoadConfig env override: %v", err)
	}
	if cfg.AttachLocalMedia {
		t.Fatal("SLACK_DECISIONS_ATTACH_LOCAL_MEDIA=0 should override config.json")
	}
}

func TestDaemonAttachLocalMediaOptInAndDefaultOff(t *testing.T) {
	dir := t.TempDir()
	page := filepath.Join(dir, "preview.html")
	if err := os.WriteFile(page, []byte("<!doctype html><p>hi</p>"), 0o600); err != nil {
		t.Fatal(err)
	}
	body := "確認\nHTML: " + page

	// 1. Default off: no upload.
	msOff := newMockSlack("C1")
	dOff := NewDaemon(DaemonOptions{
		Config:    Config{StateDir: filepath.Join(dir, "s1"), Enabled: true, AttachLocalMedia: false},
		Slack:     msOff,
		BotUserID: "U_BOT",
	})
	eOff := &slackEntry{
		Key:       "local d1",
		MachineID: "local",
		Machine:   core.Machine{ID: "local"},
		Decision:  api.Decision{DecisionID: "d1", Title: "確認", Body: &body, Status: "pending"},
	}
	dOff.entries[eOff.Key] = eOff
	dOff.postUnseenDecision(eOff)
	time.Sleep(30 * time.Millisecond)
	msOff.mu.Lock()
	if len(msOff.uploads) != 0 {
		msOff.mu.Unlock()
		t.Fatalf("default off uploaded files: %+v", msOff.uploads)
	}
	msOff.mu.Unlock()

	// 2. Opt-in on: uploads to thread and deletes file when post is deleted.
	msOn := newMockSlack("C1")
	dOn := NewDaemon(DaemonOptions{
		Config:    Config{StateDir: filepath.Join(dir, "s2"), Enabled: true, AttachLocalMedia: true},
		Slack:     msOn,
		BotUserID: "U_BOT",
	})
	eOn := &slackEntry{
		Key:       "local d2",
		MachineID: "local",
		Machine:   core.Machine{ID: "local"},
		Decision:  api.Decision{DecisionID: "d2", Title: "確認", Body: &body, Status: "pending"},
	}
	dOn.entries[eOn.Key] = eOn
	dOn.postUnseenDecision(eOn)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		msOn.mu.Lock()
		n := len(msOn.uploads)
		msOn.mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	msOn.mu.Lock()
	if len(msOn.uploads) != 1 || msOn.uploads[0].FilePath != page || msOn.uploads[0].ThreadTS == "" {
		msOn.mu.Unlock()
		t.Fatalf("expected 1 thread upload of %q, got %+v", page, msOn.uploads)
	}
	postTS := msOn.uploads[0].ThreadTS
	msOn.mu.Unlock()

	dOn.deletePostByTS(postRef{Channel: "C1", TS: postTS}, func() bool { return true }, nil)
	msOn.mu.Lock()
	if len(msOn.deletedFiles) != 1 || msOn.deletedFiles[0] != "F001" {
		msOn.mu.Unlock()
		t.Fatalf("expected F001 deleted on post cleanup, got %v", msOn.deletedFiles)
	}
	msOn.mu.Unlock()
}

func TestOutboxTrayReactionUploadsOnDemandAndCleansUp(t *testing.T) {
	dir := t.TempDir()
	page := filepath.Join(dir, "report.html")
	if err := os.WriteFile(page, []byte("<!doctype html><p>report</p>"), 0o600); err != nil {
		t.Fatal(err)
	}
	body := "確認\nHTML: " + page

	ms := newMockSlack("C1")
	d := NewDaemon(DaemonOptions{
		Config:    Config{StateDir: filepath.Join(dir, "state"), Enabled: true, AttachLocalMedia: false},
		Slack:     ms,
		BotUserID: "U_BOT",
	})
	e := &slackEntry{
		Key:           "local d-outbox",
		MachineID:     "local",
		Machine:       core.Machine{ID: "local"},
		Decision:      api.Decision{DecisionID: "d-outbox", Title: "確認", Body: &body, Status: "pending", Options: []api.DecisionOption{{ID: "1", Label: "OK"}}},
		SeenReactions: map[string]bool{},
		SeenEvents:    map[string]bool{},
		AnswerReady:   true,
	}
	d.entries[e.Key] = e
	d.postUnseenDecision(e)

	// Initial post should carry :one: and :outbox_tray:, with zero uploads yet.
	ms.mu.Lock()
	if len(ms.order) != 1 {
		ms.mu.Unlock()
		t.Fatalf("expected 1 post, got %d", len(ms.order))
	}
	postTS := ms.order[0]
	post := ms.posts[postTS]
	hasOutbox := false
	for _, r := range post.Reactions {
		if r.Name == AttachLocalMediaEmoji {
			hasOutbox = true
		}
	}
	if !hasOutbox {
		ms.mu.Unlock()
		t.Fatalf("expected %s reaction on initial post, got %+v", AttachLocalMediaEmoji, post.Reactions)
	}
	if len(ms.uploads) != 0 {
		ms.mu.Unlock()
		t.Fatalf("expected 0 automatic uploads, got %+v", ms.uploads)
	}
	// Simulate human clicking :outbox_tray: discovered via polling.
	for i := range post.Reactions {
		if post.Reactions[i].Name == AttachLocalMediaEmoji {
			post.Reactions[i].Users = append(post.Reactions[i].Users, "U_HUMAN")
		}
	}
	ms.mu.Unlock()

	d.pollEntryReactions(e, nil)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ms.mu.Lock()
		n := len(ms.uploads)
		ms.mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	// Second reaction via direct handleReaction must not duplicate the upload.
	d.handleReaction(e, AttachLocalMediaEmoji, "U_HUMAN", 0)
	time.Sleep(30 * time.Millisecond)

	ms.mu.Lock()
	if len(ms.uploads) != 1 || ms.uploads[0].FilePath != page || ms.uploads[0].ThreadTS != postTS {
		ms.mu.Unlock()
		t.Fatalf("expected exactly 1 on-demand upload, got %+v", ms.uploads)
	}
	ms.mu.Unlock()

	// Must not have staged an answer.
	d.mu.Lock()
	if e.AnswerPending || e.ReactionDraft != nil {
		d.mu.Unlock()
		t.Fatalf("outbox reaction must not trigger an answer")
	}
	d.mu.Unlock()

	// Deleting the post must delete the on-demand uploaded file too.
	d.deletePostByTS(postRef{Channel: "C1", TS: postTS}, func() bool { return true }, nil)
	ms.mu.Lock()
	if len(ms.deletedFiles) != 1 || ms.deletedFiles[0] != "F001" {
		ms.mu.Unlock()
		t.Fatalf("expected F001 deleted on cleanup, got %v", ms.deletedFiles)
	}
	ms.mu.Unlock()
}

func TestExplicitDecisionAttachmentsUploadWithoutGlobalOptIn(t *testing.T) {
	dir := t.TempDir()
	allowed := filepath.Join(dir, "explicit.html")
	unlisted := filepath.Join(dir, "body-only.html")
	link := filepath.Join(dir, "link.html")
	for _, f := range []string{allowed, unlisted} {
		if err := os.WriteFile(f, []byte("<!doctype html><p>ok</p>"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(allowed, link); err != nil {
		t.Fatal(err)
	}
	body := "確認\nHTML: " + unlisted

	ms := newMockSlack("C1")
	d := NewDaemon(DaemonOptions{
		Config:    Config{StateDir: filepath.Join(dir, "state"), Enabled: true, AttachLocalMedia: false},
		Slack:     ms,
		BotUserID: "U_BOT",
	})
	e := &slackEntry{
		Key:       "local d-explicit",
		MachineID: "local",
		Machine:   core.Machine{ID: "local"},
		Decision: api.Decision{
			DecisionID:  "d-explicit",
			Title:       "確認",
			Body:        &body,
			Attachments: []string{allowed, link},
			Status:      "pending",
			Options:     []api.DecisionOption{{ID: "1", Label: "OK"}},
		},
	}
	d.entries[e.Key] = e
	d.postUnseenDecision(e)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ms.mu.Lock()
		n := len(ms.uploads)
		ms.mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	time.Sleep(30 * time.Millisecond)

	ms.mu.Lock()
	defer ms.mu.Unlock()
	if len(ms.uploads) != 1 || ms.uploads[0].FilePath != allowed {
		t.Fatalf("expected only whitelisted regular file %q uploaded, got %+v", allowed, ms.uploads)
	}
}

func TestControlSocketDelegatesNotifyAndDeliverWithoutCallerCredentials(t *testing.T) {
	var postedTexts []string
	var completedUploads int
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/chat.postMessage":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			if txt, _ := body["text"].(string); txt != "" {
				postedTexts = append(postedTexts, txt)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "ts": "1700000001.000100"})
		case "/files.getUploadURLExternal":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":         true,
				"upload_url": srv.URL + "/upload-bin",
				"file_id":    "F999",
			})
		case "/upload-bin":
			w.WriteHeader(http.StatusOK)
		case "/files.completeUploadExternal":
			completedUploads++
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":    true,
				"files": []map[string]any{{"id": "F999"}},
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	stateDir, err := os.MkdirTemp("/tmp", "ikesu-slack-ipc-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(stateDir)
	client := NewClient("xoxb-daemon-only", "", "C_DAEMON", srv.URL)
	daemonCfg := Config{StateDir: stateDir, Enabled: true, SaberaSocket: filepath.Join(stateDir, "no-sabera.sock")}

	stop, err := StartControlServer(context.Background(), stateDir, client, daemonCfg, nil)
	if err != nil {
		t.Fatalf("StartControlServer: %v", err)
	}
	defer stop()

	// Caller has NO credentials at all (no token, no keychain, no pass, no env files).
	callerCfg := Config{
		StateDir:   stateDir,
		Enabled:    true,
		NoKeychain: true,
		NoPass:     true,
	}
	emptyEnv := func(string) string { return "" }

	notifyRes, err := NotifyMessage(context.Background(), callerCfg, emptyEnv, "進捗: テスト通過しました")
	if err != nil {
		t.Fatalf("NotifyMessage via control.sock: %v", err)
	}
	if !notifyRes.OK || !notifyRes.ViaDaemon || notifyRes.Channel != "C_DAEMON" {
		t.Fatalf("unexpected notifyRes: %+v", notifyRes)
	}

	artifact := filepath.Join(stateDir, "report.html")
	if err := os.WriteFile(artifact, []byte("<!doctype html>ok"), 0o600); err != nil {
		t.Fatal(err)
	}
	uploadRes, err := DeliverFile(context.Background(), callerCfg, emptyEnv, artifact, "Report", "")
	if err != nil {
		t.Fatalf("DeliverFile via control.sock: %v", err)
	}
	if !uploadRes.OK || uploadRes.FileID != "F999" || completedUploads != 1 {
		t.Fatalf("unexpected uploadRes: %+v completed=%d", uploadRes, completedUploads)
	}
	if len(postedTexts) != 1 || postedTexts[0] != "進捗: テスト通過しました" {
		t.Fatalf("postedTexts = %v", postedTexts)
	}
}
