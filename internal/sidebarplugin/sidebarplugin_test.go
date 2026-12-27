package sidebarplugin

import (
	"context"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func TestParseName(t *testing.T) {
	for file, want := range map[string]time.Duration{"tenki.1h.sh": time.Hour, "fx.10m.py": 10 * time.Minute, "fast.1s.sh": MinInterval, "daily.2d": 48 * time.Hour} {
		if _, got, ok := ParseName(file); !ok || got != want {
			t.Errorf("%s = %v %v", file, got, ok)
		}
	}
	for _, file := range []string{"tenki.sh", ".hidden.1h.sh", "x.0m.sh", "README.md"} {
		if _, _, ok := ParseName(file); ok {
			t.Errorf("%s parsed", file)
		}
	}
	if name, _, _ := ParseName("tenki.1h.sh"); name != "tenki" {
		t.Errorf("name = %q", name)
	}
}

func TestLines(t *testing.T) {
	got := Lines([]byte("\n\x1b[31m☀ 晴れ\x1b[0m 18℃ | color=red\n\x1b]0;title\x07second\x01 line\n\n---\nmenu\n"))
	want := []string{"\x1b[31m☀ 晴れ\x1b[0m 18℃", "second line"}
	if len(got) != len(want) || got[0] != want[0] || got[1] != want[1] {
		t.Fatalf("lines = %q", got)
	}
	if got := Lines([]byte("---\nmenu\n")); len(got) != 0 {
		t.Fatalf("menu only = %q", got)
	}
}

// 実行できるスクリプトだけを動かし、1行目を出す。時間切れはエラーにして前の表示を残す。
func TestRunnerRunsExecutableScripts(t *testing.T) {
	dir := t.TempDir()
	write := func(name, body string, mode os.FileMode) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), mode); err != nil {
			t.Fatal(err)
		}
	}
	write("tenki.1h.sh", "#!/bin/sh\necho 'sunny 18C'\necho \"cols=$IKESU_SIDEBAR_COLUMNS\"\n", 0o755)
	write("off.1h.sh", "#!/bin/sh\necho never\n", 0o644)
	write("fail.1h.sh", "#!/bin/sh\nexit 3\n", 0o755)
	changed := make(chan struct{}, 16)
	r := &Runner{Dir: dir, OnChange: func() { changed <- struct{}{} }, Columns: func(Position) int { return 24 }}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go r.Run(ctx)
	deadline := time.After(10 * time.Second)
	for {
		items := r.Items()
		if len(items) == 2 && items[0].Ran && items[1].Ran {
			if items[0].File != "fail.1h.sh" || items[0].Err == "" || len(items[1].Lines) != 2 || items[1].Lines[0] != "sunny 18C" || items[1].Lines[1] != "cols=24" || items[1].Err != "" {
				t.Fatalf("items = %+v", items)
			}
			return
		}
		select {
		case <-changed:
		case <-deadline:
			t.Fatalf("plugins did not run: %+v", r.Items())
		}
	}
}

// 出力が多くても保持は上限まで、遅いスクリプトはほかを待たせず、残した子は止める。
func TestRunnerBoundsOutputParallelAndReapsChildren(t *testing.T) {
	dir := t.TempDir()
	pidFile := filepath.Join(t.TempDir(), "child.pid")
	write := func(name, body string) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	write("a-slow.1h.sh", "#!/bin/sh\nsleep 30\n")
	write("b-slow.1h.sh", "#!/bin/sh\nsleep 30\n")
	write("c-flood.1h.sh", "#!/bin/sh\nyes 0123456789 | head -c 20000000\n")
	write("d-bg.1h.sh", "#!/bin/sh\nsleep 300 >/dev/null 2>&1 &\necho $! > "+pidFile+"\necho bg\n")
	changed := make(chan struct{}, 64)
	r := &Runner{Dir: dir, OnChange: func() { changed <- struct{}{} }}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go r.Run(ctx)
	deadline := time.After(8 * time.Second) // 遅い2本（10秒で時間切れ）より先に、ほかの2本が終わる
	for {
		items := r.Items()
		done := map[string]Item{}
		for _, it := range items {
			if it.Ran {
				done[it.File] = it
			}
		}
		if f, ok := done["c-flood.1h.sh"]; ok {
			if b, ok := done["d-bg.1h.sh"]; ok {
				if len(f.Lines) > maxLines || len(b.Lines) != 1 || b.Lines[0] != "bg" {
					t.Fatalf("flood=%d lines, bg=%q", len(f.Lines), b.Lines)
				}
				data, err := os.ReadFile(pidFile)
				if err != nil {
					t.Fatal(err)
				}
				pid, _ := strconv.Atoi(strings.TrimSpace(string(data)))
				for end := time.Now().Add(2 * time.Second); time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
					if syscall.Kill(pid, 0) != nil {
						return
					}
				}
				t.Fatalf("background child %d still running", pid)
			}
		}
		select {
		case <-changed:
		case <-deadline:
			t.Fatalf("fast plugins waited for slow ones: %+v", items)
		}
	}
}

