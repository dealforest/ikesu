// Package sidebarplugin runs small scripts on a schedule and keeps the first
// line each one prints, for the sidebar's plugin section. Like SwiftBar, the
// interval is in the file name: tenki.1h.sh runs every hour, fx.10m.py every
// ten minutes (units s, m, h, d).
package sidebarplugin

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/childenv"
)

const (
	// MinInterval keeps a mistyped name (tenki.1s.sh) from running constantly.
	MinInterval = 10 * time.Second
	// RunTimeout stops a script that hangs; its last line stays on screen.
	RunTimeout = 10 * time.Second
	// scanInterval is how often the folder is re-read for added or removed scripts.
	scanInterval = 10 * time.Second
	maxText      = 200
	maxLines     = 20
)

var namePattern = regexp.MustCompile(`^(.+)\.([0-9]+)([smhd])(\.[^.]+)?$`)

// ParseName returns the plugin's display name and interval from its file
// name, or false when the name carries no interval.
func ParseName(file string) (string, time.Duration, bool) {
	m := namePattern.FindStringSubmatch(file)
	if m == nil || strings.HasPrefix(file, ".") {
		return "", 0, false
	}
	n, err := strconv.Atoi(m[2])
	if err != nil || n <= 0 {
		return "", 0, false
	}
	unit := map[string]time.Duration{"s": time.Second, "m": time.Minute, "h": time.Hour, "d": 24 * time.Hour}[m[3]]
	return m[1], max(time.Duration(n)*unit, MinInterval), true
}

// FormatInterval formats a plugin refresh interval as compact duration text (30s, 1m, 10m, 1h, 1d).
func FormatInterval(d time.Duration) string {
	if d <= 0 {
		return ""
	}
	switch {
	case d%(24*time.Hour) == 0:
		return strconv.FormatInt(int64(d/(24*time.Hour)), 10) + "d"
	case d%time.Hour == 0:
		return strconv.FormatInt(int64(d/time.Hour), 10) + "h"
	case d%time.Minute == 0:
		return strconv.FormatInt(int64(d/time.Minute), 10) + "m"
	default:
		return strconv.FormatInt(int64(d/time.Second), 10) + "s"
	}
}

// Item is one plugin's latest result.
type Item struct {
	File, Name string
	Interval   time.Duration
	Position   Position
	Order      int
	Lines      []string  // lines before "---" of the last successful run; SGR colors kept
	Err        string    // why the last run failed, empty on success
	Ran        bool      // false until the first run finished
	UpdatedAt  time.Time // when the last successful output was captured
}

type runnerSnapshot struct {
	scanned bool
	items   []Item
}

// Runner runs the scripts in Dir.
type Runner struct {
	Dir      string
	OnChange func()
	// Columns, when set, is passed to scripts as IKESU_SIDEBAR_COLUMNS so they can fit the sidebar.
	Columns func(Position) int
	// Timeout overrides RunTimeout when positive.
	Timeout time.Duration

	mu          sync.Mutex
	running     map[string]bool
	items       map[string]*Item
	next        map[string]time.Time
	every       map[string]time.Duration
	files       map[string]os.FileInfo
	snap        atomic.Pointer[runnerSnapshot]
	chansOnce   sync.Once
	scanDone    chan struct{}
	scanOnce    sync.Once
	runDone     chan struct{}
	runDoneOnce sync.Once
}

func (r *Runner) initChans() {
	r.chansOnce.Do(func() {
		r.scanDone = make(chan struct{})
		r.runDone = make(chan struct{})
	})
}

func (r *Runner) markScanDone() {
	r.initChans()
	r.scanOnce.Do(func() { close(r.scanDone) })
}

func (r *Runner) markRunDone() {
	r.initChans()
	r.runDoneOnce.Do(func() { close(r.runDone) })
}

// publishLocked stores an immutable sorted snapshot for lock-free reads.
// Caller must hold r.mu.
func (r *Runner) publishLocked() {
	out := make([]Item, 0, len(r.items))
	for _, it := range r.items {
		cp := *it
		cp.Lines = slices.Clone(it.Lines)
		out = append(out, cp)
	}
	sort.Slice(out, func(i, j int) bool {
		a, b := out[i], out[j]
		if a.Order != b.Order {
			return a.Order < b.Order
		}
		if aName, bName := filepath.Base(a.File), filepath.Base(b.File); aName != bName {
			return aName < bName
		}
		return a.File < b.File
	})
	r.snap.Store(&runnerSnapshot{scanned: true, items: out})
}

// Scanned reports whether the initial directory scan has completed.
func (r *Runner) Scanned() bool {
	s := r.snap.Load()
	return s != nil && s.scanned
}

// WaitInitialScan waits until the first directory scan completes, the runner
// exits, or ctx is canceled. It never acquires r.mu.
func (r *Runner) WaitInitialScan(ctx context.Context) error {
	if r.Scanned() {
		return nil
	}
	r.initChans()
	select {
	case <-r.scanDone:
		return nil
	case <-r.runDone:
		if r.Scanned() {
			return nil
		}
		return context.Canceled
	case <-ctx.Done():
		return ctx.Err()
	}
}

