package macdialog

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
)

// DialogExit describes how a dialog window or host session ended.
type DialogExit struct {
	Code int
	Err  error
}

// DialogHandle represents one open decision window (hosted or standalone helper).
type DialogHandle interface {
	Lines() <-chan string
	Exited() <-chan DialogExit
	Respond(msg map[string]any)
	Close()
}

type queuedHandle struct {
	linesCh  chan string
	exitedCh chan DialogExit

	mu      sync.Mutex
	queue   []string
	ended   bool
	exitVal *DialogExit
	signal  chan struct{}
	respond func(map[string]any)
	closeFn func()
}

func newQueuedHandle(respond func(map[string]any), closeFn func()) *queuedHandle {
	h := &queuedHandle{
		linesCh:  make(chan string),
		exitedCh: make(chan DialogExit, 1),
		signal:   make(chan struct{}, 1),
		respond:  respond,
		closeFn:  closeFn,
	}
	go h.pump()
	return h
}

func (h *queuedHandle) pump() {
	defer close(h.linesCh)
	for {
		h.mu.Lock()
		if len(h.queue) > 0 {
			line := h.queue[0]
			h.queue = h.queue[1:]
			h.mu.Unlock()
			h.linesCh <- line
			continue
		}
		ended := h.ended
		exitVal := h.exitVal
		h.mu.Unlock()
		if ended {
			if exitVal != nil {
				h.exitedCh <- *exitVal
			} else {
				h.exitedCh <- DialogExit{}
			}
			close(h.exitedCh)
			return
		}
		<-h.signal
	}
}

func (h *queuedHandle) notify() {
	select {
	case h.signal <- struct{}{}:
	default:
	}
}

func (h *queuedHandle) push(line string) {
	h.mu.Lock()
	if !h.ended {
		h.queue = append(h.queue, line)
	}
	h.mu.Unlock()
	h.notify()
}

func (h *queuedHandle) finish(res DialogExit) {
	h.mu.Lock()
	if !h.ended {
		h.ended = true
		h.exitVal = &res
	}
	h.mu.Unlock()
	h.notify()
}

func (h *queuedHandle) Lines() <-chan string      { return h.linesCh }
func (h *queuedHandle) Exited() <-chan DialogExit { return h.exitedCh }
func (h *queuedHandle) Respond(msg map[string]any) {
	if h.respond != nil {
		h.respond(msg)
	}
}
func (h *queuedHandle) Close() {
	if h.closeFn != nil {
		h.closeFn()
	}
}

// NativeDialogHost manages a single AppKit `--host` process owning multiple decision windows.
type NativeDialogHost struct {
	Binary    string
	Directory string
	Log       func(string)

	mu       sync.Mutex
	cmd      *exec.Cmd
	stdin    io.WriteCloser
	windows  map[string]*queuedHandle
	exited   chan DialogExit
	stopping bool
}

// NewNativeDialogHost constructs a NativeDialogHost for the given executable and spec directory.
func NewNativeDialogHost(binary, directory string, logFn func(string)) *NativeDialogHost {
	if logFn == nil {
		logFn = func(string) {}
	}
	return &NativeDialogHost{
		Binary:    binary,
		Directory: directory,
		Log:       logFn,
		windows:   make(map[string]*queuedHandle),
	}
}

func (h *NativeDialogHost) ensureStartedLocked() error {
	if h.cmd != nil {
		return nil
	}
	cmd := exec.Command(h.Binary, "--host", h.Directory)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	exited := make(chan DialogExit, 1)
	h.cmd = cmd
	h.stdin = stdin
	h.exited = exited

	go func() {
		sc := bufio.NewScanner(stderr)
		sc.Buffer(make([]byte, 0, 16*1024), 1024*1024)
		for sc.Scan() {
			if txt := strings.TrimSpace(sc.Text()); txt != "" {
				h.Log(txt)
			}
		}
	}()

	stdoutDone := make(chan struct{})
	go func() {
		defer close(stdoutDone)
		sc := bufio.NewScanner(stdout)
		sc.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
		for sc.Scan() {
			line := sc.Text()
			var ev map[string]any
			if err := json.Unmarshal([]byte(line), &ev); err != nil {
				h.Log(fmt.Sprintf("invalid native host event: %s", line))
				continue
			}
			key, _ := ev["key"].(string)
			if key == "" {
				continue
			}
			h.mu.Lock()
			win := h.windows[key]
			evName, _ := ev["event"].(string)
			if win != nil && evName == "closed" {
				delete(h.windows, key)
			}
			h.mu.Unlock()
			if win == nil {
				continue
			}
			if evName == "closed" {
				errMsg, _ := ev["error"].(string)
				if errMsg != "" {
					win.finish(DialogExit{Code: 1, Err: errors.New(errMsg)})
				} else {
					win.finish(DialogExit{Code: 0})
				}
			} else {
				win.push(line)
			}
		}
	}()

	go func() {
		<-stdoutDone
		waitErr := cmd.Wait()
		code := 0
		if waitErr != nil {
			var ee *exec.ExitError
			if errors.As(waitErr, &ee) {
				code = ee.ExitCode()
			} else {
				code = 1
			}
		}
		h.mu.Lock()
		pending := make([]*queuedHandle, 0, len(h.windows))
		for k, win := range h.windows {
			pending = append(pending, win)
			delete(h.windows, k)
		}
		if h.cmd == cmd {
			h.cmd = nil
			h.stdin = nil
		}
		h.mu.Unlock()

		var winErr error
		if code != 0 {
			winErr = fmt.Errorf("native host exited %d", code)
		} else if waitErr != nil {
			winErr = waitErr
		}
		for _, win := range pending {
			win.finish(DialogExit{Code: code, Err: winErr})
		}
		exited <- DialogExit{Code: code, Err: winErr}
		close(exited)
	}()

	return nil
}