func TestCappedBufferKeepsOnlyTheLimit(t *testing.T) {
	var c cappedBuffer
	chunk := make([]byte, 40<<10)
	for i := 0; i < 5; i++ {
		if n, err := c.Write(chunk); n != len(chunk) || err != nil {
			t.Fatalf("write = %d %v", n, err)
		}
	}
	if c.buf.Len() != maxOutput {
		t.Fatalf("kept %d bytes, want %d", c.buf.Len(), maxOutput)
	}
}

func TestRunnerSidebarMetadataAndWidths(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	for _, side := range []Position{Left, Right} {
		if err := os.Mkdir(filepath.Join(dir, string(side)), 0700); err != nil {
			t.Fatal(err)
		}
	}
	write := func(name, metadata string) {
		t.Helper()
		body := "#!/bin/sh\n" + metadata + "\nprintf '%s\\n' \"$IKESU_SIDEBAR_COLUMNS\"\n"
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0700); err != nil {
			t.Fatal(err)
		}
	}
	write("usage.30s.sh", "")
	write("left/status.30s.sh", "# IKESU.Position = RiGhT  \n# ikesu.title = 稼働状況 \n# ikesu.order = -4")
	write("right/status.30s.sh", "# ikesu.position = invalid\n# ikesu.order = 2")
	write("right/alpha.30s.sh", "# ikesu.position = LEFT\n# ikesu.order = 2")
	write("right/beta.30s.sh", "# ikesu.order = invalid")
	widths := map[Position]int{Left: 22, Right: 32}
	r := &Runner{Dir: dir, Columns: func(side Position) int { return widths[side] }}
	runDue := func(now time.Time) {
		t.Helper()
		for _, file := range r.due(now) {
			r.runOne(context.Background(), file)
		}
	}
	now := time.Now()
	r.scan(now)
	runDue(now)
	items := r.Items()
	want := []struct {
		file, title string
		side        Position
		order       int
	}{
		{"left/status.30s.sh", "稼働状況", Right, -4},
		{"right/beta.30s.sh", "beta", Right, 0},
		{"usage.30s.sh", "usage", Left, 0},
		{"right/alpha.30s.sh", "alpha", Left, 2},
		{"right/status.30s.sh", "status", Right, 2},
	}
	if len(items) != len(want) {
		t.Fatalf("plugins = %+v", items)
	}
	for i, w := range want {
		got := items[i]
		if got.File != w.file || got.Name != w.title || got.Position != w.side || got.Order != w.order ||
			!got.Ran || got.Err != "" || len(got.Lines) != 1 || got.Lines[0] != strconv.Itoa(widths[w.side]) {
			t.Errorf("plugin %d = %+v, want %+v and width %d", i, got, w, widths[w.side])
		}
	}
	write("left/status.30s.sh", "# ikesu.title = A different title\n# ikesu.order = -9")
	r.scan(now.Add(time.Second))
	runDue(now.Add(time.Second))
	if got := r.Items()[0]; got.Name != "A different title" || got.Position != Left || got.Order != -9 || len(got.Lines) != 1 || got.Lines[0] != "22" {
		t.Fatalf("updated metadata/columns = %+v", got)
	}
	widths[Right] = 38
	r.RerunAll()
	runDue(time.Now())
	for _, got := range r.Items() {
		if got.Err != "" || len(got.Lines) != 1 || got.Lines[0] != strconv.Itoa(widths[got.Position]) {
			t.Errorf("width rerun = %+v", got)
		}
	}
}

