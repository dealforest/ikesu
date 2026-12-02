package android

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/creack/pty"
	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/childenv"
)

const (
	FlushInterval = 30 * time.Millisecond
	MaxBatch      = 40 * 1024
	MinScreenCols = 20
	MaxScreenCols = 300
	MinScreenRows = 10
	MaxScreenRows = 200
	SidebarKey    = "f12"
	MaxFileBytes  = 20 * 1024 * 1024
)

// ValidScreenSize checks mobile PTY bounds (20..300 cols, 10..200 rows).
func ValidScreenSize(cols, rows int) bool {
	return cols >= MinScreenCols && cols <= MaxScreenCols &&
		rows >= MinScreenRows && rows <= MaxScreenRows
}

// ServerAlive verifies the running ikesu server responds to `pane list`.
func ServerAlive(ctx context.Context, ikesuBin string) bool {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	cmd := childenv.CommandContext(ctx, ikesuBin, "pane", "list")
	out, err := cmd.Output()
	if err != nil {
		return false
	}
	var env struct {
		Result struct {
			Type string `json:"type"`
		} `json:"result"`
	}
	return json.Unmarshal(out, &env) == nil && env.Result.Type == "pane_list"
}

func setConfigValue(lines []string, table, key, value string) []string {
	keyRe := regexp.MustCompile(`^\s*` + regexp.QuoteMeta(key) + `\s*=`)
	tableRe := regexp.MustCompile(`^\s*\[` + regexp.QuoteMeta(table) + `\]\s*(#.*)?$`)
	kept := make([]string, 0, len(lines)+3)
	for _, l := range lines {
		if !keyRe.MatchString(l) {
			kept = append(kept, l)
		}
	}
	header := -1
	for i, l := range kept {
		if tableRe.MatchString(l) {
			header = i
			break
		}
	}
	if header >= 0 {
		out := make([]string, 0, len(kept)+1)
		out = append(out, kept[:header+1]...)
		out = append(out, key+" = "+value)
		out = append(out, kept[header+1:]...)
		return out
	}
	return append(kept, "", "["+table+"]", key+" = "+value)
}

func setConfigTrue(lines []string, table, key string) []string {
	return setConfigValue(lines, table, key, "true")
}

var toggleSidebarRe = regexp.MustCompile(`^\s*toggle_sidebar\s*=`)
var quotedSpecRe = regexp.MustCompile(`"([^"]*)"`)

func sidebarBindings(lines []string) string {
	val := `"prefix+b"`
	for _, l := range lines {
		if toggleSidebarRe.MatchString(l) {
			trimmed := toggleSidebarRe.ReplaceAllString(l, "")
			if idx := strings.Index(trimmed, " #"); idx >= 0 {
				trimmed = trimmed[:idx]
			}
			val = strings.TrimSpace(trimmed)
			break
		}
	}
	var specs []string
	if strings.HasPrefix(val, "[") {
		for _, m := range quotedSpecRe.FindAllStringSubmatch(val, -1) {
			if m[1] != "" && m[1] != SidebarKey {
				specs = append(specs, m[1])
			}
		}
	} else {
		unq := strings.Trim(val, `"`)
		if unq != "" && unq != SidebarKey {
			specs = append(specs, unq)
		}
	}
	specs = append(specs, SidebarKey)
	encoded, _ := json.Marshal(specs)
	return string(encoded)
}

// NestedClientConfig transforms the user's config.toml for embedded mobile PTY ikesu clients.
func NestedClientConfig(text string) string {
	lines := strings.Split(text, "\n")
	toggle := sidebarBindings(lines)
	lines = setConfigTrue(lines, "experimental", "allow_nested")
	lines = setConfigTrue(lines, "ui", "native_menus")
	lines = setConfigTrue(lines, "ui", "sidebar_start_collapsed")
	lines = setConfigValue(lines, "ui", "sidebar_collapsed_mode", `"hidden"`)
	lines = setConfigValue(lines, "keys", "toggle_sidebar", toggle)
	return strings.Join(lines, "\n") + "\n"
}

func writeClientConfig(getenv func(string) string) (dirPath, filePath string, err error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	home := getenv("HOME")
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	source := getenv("IKESU_CONFIG")
	if source == "" {
		source = getenv("IKESU_CONFIG_PATH")
	}
	if source == "" {
		source = filepath.Join(home, ".config", "ikesu", "config.toml")
	}
	raw, err := os.ReadFile(source)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return "", "", err
	}
	dir, err := os.MkdirTemp("", "ikesu-screen-")
	if err != nil {
		return "", "", err
	}
	file := filepath.Join(dir, "config.toml")
	fd, err := unix.Open(file, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW, 0600)
	if err != nil {
		_ = os.RemoveAll(dir)
		return "", "", err
	}
	f := os.NewFile(uintptr(fd), file)
	_, wErr := f.WriteString(NestedClientConfig(string(raw)))
	cErr := f.Close()
	if err := errors.Join(wErr, cErr); err != nil {
		_ = os.RemoveAll(dir)
		return "", "", err
	}
	return dir, file, nil
}