func (h *NativeDialogHost) send(msg map[string]any) {
	data, err := json.Marshal(msg)
	if err != nil {
		return
	}
	h.mu.Lock()
	stdin := h.stdin
	if stdin != nil {
		_, err = stdin.Write(append(data, '\n'))
		if err != nil {
			h.Log(fmt.Sprintf("native host input: %v", err))
		}
	}
	h.mu.Unlock()
}

// Open opens a spec file inside the shared native host window process.
func (h *NativeDialogHost) Open(specPath string) (DialogHandle, error) {
	key := filepath.Base(specPath)
	h.mu.Lock()
	if h.stopping {
		h.mu.Unlock()
		return nil, errors.New("native host is stopping")
	}
	if _, exists := h.windows[key]; exists {
		h.mu.Unlock()
		return nil, fmt.Errorf("duplicate native window %s", key)
	}
	handle := newQueuedHandle(
		func(msg map[string]any) {
			copied := make(map[string]any, len(msg)+1)
			for k, v := range msg {
				copied[k] = v
			}
			copied["key"] = key
			h.send(copied)
		},
		func() {
			h.send(map[string]any{"op": "close", "key": key})
		},
	)
	h.windows[key] = handle
	if err := h.ensureStartedLocked(); err != nil {
		delete(h.windows, key)
		h.mu.Unlock()
		handle.finish(DialogExit{Code: 1, Err: err})
		return nil, err
	}
	h.mu.Unlock()

	h.send(map[string]any{"op": "open", "path": specPath, "key": key})
	return handle, nil
}

// Stop shuts down the native host process cleanly.
func (h *NativeDialogHost) Stop() {
	h.mu.Lock()
	h.stopping = true
	exited := h.exited
	stdin := h.stdin
	h.mu.Unlock()

	if stdin == nil {
		return
	}
	h.send(map[string]any{"op": "stop"})
	h.mu.Lock()
	if h.stdin != nil {
		_ = h.stdin.Close()
		h.stdin = nil
	}
	h.mu.Unlock()
	if exited != nil {
		<-exited
	}
}

// SpawnHelperDialog spawns a standalone dialog process (custom helper or test driver).
func SpawnHelperDialog(cmdArgs []string, specPath string, logFn func(string)) DialogHandle {
	if logFn == nil {
		logFn = func(string) {}
	}
	var stdinMu sync.Mutex
	var stdin io.WriteCloser
	var cmd *exec.Cmd

	handle := newQueuedHandle(
		func(msg map[string]any) {
			data, err := json.Marshal(msg)
			if err != nil {
				return
			}
			stdinMu.Lock()
			if stdin != nil {
				if _, werr := stdin.Write(append(data, '\n')); werr != nil {
					logFn(fmt.Sprintf("dialog stdin: %v", werr))
				}
			}
			stdinMu.Unlock()
		},
		func() {
			stdinMu.Lock()
			c := cmd
			stdinMu.Unlock()
			if c != nil && c.Process != nil {
				_ = c.Process.Signal(syscall.SIGTERM)
			}
		},
	)

	if len(cmdArgs) == 0 {
		handle.finish(DialogExit{Code: 1, Err: errors.New("empty helper command")})
		return handle
	}
	argv := append(append([]string(nil), cmdArgs[1:]...), specPath)
	c := exec.Command(cmdArgs[0], argv...)
	inPipe, err := c.StdinPipe()
	if err != nil {
		handle.finish(DialogExit{Code: 1, Err: err})
		return handle
	}
	outPipe, err := c.StdoutPipe()
	if err != nil {
		handle.finish(DialogExit{Code: 1, Err: err})
		return handle
	}
	errPipe, err := c.StderrPipe()
	if err != nil {
		handle.finish(DialogExit{Code: 1, Err: err})
		return handle
	}
	if err := c.Start(); err != nil {
		logFn(fmt.Sprintf("dialog spawn に失敗: %v (argv=%s)", err, strings.Join(cmdArgs, " ")))
		handle.finish(DialogExit{Code: 1, Err: err})
		return handle
	}
	stdinMu.Lock()
	cmd = c
	stdin = inPipe
	stdinMu.Unlock()

	go func() {
		sc := bufio.NewScanner(errPipe)
		sc.Buffer(make([]byte, 0, 16*1024), 1024*1024)
		for sc.Scan() {
			if txt := strings.TrimSpace(sc.Text()); txt != "" {
				logFn(fmt.Sprintf("dialog stderr: %s", txt))
			}
		}
	}()

	outDone := make(chan struct{})
	go func() {
		defer close(outDone)
		sc := bufio.NewScanner(outPipe)
		sc.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
		for sc.Scan() {
			if txt := strings.TrimSpace(sc.Text()); txt != "" {
				handle.push(sc.Text())
			}
		}
	}()

	go func() {
		<-outDone
		werr := c.Wait()
		stdinMu.Lock()
		if stdin != nil {
			_ = stdin.Close()
			stdin = nil
		}
		stdinMu.Unlock()
		code := 0
		if werr != nil {
			var ee *exec.ExitError
			if errors.As(werr, &ee) {
				code = ee.ExitCode()
			} else {
				code = 1
			}
		}
		logFn(fmt.Sprintf("dialog が終了: code=%d err=%v", code, werr))
		handle.finish(DialogExit{Code: code, Err: werr})
	}()

	return handle
}
