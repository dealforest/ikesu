package slack

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// NotifyResult describes the output of NotifyMessage (`ikesu bridge slack notify`).
type NotifyResult struct {
	OK        bool   `json:"ok"`
	Type      string `json:"type"`
	Channel   string `json:"channel"`
	MessageTS string `json:"message_ts"`
	ViaDaemon bool   `json:"via_daemon,omitempty"`
}

type controlRequest struct {
	Op       string `json:"op"`
	Message  string `json:"message,omitempty"`
	FilePath string `json:"file_path,omitempty"`
	Title    string `json:"title,omitempty"`
	Comment  string `json:"comment,omitempty"`
}

type controlResponse struct {
	OK     bool          `json:"ok"`
	Error  string        `json:"error,omitempty"`
	Notify *NotifyResult `json:"notify,omitempty"`
	Upload *UploadResult `json:"upload,omitempty"`
}

// ControlSocketPath returns the Unix domain socket path owned by the running Slack bridge daemon.
func ControlSocketPath(stateDir string) string {
	return filepath.Join(stateDir, "control.sock")
}

// StartControlServer opens a 0600 Unix domain socket inside stateDir so CLI callers
// (`notify`, `deliver`, `deliver-context`) can delegate Slack API calls to the running
// bridge daemon without reading Slack credentials directly.
func StartControlServer(ctx context.Context, stateDir string, client *Client, cfg Config, logFn func(string)) (func(), error) {
	if stateDir == "" || client == nil {
		return func() {}, nil
	}
	sockPath := ControlSocketPath(stateDir)
	_ = os.Remove(sockPath)
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(sockPath, 0o600); err != nil {
		_ = ln.Close()
		_ = os.Remove(sockPath)
		return nil, err
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go handleControlConn(ctx, conn, client, cfg, logFn)
		}
	}()

	stop := func() {
		_ = ln.Close()
		_ = os.Remove(sockPath)
		<-done
	}
	return stop, nil
}

func handleControlConn(ctx context.Context, conn net.Conn, client *Client, cfg Config, logFn func(string)) {
	defer func() { _ = conn.Close() }()
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	line, err := bufio.NewReader(conn).ReadBytes('\n')
	if err != nil && len(line) == 0 {
		return
	}
	_ = conn.SetReadDeadline(time.Time{})

	var req controlRequest
	if err := json.Unmarshal(line, &req); err != nil {
		writeControlResponse(conn, controlResponse{OK: false, Error: "invalid request: " + err.Error()})
		return
	}

	switch req.Op {
	case "notify":
		msg := strings.TrimSpace(req.Message)
		if msg == "" {
			writeControlResponse(conn, controlResponse{OK: false, Error: "message is required"})
			return
		}
		ts, err := client.PostMessage(ctx, msg, nil)
		if err != nil {
			writeControlResponse(conn, controlResponse{OK: false, Error: err.Error()})
			return
		}
		if logFn != nil {
			logFn(fmt.Sprintf("control.sock notify 送信 (%s)", ts))
		}
		writeControlResponse(conn, controlResponse{
			OK: true,
			Notify: &NotifyResult{
				OK:        true,
				Type:      "message",
				Channel:   client.Channel,
				MessageTS: ts,
				ViaDaemon: true,
			},
		})
	case "deliver":
		if strings.TrimSpace(req.FilePath) == "" {
			writeControlResponse(conn, controlResponse{OK: false, Error: "file_path is required"})
			return
		}
		res, err := client.UploadFile(ctx, req.FilePath, req.Title, req.Comment)
		if err != nil {
			writeControlResponse(conn, controlResponse{OK: false, Error: err.Error()})
			return
		}
		display := req.Title
		if display == "" {
			display = filepath.Base(res.Path)
		}
		res.Notified = SaberaNotify(cfg.SaberaSocket, fmt.Sprintf("「%s」を Slack に送りました", display), "slack-decisions", SaberaTimeout)
		if logFn != nil {
			logFn(fmt.Sprintf("control.sock deliver 送信: %s (%s)", filepath.Base(res.Path), res.FileID))
		}
		writeControlResponse(conn, controlResponse{OK: true, Upload: &res})
	default:
		writeControlResponse(conn, controlResponse{OK: false, Error: "unknown op: " + req.Op})
	}
}

func writeControlResponse(conn net.Conn, resp controlResponse) {
	raw, err := json.Marshal(resp)
	if err != nil {
		return
	}
	_, _ = conn.Write(append(raw, '\n'))
}

// sendControlRequest attempts to send req to the running Slack bridge daemon's control.sock.
// Returns (resp, true, nil) if the daemon handled the request, (nil, false, nil) if no daemon
// socket is reachable, or (nil, true, err) if the daemon was reached and returned an error.
func sendControlRequest(ctx context.Context, stateDir string, req controlRequest) (*controlResponse, bool, error) {
	if stateDir == "" {
		return nil, false, nil
	}
	sockPath := ControlSocketPath(stateDir)
	dialer := net.Dialer{Timeout: 2 * time.Second}
	conn, err := dialer.DialContext(ctx, "unix", sockPath)
	if err != nil {
		return nil, false, nil
	}
	defer func() { _ = conn.Close() }()

	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	raw, err := json.Marshal(req)
	if err != nil {
		return nil, true, err
	}
	if _, err := conn.Write(append(raw, '\n')); err != nil {
		return nil, true, err
	}
	line, err := bufio.NewReader(conn).ReadBytes('\n')
	if err != nil && len(line) == 0 {
		return nil, true, err
	}
	var resp controlResponse
	if err := json.Unmarshal(line, &resp); err != nil {
		return nil, true, err
	}
	if !resp.OK {
		if resp.Error == "" {
			return nil, true, errors.New("slack bridge control request failed")
		}
		return nil, true, errors.New(resp.Error)
	}
	return &resp, true, nil
}