// SafeFileName strips directories, slashes, leading dots, and control chars for saved phone uploads.
func SafeFileName(name string) string {
	base := filepath.Base(name)
	var b strings.Builder
	for _, r := range base {
		if r < 0x20 || r == 0x7f || r == '/' || r == '\\' || r == ':' {
			b.WriteByte('_')
		} else {
			b.WriteRune(r)
		}
	}
	cleaned := strings.TrimLeft(b.String(), ".")
	runes := []rune(cleaned)
	if len(runes) > 120 {
		cleaned = string(runes[:120])
	}
	if cleaned == "" {
		return "file"
	}
	return cleaned
}

// ShellQuote wraps text in POSIX single quotes.
func ShellQuote(text string) string {
	return "'" + strings.ReplaceAll(text, "'", "'\\''") + "'"
}

// SaveIncomingFile writes bytes cleanly into <home>/Downloads/ikesu-phone/<stamp>-<name> (0600, O_EXCL).
func SaveIncomingFile(name string, data []byte, homeDir string, now time.Time) (string, error) {
	if homeDir == "" {
		homeDir, _ = os.UserHomeDir()
	}
	if now.IsZero() {
		now = time.Now()
	}
	dir := filepath.Join(homeDir, "Downloads", "ikesu-phone")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	stamp := now.UTC().Format("20060102-150405")
	safe := SafeFileName(name)
	for i := 0; i <= 101; i++ {
		suffix := ""
		if i > 0 {
			suffix = fmt.Sprintf("-%d", i)
		}
		target := filepath.Join(dir, fmt.Sprintf("%s%s-%s", stamp, suffix, safe))
		fd, err := unix.Open(target, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW, 0600)
		if err != nil {
			if errors.Is(err, unix.EEXIST) && i <= 100 {
				continue
			}
			return "", err
		}
		f := os.NewFile(uintptr(fd), target)
		_, wErr := f.Write(data)
		cErr := f.Close()
		if err := errors.Join(wErr, cErr); err != nil {
			_ = os.Remove(target)
			return "", err
		}
		return target, nil
	}
	return "", errors.New("ファイルを保存できませんでした")
}

// ScreenHandle abstracts a mobile-sized PTY session for testability and Hub decoupling.
type ScreenHandle interface {
	ID() int
	Write(data []byte)
	Resize(cols, rows int)
	Close()
}

// ScreenExitInfo describes how a PTY ikesu screen terminated.
type ScreenExitInfo struct {
	ExitCode   int
	Signal     string
	ClosedByUs bool
	Head       []byte
}

// PTYScreen wraps a live `ikesu` client inside a PTY matching mobile terminal dimensions.
type PTYScreen struct {
	id        int
	onData    func(seq int, bytes []byte)
	onExit    func(ScreenExitInfo)
	configDir string
	ptmx      *os.File
	cmd       *exec.Cmd

	mu        sync.Mutex
	seq       int
	pending   [][]byte
	pendingSz int
	timer     *time.Timer
	closed    bool
	head      []byte
}

var validSessionNameRe = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)

func ptyScreenEnv(base []string, cfgFile, selectionFile string) []string {
	env := make([]string, 0, len(base)+6)
	for _, kv := range base {
		if strings.HasPrefix(kv, "IKESU_PANE_ID=") ||
			strings.HasPrefix(kv, "IKESU_SELECTION_FILE=") ||
			strings.HasPrefix(kv, "IKESU_CONFIG=") ||
			strings.HasPrefix(kv, "IKESU_REMOTE_SCREEN=") ||
			strings.HasPrefix(kv, "TERM=") ||
			strings.HasPrefix(kv, "TERM_PROGRAM=") ||
			strings.HasPrefix(kv, "COLORTERM=") ||
			strings.HasPrefix(kv, "KITTY_WINDOW_ID=") ||
			strings.HasPrefix(kv, "TMUX=") ||
			strings.HasPrefix(kv, "STY=") {
			continue
		}
		env = append(env, kv)
	}
	env = append(
		env,
		"TERM=xterm-ghostty",
		"TERM_PROGRAM=ghostty",
		"COLORTERM=truecolor",
		"IKESU_REMOTE_SCREEN=1",
		"IKESU_CONFIG="+cfgFile,
	)
	if selectionFile != "" {
		env = append(env, "IKESU_SELECTION_FILE="+selectionFile)
	}
	return env
}

