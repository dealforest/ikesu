package session

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestClaudeQuestionRecordsQuestionAndAnswerTimes(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "projects", "project")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	id := "12345678-1234-1234-1234-123456789abc"
	rows := `{"timestamp":"2026-11-06T14:33:01Z","sessionId":"` + id + `","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","id":"q","input":{"questions":[{"question":"質問","options":[{"label":"はい"}]}]}}]}}` + "\n" +
		`{"timestamp":"2026-11-06T14:34:01Z","sessionId":"` + id + `","message":{"content":[{"type":"tool_result","tool_use_id":"q"}]}}` + "\n"
	if err := os.WriteFile(filepath.Join(dir, id+".jsonl"), []byte(rows), 0600); err != nil {
		t.Fatal(err)
	}
	got, ok := new(ClaudeQuestionCache).ReadAll(root, id)
	start, _ := time.Parse(time.RFC3339, "2026-11-06T14:33:01Z")
	end, _ := time.Parse(time.RFC3339, "2026-11-06T14:34:01Z")
	if !ok || len(got) != 1 || !got[0].Answered || !got[0].StartedAt.Equal(start) || !got[0].AnsweredAt.Equal(end) {
		t.Fatalf("question times: %+v %v", got, ok)
	}
}

func TestPendingClaudeQuestions(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "projects", "project")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	const id = "12345678-1234-1234-1234-123456789abc"
	path := filepath.Join(dir, id+".jsonl")
	content := `{"sessionId":"` + id + `","message":{"content":[{"type":"tool_use","id":"old","name":"AskUserQuestion","input":{"questions":[{"question":"old","options":[{"label":"old"}]}]}}]}}
{"sessionId":"` + id + `","message":{"content":[{"type":"tool_result","tool_use_id":"old"},{"type":"tool_use","id":"new","name":"AskUserQuestion","input":{"questions":[{"header":"one","question":"long question","options":[{"label":"yes","description":"full description"}]},{"header":"two","question":"second","multiSelect":true,"options":[{"label":"other","description":"detail"}]}]}}]}}
{"sessionId":`
	if err := os.WriteFile(path, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
	got, ok := PendingClaudeQuestions(root, id)
	if !ok || len(got) != 2 || got[0].ToolID != "new" || got[0].Question != "long question" || got[0].Options[0].Description != "full description" || got[1].Index != 1 || !got[1].Multi {
		t.Fatalf("questions=%+v ok=%v", got, ok)
	}
	var cache ClaudeQuestionCache
	if got, ok := cache.Read(root, id); !ok || len(got) != 2 {
		t.Fatal("initial cached read", got, ok)
	}
	all, ok := cache.ReadAll(root, id)
	if !ok || len(all) != 3 {
		t.Fatal("all calls missing", all, ok)
	}
	for _, q := range all {
		if q.ToolID == "old" && !q.Answered || q.ToolID == "new" && q.Answered {
			t.Fatal("tool_result did not mark the correct call", q)
		}
	}
	resolved := strings.TrimSuffix(content, `{"sessionId":`) + `{"sessionId":"` + id + `","message":{"content":[{"type":"tool_result","tool_use_id":"new"}]}}` + "\n"
	if err := os.WriteFile(path, []byte(resolved), 0600); err != nil {
		t.Fatal(err)
	}
	if got, ok := cache.Read(root, id); !ok || len(got) != 0 {
		t.Fatal("resolved tool appeared", got, ok)
	}
	other := filepath.Join(root, "projects", "other")
	if err := os.MkdirAll(other, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(other, id+".jsonl"), []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
	if _, ok := PendingClaudeQuestions(root, id); ok {
		t.Fatal("ambiguous session files accepted")
	}
	if _, ok := PendingClaudeQuestions(root, "missing"); ok {
		t.Fatal("missing session accepted")
	}
}

func TestClaudeQuestionsDoNotMixSessionsInSameDirectory(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "projects", "same-cwd")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	ids := []string{"11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"}
	for _, id := range ids {
		line := `{"sessionId":"` + id + `","cwd":"/same","message":{"content":[{"type":"tool_use","id":"tool-` + id + `","name":"AskUserQuestion","input":{"questions":[{"question":"question-` + id + `","options":[{"label":"yes"}]}]}}]}}` + "\n"
		if err := os.WriteFile(filepath.Join(dir, id+".jsonl"), []byte(line), 0600); err != nil {
			t.Fatal(err)
		}
	}
	for _, id := range ids {
		got, ok := PendingClaudeQuestions(root, id)
		if !ok || len(got) != 1 || got[0].SessionID != id || got[0].ToolID != "tool-"+id || got[0].Question != "question-"+id {
			t.Fatalf("%s: %+v ok=%v", id, got, ok)
		}
	}
}