func TestRunnerBoundsSidebarMetadata(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(exe, filepath.Join(dir, "binary.30s")); err != nil {
		t.Fatal(err)
	}
	for name, body := range map[string]string{
		"large.30s.sh": "#!/bin/sh\n# ikesu.title = " + strings.Repeat("x", metadataBytes*2) + "\n# ikesu.position = right\n",
		"lines.30s.sh": "#!/bin/sh\n" + strings.Repeat("# line\n", 18) + "# ikesu.title = accepted\n# ikesu.position = right\n",
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0700); err != nil {
			t.Fatal(err)
		}
	}
	r := &Runner{Dir: dir}
	r.scan(time.Now())
	items := r.Items()
	if len(items) != 3 || items[0].Name != "binary" || items[1].Name != "large" || items[2].Name != "accepted" {
		t.Fatalf("unexpected scan results: %.400v", items)
	}
	for _, item := range items {
		if item.Position != Left {
			t.Errorf("read metadata past scan limit or in binary: %s", item.File)
		}
	}
}

func TestFormatIntervalAndScannedItemInterval(t *testing.T) {
	t.Parallel()
	cases := []struct {
		in   time.Duration
		want string
	}{
		{0, ""},
		{-time.Second, ""},
		{10 * time.Second, "10s"},
		{30 * time.Second, "30s"},
		{90 * time.Second, "90s"},
		{time.Minute, "1m"},
		{10 * time.Minute, "10m"},
		{time.Hour, "1h"},
		{24 * time.Hour, "1d"},
	}
	for _, tc := range cases {
		if got := FormatInterval(tc.in); got != tc.want {
			t.Errorf("FormatInterval(%v) = %q, want %q", tc.in, got, tc.want)
		}
	}

	dir := t.TempDir()
	for _, name := range []string{"fast.1s.sh", "usage.30s.sh", "machine.1m.sh", "weather.10m.py", "tenki.1h.sh", "daily.1d.sh"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/sh\necho ok\n"), 0700); err != nil {
			t.Fatal(err)
		}
	}
	r := &Runner{Dir: dir}
	r.scan(time.Now())
	wantByFile := map[string]time.Duration{
		"fast.1s.sh":     MinInterval, // clamped to 10s
		"usage.30s.sh":   30 * time.Second,
		"machine.1m.sh":  time.Minute,
		"weather.10m.py": 10 * time.Minute,
		"tenki.1h.sh":    time.Hour,
		"daily.1d.sh":    24 * time.Hour,
	}
	for _, it := range r.Items() {
		want, ok := wantByFile[it.File]
		if !ok {
			t.Fatalf("unexpected file %q", it.File)
		}
		if it.Interval != want {
			t.Errorf("%s interval = %v, want %v", it.File, it.Interval, want)
		}
	}
}

