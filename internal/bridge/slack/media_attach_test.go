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