// isAllowedTerminalReply verifies that data contains only benign terminal query replies
// (matching Android's TerminalReplyFilter allowlist) and no user keystrokes or arbitrary text.
func isAllowedTerminalReply(data []byte) bool {
	if len(data) == 0 {
		return false
	}
	i := 0
	for i < len(data) {
		if data[i] != 0x1b {
			return false
		}
		if i+1 >= len(data) {
			return false
		}
		switch data[i+1] {
		case '[': // CSI reply: [6;H;Wt, [4;H;Wt, [0n, [?...c, [>...c
			end := i + 2
			for end < len(data) && data[end] >= 0x20 && data[end] <= 0x3f {
				end++
			}
			if end >= len(data) || data[end] < 0x40 || data[end] > 0x7e {
				return false
			}
			body := string(data[i+2 : end+1])
			if !isAllowedCSIReply(body) {
				return false
			}
			i = end + 1
		case ']': // OSC reply: ]10;... or ]11;... terminated by BEL (0x07) or ST (\x1b\\)
			end, next := scanStringTerminator(data, i+2)
			if next < 0 {
				return false
			}
			body := string(data[i+2 : end])
			if !strings.HasPrefix(body, "10;") && !strings.HasPrefix(body, "11;") {
				return false
			}
			for _, b := range []byte(body) {
				if b < 0x20 || b == 0x7f {
					return false
				}
			}
			i = next
		case '_': // APC reply: _G... terminated by ST (\x1b\\) or BEL
			end, next := scanStringTerminator(data, i+2)
			if next < 0 || end <= i+2 || data[i+2] != 'G' {
				return false
			}
			for _, b := range data[i+3 : end] {
				if b < 0x20 || b == 0x7f {
					return false
				}
			}
			i = next
		default:
			return false
		}
	}
	return true
}

func scanStringTerminator(data []byte, start int) (contentEnd int, nextPos int) {
	for j := start; j < len(data); j++ {
		if data[j] == 0x07 {
			return j, j + 1
		}
		if data[j] == 0x1b && j+1 < len(data) && data[j+1] == '\\' {
			return j, j + 2
		}
	}
	return -1, -1
}

var (
	reWindowMetricReply = regexp.MustCompile(`^(4|6);[0-9]{1,5};[0-9]{1,5}t$`)
	reDAReply           = regexp.MustCompile(`^[?>][0-9;]*c$`)
	reCPRReply          = regexp.MustCompile(`^[0-9]{1,5};[0-9]{1,5}R$`)
)

func isAllowedCSIReply(body string) bool {
	return body == "0n" || reWindowMetricReply.MatchString(body) || reDAReply.MatchString(body) || reCPRReply.MatchString(body)
}

// OpenPTYScreen starts an embedded ikesu TUI client sized to cols x rows inside a PTY.
func OpenPTYScreen(
	id, cols, rows int,
	ikesuBin, selectionFile string,
	onData func(seq int, bytes []byte),
	onExit func(ScreenExitInfo),
) (*PTYScreen, error) {
	cfgDir, cfgFile, err := writeClientConfig(os.Getenv)
	if err != nil {
		return nil, err
	}
	sockPath := os.Getenv("IKESU_SOCKET_PATH")
	session := ""
	if sockPath != "" {
		session = filepath.Base(filepath.Dir(sockPath))
	}
	if session != "" && session != "default" && !validSessionNameRe.MatchString(session) {
		_ = os.RemoveAll(cfgDir)
		return nil, fmt.Errorf("このセッション名には画面を開けません: %s", session)
	}
	var args []string
	if session != "" && session != "default" {
		args = []string{"--session", session}
	}

	cmd := exec.Command(ikesuBin, args...)
	cmd.Env = ptyScreenEnv(os.Environ(), cfgFile, selectionFile)
	if home := os.Getenv("HOME"); home != "" {
		cmd.Dir = home
	}

	ptmx, err := pty.StartWithSize(cmd, &pty.Winsize{
		Rows: uint16(rows),
		Cols: uint16(cols),
	})
	if err != nil {
		_ = os.RemoveAll(cfgDir)
		return nil, err
	}

	s := &PTYScreen{
		id:        id,
		onData:    onData,
		onExit:    onExit,
		configDir: cfgDir,
		ptmx:      ptmx,
		cmd:       cmd,
	}
	go s.readLoop()
	return s, nil
}