// maxOutput is how much of a script's output is kept; the rest is read and dropped
// so a script printing without end cannot fill the server's memory.
const maxOutput = 64 << 10

type cappedBuffer struct{ buf bytes.Buffer }

func (c *cappedBuffer) Write(p []byte) (int, error) {
	if room := maxOutput - c.buf.Len(); room > 0 {
		c.buf.Write(p[:min(len(p), room)])
	}
	return len(p), nil
}

// Dir is ~/.config/ikesu/plugins/sidebar next to the config file.
func Dir(configPath string) string {
	return filepath.Join(filepath.Dir(configPath), "plugins", "sidebar")
}

// MachineDir holds the scripts whose output replaces the numbers under this
// machine's heading.
func MachineDir(configPath string) string {
	return filepath.Join(filepath.Dir(configPath), "plugins", "machine")
}

// Scan reads the folder once and lists the scripts in it. A caller that
// drives the runner itself uses Scan and RunDue instead of Run.
func (r *Runner) Scan() []Item {
	r.scan(time.Now())
	return r.Items()
}

// RunDue starts the scripts whose interval has passed, or passes within
// slack, and returns how many it started.
func (r *Runner) RunDue(ctx context.Context, slack time.Duration) int {
	files := r.dueWithin(time.Now(), slack)
	for _, file := range files {
		go r.runOne(ctx, file)
	}
	return len(files)
}

// Items returns the current results sorted by order, then file name.
// It reads the latest published immutable snapshot without acquiring r.mu.
func (r *Runner) Items() []Item {
	s := r.snap.Load()
	if s == nil || len(s.items) == 0 {
		return nil
	}
	out := make([]Item, len(s.items))
	for i, it := range s.items {
		cp := it
		cp.Lines = slices.Clone(it.Lines)
		out[i] = cp
	}
	return out
}

// Run scans the folder and runs due scripts until ctx ends.
func (r *Runner) Run(ctx context.Context) {
	r.initChans()
	defer r.markRunDone()
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	lastScan := time.Time{}
	for {
		now := time.Now()
		if now.Sub(lastScan) >= scanInterval {
			r.scan(now)
			lastScan = now
		}
		// 1本ずつ別に動かす。遅いスクリプトがほかのプラグインや再走査を待たせない。
		for _, file := range r.due(now) {
			go r.runOne(ctx, file)
		}
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
	}
}

func (r *Runner) scan(now time.Time) {
	seen := map[string]bool{}
	r.mu.Lock()
	if r.items == nil {
		r.items, r.next, r.every = map[string]*Item{}, map[string]time.Time{}, map[string]time.Duration{}
		r.files = map[string]os.FileInfo{}
	}
	changed := false
	unreadable := map[string]bool{}
	for _, subdir := range []string{"", string(Left), string(Right)} {
		entries, err := os.ReadDir(filepath.Join(r.Dir, subdir))
		if err != nil {
			if !errors.Is(err, os.ErrNotExist) {
				unreadable[subdir] = true
			}
			continue
		}
		for _, e := range entries {
			name, every, ok := ParseName(e.Name())
			if !ok || e.IsDir() {
				continue
			}
			file := filepath.Join(subdir, e.Name())
			path := filepath.Join(r.Dir, file)
			info, err := os.Stat(path)
			if err != nil || !info.Mode().IsRegular() || info.Mode()&0o111 == 0 {
				continue
			}
			seen[file] = true
			r.every[file] = every
			if prev := r.files[file]; prev != nil && os.SameFile(prev, info) && prev.ModTime().Equal(info.ModTime()) && prev.Size() == info.Size() {
				if it := r.items[file]; it != nil && it.Interval != every {
					it.Interval = every
					changed = true
				}
				continue
			}
			r.files[file] = info
			position := Left
			if subdir == string(Right) {
				position = Right
			}
			item := Item{File: file, Name: name, Interval: every, Position: position}
			readMetadata(path, &item)
			if prev := r.items[file]; prev != nil {
				item.Lines, item.Err, item.Ran, item.UpdatedAt = prev.Lines, prev.Err, prev.Ran, prev.UpdatedAt
			}
			r.items[file] = &item
			r.next[file] = now
			changed = true
		}
	}
	for file := range r.items {
		if seen[file] {
			continue
		}
		dir := filepath.Dir(file)
		if dir == "." {
			dir = ""
		}
		if unreadable[dir] {
			continue
		}
		delete(r.items, file)
		delete(r.next, file)
		delete(r.every, file)
		delete(r.files, file)
		changed = true
	}
	r.publishLocked()
	r.mu.Unlock()
	r.markScanDone()
	if changed && r.OnChange != nil {
		r.OnChange()
	}
}

func (r *Runner) due(now time.Time) []string { return r.dueWithin(now, 0) }