func TestClaudeQuestionArrivingAfterInitialRead(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "projects", "project")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	id := "33333333-3333-3333-3333-333333333333"
	path := filepath.Join(dir, id+".jsonl")
	if err := os.WriteFile(path, []byte(`{"sessionId":"`+id+`","message":{"content":"start"}}`+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	var cache ClaudeQuestionCache
	if got, ok := cache.Read(root, id); !ok || len(got) != 0 {
		t.Fatal(got, ok)
	}
	f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		t.Fatal(err)
	}
	_, err = f.WriteString(`{"sessionId":"` + id + `","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","id":"late","input":{"questions":[{"question":"全文","options":[{"label":"はい","description":"長い説明"}]}]}}]}}` + "\n")
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	got, ok := cache.Read(root, id)
	if !ok || len(got) != 1 || got[0].ToolID != "late" || got[0].Options[0].Description != "長い説明" {
		t.Fatal(got, ok)
	}
}

func TestClaudeQuestionCacheReadsOnlyAppendedBytes(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "projects", "project")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	const id = "44444444-4444-4444-4444-444444444444"
	path := filepath.Join(dir, id+".jsonl")
	line := `{"sessionId":"` + id + `","message":{"content":"` + strings.Repeat("x", 200) + `"}}` + "\n"
	if err := os.WriteFile(path, []byte(strings.Repeat(line, 100)), 0600); err != nil {
		t.Fatal(err)
	}
	var cache ClaudeQuestionCache
	if _, ok := cache.ReadAll(root, id); !ok {
		t.Fatal("initial scan failed")
	}
	f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	added := `{"sessionId":"` + id + `","message":{"content":"new"}}` + "\n"
	if _, err = f.WriteString(added); err != nil {
		t.Fatal(err)
	}
	if err = f.Close(); err != nil {
		t.Fatal(err)
	}
	if _, ok := cache.ReadAll(root, id); !ok {
		t.Fatal("appended scan failed")
	}
	t.Logf("read %d bytes for %d appended bytes", cache.bytesRead, len(added))
	if cache.bytesRead > 8192+int64(len(added)) {
		t.Fatalf("read %d bytes for %d appended bytes", cache.bytesRead, len(added))
	}
}

func TestClaudeQuestionCacheRechecksRewrittenAndReplacedFiles(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "projects", "project")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	const id = "55555555-5555-5555-5555-555555555555"
	path := filepath.Join(dir, id+".jsonl")
	row := func(question string) string {
		return `{"sessionId":"` + id + `","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","id":"q","input":{"questions":[{"question":"` + question + `"}]}}]}}` + "\n"
	}
	write := func(s string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(s), 0600); err != nil {
			t.Fatal(err)
		}
	}
	check := func(cache *ClaudeQuestionCache, want string) {
		t.Helper()
		qs, ok := cache.Read(root, id)
		if !ok || len(qs) != 1 || qs[0].Question != want {
			t.Fatalf("want %q: questions=%+v ok=%v", want, qs, ok)
		}
	}
	write(row("original"))
	var cache ClaudeQuestionCache
	check(&cache, "original")
	write(row("rewritten") + `{"sessionId":"` + id + `"}` + "\n")
	check(&cache, "rewritten") // Rewrite inside the remembered tail, then grow.
	write(row("short"))
	check(&cache, "short") // Truncation forces a full scan.
	replacement := path + ".new"
	if err := os.WriteFile(replacement, []byte(row("replacement")), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(replacement, path); err != nil {
		t.Fatal(err)
	}
	check(&cache, "replacement") // A new inode forces a full scan.
	write(row("first") + strings.Repeat(`{"message":{"content":"padding"}}`+"\n", 300))
	check(&cache, "first")
	write(row("other") + strings.Repeat(`{"message":{"content":"padding"}}`+"\n", 300))
	if err := os.Chtimes(path, cache.modified, cache.modified); err != nil {
		t.Fatal(err)
	}
	check(&cache, "first")
	cache.fullAt = time.Now().Add(-transcriptFullReadInterval)
	check(&cache, "other") // The periodic full scan catches changes outside the tail.
}

// 2回目以降の読み込みは、見つけたファイルを使い回し、projects の下を毎回たどらない。
func TestClaudeQuestionCacheSkipsProjectWalkBetweenFullReads(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "projects", "project")
	blocked := filepath.Join(root, "projects", "blocked")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(blocked, 0700); err != nil {
		t.Fatal(err)
	}
	const id = "12345678-1234-1234-1234-123456789abd"
	row := `{"sessionId":"` + id + `","message":{"content":[{"type":"tool_use","id":"q","name":"AskUserQuestion","input":{"questions":[{"question":"q","options":[{"label":"a"}]}]}}]}}` + "\n"
	if err := os.WriteFile(filepath.Join(dir, id+".jsonl"), []byte(row), 0600); err != nil {
		t.Fatal(err)
	}
	var cache ClaudeQuestionCache
	if got, ok := cache.ReadAll(root, id); !ok || len(got) != 1 {
		t.Fatal("first read", got, ok)
	}
	// An unreadable sibling makes a directory walk fail; the cached path must not walk.
	if err := os.Chmod(blocked, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(blocked, 0700) })
	if got, ok := cache.ReadAll(root, id); !ok || len(got) != 1 {
		t.Fatal("cached read walked the projects tree", got, ok)
	}
	if _, ok := new(ClaudeQuestionCache).ReadAll(root, id); ok {
		t.Fatal("a fresh cache must walk (and fail on the unreadable directory)")
	}
}