func (s *PTYScreen) ID() int { return s.id }

func (s *PTYScreen) readLoop() {
	buf := make([]byte, 32*1024)
	for {
		n, err := s.ptmx.Read(buf)
		if n > 0 {
			chunk := append([]byte(nil), buf[:n]...)
			s.appendHeadAndBuffer(chunk)
		}
		if err != nil {
			break
		}
	}
	exitCode := 0
	var sigName string
	if s.cmd != nil {
		if waitErr := s.cmd.Wait(); waitErr != nil {
			var exitErr *exec.ExitError
			if errors.As(waitErr, &exitErr) {
				exitCode = exitErr.ExitCode()
			} else {
				exitCode = 1
			}
		}
	}
	s.Flush()
	s.mu.Lock()
	wasClosed := s.closed
	s.closed = true
	if s.timer != nil {
		s.timer.Stop()
		s.timer = nil
	}
	head := append([]byte(nil), s.head...)
	s.mu.Unlock()
	s.removeConfig()
	if s.onExit != nil {
		s.onExit(ScreenExitInfo{
			ExitCode:   exitCode,
			Signal:     sigName,
			ClosedByUs: wasClosed,
			Head:       head,
		})
	}
}

func (s *PTYScreen) appendHeadAndBuffer(chunk []byte) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	if len(s.head) < 400 {
		need := min(len(chunk), 400-len(s.head))
		s.head = append(s.head, chunk[:need]...)
	}
	s.pending = append(s.pending, chunk)
	s.pendingSz += len(chunk)
	if s.pendingSz >= MaxBatch {
		if s.timer != nil {
			s.timer.Stop()
			s.timer = nil
		}
		all := bytes.Join(s.pending, nil)
		s.pending = nil
		s.pendingSz = 0
		s.mu.Unlock()
		s.emitBatches(all)
		return
	}
	if s.timer == nil {
		s.timer = time.AfterFunc(FlushInterval, s.Flush)
	}
	s.mu.Unlock()
}

// Flush immediately drains any buffered PTY output into sequential screen_data batches.
func (s *PTYScreen) Flush() {
	s.mu.Lock()
	if s.timer != nil {
		s.timer.Stop()
		s.timer = nil
	}
	if s.pendingSz == 0 {
		s.mu.Unlock()
		return
	}
	all := bytes.Join(s.pending, nil)
	s.pending = nil
	s.pendingSz = 0
	s.mu.Unlock()
	s.emitBatches(all)
}

func (s *PTYScreen) emitBatches(all []byte) {
	for offset := 0; offset < len(all); offset += MaxBatch {
		end := min(len(all), offset+MaxBatch)
		s.mu.Lock()
		seq := s.seq
		s.seq++
		s.mu.Unlock()
		if s.onData != nil {
			s.onData(seq, all[offset:end])
		}
	}
}

// Write forwards user keystrokes into the PTY.
func (s *PTYScreen) Write(data []byte) {
	s.mu.Lock()
	closed := s.closed
	f := s.ptmx
	s.mu.Unlock()
	if closed || f == nil {
		return
	}
	_, _ = f.Write(data)
}

// Resize updates the PTY window dimensions.
func (s *PTYScreen) Resize(cols, rows int) {
	s.mu.Lock()
	closed := s.closed
	f := s.ptmx
	s.mu.Unlock()
	if closed || f == nil {
		return
	}
	_ = pty.Setsize(f, &pty.Winsize{
		Rows: uint16(rows),
		Cols: uint16(cols),
	})
}

func (s *PTYScreen) removeConfig() {
	if s.configDir != "" {
		_ = os.RemoveAll(s.configDir)
		s.configDir = ""
	}
}

// Close terminates the PTY process and cleans up its temporary nested client config.
func (s *PTYScreen) Close() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	if s.timer != nil {
		s.timer.Stop()
		s.timer = nil
	}
	f := s.ptmx
	cmd := s.cmd
	s.mu.Unlock()

	if f != nil {
		_ = f.Close()
	}
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
	s.removeConfig()
}

// CleanHeadText strips ANSI sequences and returns up to 200 runes for diagnostics.
var ansiCSIRe = regexp.MustCompile(`\x1b\[[0-9;?]*[A-Za-z]`)

func CleanHeadText(head []byte) string {
	s := ansiCSIRe.ReplaceAllString(string(head), "")
	runes := []rune(s)
	if len(runes) > 200 {
		return string(runes[:200])
	}
	return s
}

func isValidSelectionDevice(id string) bool {
	if id == "" {
		return false
	}
	return !slices.Contains([]byte(id), '/') && validSessionNameRe.MatchString(id)
}