func (r *Runner) dueWithin(now time.Time, slack time.Duration) []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	var out []string
	if r.running == nil {
		r.running = map[string]bool{}
	}
	for file, at := range r.next {
		if !now.Add(slack).Before(at) && !r.running[file] {
			out = append(out, file)
			r.running[file] = true
			r.next[file] = now.Add(r.every[file])
		}
	}
	sort.Strings(out)
	return out
}

// RerunAll runs every plugin again at the next tick (the sidebar's width changed).
func (r *Runner) RerunAll() {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now()
	for file := range r.next {
		r.next[file] = now
	}
}

func (r *Runner) runOne(ctx context.Context, file string) {
	defer func() {
		r.mu.Lock()
		delete(r.running, file)
		r.mu.Unlock()
	}()
	r.mu.Lock()
	item := r.items[file]
	timeout := r.Timeout
	r.mu.Unlock()
	if item == nil {
		return
	}
	if timeout <= 0 {
		timeout = RunTimeout
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := childenv.CommandContextGroup(ctx, filepath.Join(r.Dir, file))
	cmd.Dir = r.Dir
	cmd.WaitDelay = time.Second
	if r.Columns != nil {
		if n := r.Columns(item.Position); n > 0 {
			cmd.Env = append(cmd.Env, "IKESU_SIDEBAR_COLUMNS="+strconv.Itoa(n))
		}
	}
	var stdout cappedBuffer
	cmd.Stdout = &stdout
	err := cmd.Run()
	// 終わった後も、スクリプトが残した子（バックグラウンドのプロセス）をグループごと止める。
	if cmd.Process != nil {
		_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	}
	lines, errText := Lines(stdout.buf.Bytes()), ""
	if err != nil {
		errText = err.Error()
		if ctx.Err() == context.DeadlineExceeded {
			errText = "時間切れ（" + timeout.String() + "）"
		}
	}
	r.mu.Lock()
	it := r.items[file]
	changed := false
	if it == item {
		prevLines, prevErr, prevRan := it.Lines, it.Err, it.Ran
		if errText == "" {
			it.Lines = lines
			it.UpdatedAt = time.Now().UTC()
		}
		it.Err, it.Ran = errText, true
		r.publishLocked()
		changed = !slices.Equal(prevLines, it.Lines) || prevErr != it.Err || prevRan != it.Ran
	}
	r.mu.Unlock()
	if changed && r.OnChange != nil {
		r.OnChange()
	}
}

// Lines are the output lines before "---" (SwiftBar treats the rest as a
// menu), without SwiftBar's " | key=value" parameters. SGR color sequences
// are kept; other escape sequences and control characters are removed.
// Leading and trailing empty lines are dropped.
func Lines(out []byte) []string {
	s := bufio.NewScanner(bytes.NewReader(out))
	s.Buffer(make([]byte, 0, 4096), 1<<20)
	var lines []string
	for s.Scan() {
		raw := strings.TrimRight(s.Text(), " \t\r")
		if strings.TrimSpace(ansi.Strip(raw)) == "---" {
			break
		}
		line := keepSGR(raw)
		if i := strings.Index(line, " | "); i >= 0 {
			line = strings.TrimRight(line[:i], " ")
		}
		if ansi.StringWidth(line) > maxText {
			line = ansi.Truncate(line, maxText, "")
		}
		if len(lines) == 0 && strings.TrimSpace(ansi.Strip(line)) == "" {
			continue
		}
		lines = append(lines, line)
		if len(lines) == maxLines {
			break
		}
	}
	for len(lines) > 0 && strings.TrimSpace(ansi.Strip(lines[len(lines)-1])) == "" {
		lines = lines[:len(lines)-1]
	}
	return lines
}

var sgr = regexp.MustCompile(`^\x1b\[[0-9;]*m`)

// keepSGR removes control characters and escape sequences except SGR (colors).
func keepSGR(line string) string {
	var b strings.Builder
	for i := 0; i < len(line); {
		c := line[i]
		if c == 0x1b {
			if m := sgr.FindString(line[i:]); m != "" {
				b.WriteString(m)
				i += len(m)
				continue
			}
			// skip any other escape: ESC [ ... final byte, or ESC + one byte
			j := i + 1
			if j < len(line) && line[j] == ']' {
				// OSC: up to BEL or ESC \
				for j < len(line) && line[j] != 0x07 && !(line[j] == 0x1b && j+1 < len(line) && line[j+1] == '\\') {
					j++
				}
				if j < len(line) && line[j] == 0x1b {
					j++
				}
				i = j + 1
				continue
			}
			if j < len(line) && line[j] == '[' {
				j++
				for j < len(line) && (line[j] < 0x40 || line[j] > 0x7e) {
					j++
				}
			}
			i = j + 1
			continue
		}
		if c < 0x20 || c == 0x7f {
			i++
			continue
		}
		b.WriteByte(c)
		i++
	}
	return b.String()
}