// One AskUserQuestion call whose questions arrived as a string must not make
// the whole transcript unreadable; later questions are still found
// (2026-12-15: one such row made every read fail for 7.7s on a 456MB file).
func TestClaudeQuestionSkipsMalformedCall(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "projects", "project")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	id := "12345678-1234-1234-1234-123456789abd"
	rows := `{"timestamp":"2026-12-15T02:00:00Z","sessionId":"` + id + `","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","id":"bad","input":{"questions":"[{\"question\":\"broken\"}]"}}]}}` + "\n" +
		`{"timestamp":"2026-12-15T02:00:01Z","sessionId":"` + id + `","message":{"content":[{"type":"tool_result","tool_use_id":"bad"}]}}` + "\n" +
		`{"timestamp":"2026-12-15T02:18:34Z","sessionId":"` + id + `","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","id":"q","input":{"questions":[{"header":"接続","question":"拡張をつなげる？","options":[{"label":"つないだ"}]}]}}]}}` + "\n"
	if err := os.WriteFile(filepath.Join(dir, id+".jsonl"), []byte(rows), 0o600); err != nil {
		t.Fatal(err)
	}
	got, ok := new(ClaudeQuestionCache).ReadAll(root, id)
	if !ok || len(got) != 1 || got[0].Question != "拡張をつなげる？" || got[0].Answered {
		t.Fatalf("questions after a malformed call: %+v %v", got, ok)
	}
}

// The app loop asks this before it uses what was read elsewhere.
func TestClaudeTranscriptVersionNoticesChanges(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "projects", "project")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	const id = "66666666-6666-6666-6666-666666666666"
	path := filepath.Join(dir, id+".jsonl")
	row := `{"sessionId":"` + id + `"}` + "\n"
	if err := os.WriteFile(path, []byte(row), 0o600); err != nil {
		t.Fatal(err)
	}
	var cache ClaudeQuestionCache
	if cache.Version().Current() {
		t.Fatal("nothing was read yet")
	}
	read := func() ClaudeTranscriptVersion {
		t.Helper()
		if _, ok := cache.ReadAll(root, id); !ok {
			t.Fatal("unreadable")
		}
		v := cache.Version()
		if !v.Current() {
			t.Fatal("changed by reading")
		}
		return v
	}
	for name, change := range map[string]func() error{
		"grown":   func() error { return os.WriteFile(path, []byte(row+row), 0o600) },
		"touched": func() error { return os.Chtimes(path, time.Time{}, time.Now().Add(time.Hour)) },
		"replaced": func() error {
			info, err := os.Stat(path)
			if err != nil {
				return err
			}
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			if err := os.WriteFile(path+".new", data, 0o600); err != nil {
				return err
			}
			if err := os.Chtimes(path+".new", info.ModTime(), info.ModTime()); err != nil {
				return err
			}
			return os.Rename(path+".new", path)
		},
	} {
		if err := os.WriteFile(path, []byte(row), 0o600); err != nil {
			t.Fatal(err)
		}
		v := read()
		if err := change(); err != nil {
			t.Fatal(err)
		}
		if v.Current() {
			t.Errorf("%s: still current", name)
		}
	}
	v := read()
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if v.Current() {
		t.Error("removed: still current")
	}
}

func TestClaudeFullReadsOfAHugeTranscriptAreRarer(t *testing.T) {
	for _, c := range []struct {
		took, ago time.Duration
		due       bool
	}{
		{10 * time.Millisecond, 59 * time.Second, false},
		{10 * time.Millisecond, 61 * time.Second, true},
		{3 * time.Second, 299 * time.Second, false},
		{3 * time.Second, 301 * time.Second, true},
		{time.Minute, 11 * time.Minute, true},
	} {
		cache := ClaudeQuestionCache{fullTook: c.took, fullAt: time.Now().Add(-c.ago)}
		if got := cache.fullReadDue(); got != c.due {
			t.Errorf("took %v, %v ago: due=%v", c.took, c.ago, got)
		}
	}
}

// A session recorded twice is ambiguous, however long a full read takes.
func TestClaudeSecondTranscriptIsFoundBetweenFullReads(t *testing.T) {
	root := t.TempDir()
	const id = "77777777-7777-7777-7777-777777777777"
	write := func(project string) {
		t.Helper()
		dir := filepath.Join(root, "projects", project)
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, id+".jsonl"), []byte(`{"sessionId":"`+id+`"}`+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write("one")
	var cache ClaudeQuestionCache
	if _, ok := cache.ReadAll(root, id); !ok {
		t.Fatal("unreadable")
	}
	write("two")
	cache.fullTook = 3 * time.Second
	cache.walkedAt = time.Now().Add(-transcriptFullReadInterval)
	if _, ok := cache.ReadAll(root, id); ok {
		t.Fatal("the second transcript went unnoticed")
	}
}