func TestRunnerUpdatedAtAndTimeoutPreservesPreviousOutput(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	modeFile := filepath.Join(t.TempDir(), "mode")
	doneFile := filepath.Join(t.TempDir(), "done")
	script := filepath.Join(dir, "flaky.1m.sh")
	body := "#!/bin/sh\nmode=$(cat " + modeFile + " 2>/dev/null || echo ok)\nif [ \"$mode\" = \"fail\" ]; then exit 2; fi\nprintf '\\033[32mCPU ████ 80%%\\033[0m\\n'\necho run >> " + doneFile + "\n"
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	var onChangeCalls atomic.Int32
	changed := make(chan struct{}, 16)
	r := &Runner{Dir: dir, OnChange: func() {
		onChangeCalls.Add(1)
		select {
		case changed <- struct{}{}:
		default:
		}
	}}
	// WaitInitialScan must wait until Scan runs, then return immediately.
	scanWaitDone := make(chan error, 1)
	go func() {
		waitCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		scanWaitDone <- r.WaitInitialScan(waitCtx)
	}()
	r.Scan()
	if err := <-scanWaitDone; err != nil {
		t.Fatalf("WaitInitialScan failed: %v", err)
	}
	if items := r.Items(); len(items) != 1 || items[0].Ran || !items[0].UpdatedAt.IsZero() {
		t.Fatalf("before first run: %+v", items)
	}

	// Items() must be lock-free even while r.mu is held (e.g., during slow scan I/O).
	r.mu.Lock()
	gotLockFree := r.Items()
	r.mu.Unlock()
	if len(gotLockFree) != 1 || gotLockFree[0].File != "flaky.1m.sh" {
		t.Fatalf("lock-free Items() = %+v", gotLockFree)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	wait := func(desc string, pred func(Item) bool) Item {
		t.Helper()
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			items := r.Items()
			if len(items) == 1 && pred(items[0]) {
				return items[0]
			}
			select {
			case <-changed:
			case <-time.After(20 * time.Millisecond):
			}
		}
		t.Fatalf("timed out waiting for %s: %+v", desc, r.Items())
		return Item{}
	}

	if n := r.RunDue(ctx, 0); n != 1 {
		t.Fatalf("first RunDue = %d, want 1", n)
	}
	okItem := wait("first success", func(it Item) bool { return it.Ran && it.Err == "" && len(it.Lines) == 1 })
	if okItem.UpdatedAt.IsZero() {
		t.Fatalf("expected non-zero UpdatedAt on success: %+v", okItem)
	}
	// Wait until the first run's OnChange callback has completed.
	deadlineFirst := time.Now().Add(5 * time.Second)
	for onChangeCalls.Load() < 2 && time.Now().Before(deadlineFirst) {
		time.Sleep(10 * time.Millisecond)
	}
	callsAfterFirst := onChangeCalls.Load()
	if callsAfterFirst < 2 {
		t.Fatalf("expected scan + first-run OnChange (>=2), got %d", callsAfterFirst)
	}

	// Re-running with identical output must advance UpdatedAt without firing OnChange.
	time.Sleep(10 * time.Millisecond)
	r.RerunAll()
	if n := r.RunDue(ctx, 0); n != 1 {
		t.Fatalf("second RunDue = %d, want 1", n)
	}
	secondItem := wait("second identical success", func(it Item) bool { return it.UpdatedAt.After(okItem.UpdatedAt) })
	// Wait until runOne's defer releases running[file], which runs strictly after OnChange would have fired.
	deadlineSecond := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadlineSecond) {
		r.mu.Lock()
		stillRunning := r.running["flaky.1m.sh"]
		r.mu.Unlock()
		if !stillRunning {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if got := onChangeCalls.Load(); got != callsAfterFirst {
		t.Fatalf("OnChange fired on identical output: before=%d after=%d", callsAfterFirst, got)
	}
	origUpdatedAt := secondItem.UpdatedAt

	// Failure preserves previous lines and original UpdatedAt.
	if err := os.WriteFile(modeFile, []byte("fail"), 0o600); err != nil {
		t.Fatal(err)
	}
	r.RerunAll()
	if n := r.RunDue(ctx, 0); n != 1 {
		t.Fatalf("fail RunDue = %d, want 1", n)
	}
	failItem := wait("failure", func(it Item) bool { return it.Err != "" })
	if !failItem.UpdatedAt.Equal(origUpdatedAt) || len(failItem.Lines) != 1 || failItem.Lines[0] != secondItem.Lines[0] {
		t.Fatalf("failure did not preserve previous output/UpdatedAt: got=%+v orig=%+v", failItem, secondItem)
	}

	// Timeout via Runner.Timeout preserves previous output and UpdatedAt when a script hangs.
	timeoutDir := t.TempDir()
	hangScript := filepath.Join(timeoutDir, "hang.1m.sh")
	if err := os.WriteFile(hangScript, []byte("#!/bin/sh\nsleep 5\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	tr := &Runner{Dir: timeoutDir, Timeout: 200 * time.Millisecond}
	tr.Scan()
	// Seed a previous successful value directly on the item before the timeout run.
	tr.mu.Lock()
	seedAt := time.Date(2026, 12, 27, 9, 0, 0, 0, time.UTC)
	tr.items["hang.1m.sh"].Lines = []string{"cached 50%"}
	tr.items["hang.1m.sh"].UpdatedAt = seedAt
	tr.items["hang.1m.sh"].Ran = true
	tr.publishLocked()
	tr.mu.Unlock()
	if n := tr.RunDue(ctx, 0); n != 1 {
		t.Fatalf("timeout RunDue = %d, want 1", n)
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		items := tr.Items()
		if len(items) == 1 && strings.Contains(items[0].Err, "時間切れ") {
			if !items[0].UpdatedAt.Equal(seedAt) || len(items[0].Lines) != 1 || items[0].Lines[0] != "cached 50%" {
				t.Fatalf("timeout did not preserve previous output/UpdatedAt: %+v", items[0])
			}
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for timeout error: %+v", tr.Items())
}
