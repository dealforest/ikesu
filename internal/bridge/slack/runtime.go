package slack

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/bridge/core"
)

// Run starts the long-running Slack decisions daemon until ctx is cancelled.
func Run(ctx context.Context, cfg Config, getenv func(string) string, logFn func(string)) error {
	if logFn == nil {
		logFn = func(msg string) {
			at := time.Now().Format("15:04:05")
			fmt.Fprintf(os.Stderr, "[slack-decisions %s] %s\n", at, msg)
		}
	}
	if ok, reason := GateCheck(cfg, ""); !ok {
		logFn(reason)
		return nil
	}
	creds := LoadCredentials(cfg, getenv)
	if creds.Token == "" || creds.Channel == "" {
		logFn("Slack 資格情報が読めません（トークンまたはチャンネルなし）。停止します。")
		return nil
	}

	if err := os.MkdirAll(cfg.StateDir, 0700); err != nil {
		return err
	}
	unlock, err := core.AcquireDaemonLock(cfg.StateDir)
	if errors.Is(err, core.ErrLockHeld) {
		logFn("同じstateのデーモンは起動済みです")
		return nil
	}
	if err != nil {
		return err
	}
	defer unlock()

	client := NewClient(creds.Token, creds.AppToken, creds.Channel, cfg.APIBase)
	client.Mention = creds.Mention

	botUserID, err := client.AuthTest(ctx)
	if err != nil {
		logFn(fmt.Sprintf("Slack auth.test に失敗: %v。停止します。", err))
		return nil
	}
	logFn(fmt.Sprintf("Slack 接続OK (bot=%s, channel=%s)", botUserID, creds.Channel))

	realStateDir, err := filepath.EvalSymlinks(cfg.StateDir)
	if err != nil {
		realStateDir = cfg.StateDir
	}
	if err := core.WriteDaemonInfo(cfg.StateDir, core.DaemonInfo{
		PID:        os.Getpid(),
		Bridge:     "slack",
		Version:    cfg.Version,
		Executable: core.ResolvedExecutable(),
		StateDir:   realStateDir,
		Started:    time.Now().UnixMilli(),
	}); err != nil {
		return err
	}
	defer func() {
		if info, ok, _ := core.ReadDaemonInfo(cfg.StateDir); ok && info.PID == os.Getpid() {
			_ = os.Remove(core.DaemonJSONPath(cfg.StateDir))
		}
	}()

	var sockFn func(context.Context, func(map[string]any))
	if cfg.SocketMode && client.AppToken != "" {
		sockFn = func(sctx context.Context, onPayload func(map[string]any)) {
			client.SocketLoop(sctx, logFn, onPayload)
		}
	} else if client.AppToken == "" {
		logFn("SLACK_APP_TOKEN なし: Socket Mode なしで履歴ポーリングだけで回答を拾います")
	}

	d := NewDaemon(DaemonOptions{
		Config:      cfg,
		Slack:       clientAPIAdapter{c: client},
		BotUserID:   botUserID,
		ClientViews: coreClientViewSource{cv: core.NewClientViews(getenv)},
		SocketLoop:  sockFn,
		PostsPath:   filepath.Join(cfg.StateDir, "posts.json"),
		Log:         logFn,
	})
	if err := d.Start(ctx); err != nil {
		return err
	}
	stopControl, ctrlErr := StartControlServer(ctx, cfg.StateDir, client, cfg, logFn)
	if ctrlErr != nil {
		logFn(fmt.Sprintf("control.sock の起動に失敗: %v（フォールバック継続）", ctrlErr))
	} else {
		defer stopControl()
	}
	logFn("watch 開始 (ikesu decision watch --all-machines)")

	<-ctx.Done()
	core.LogStop(logFn, core.StopWatch)
	d.Stop()
	core.LogStop(logFn, core.StopReached)
	return nil
}

// NotifyMessage posts a plain progress/status message to the configured Slack channel.
// Prefers the running Slack bridge daemon's control.sock so callers (such as AI agents)
// do not need access to Slack credentials.
func NotifyMessage(ctx context.Context, cfg Config, getenv func(string) string, message string) (NotifyResult, error) {
	msg := strings.TrimSpace(message)
	if msg == "" {
		return NotifyResult{}, errors.New("message is required")
	}
	if ok, reason := GateCheck(cfg, ""); !ok {
		return NotifyResult{}, errors.New(reason)
	}
	if resp, handled, err := sendControlRequest(ctx, cfg.StateDir, controlRequest{Op: "notify", Message: msg}); handled {
		if err != nil {
			return NotifyResult{}, err
		}
		if resp != nil && resp.Notify != nil {
			return *resp.Notify, nil
		}
		return NotifyResult{OK: true, Type: "message", ViaDaemon: true}, nil
	}
	creds := LoadCredentials(cfg, getenv)
	if creds.Token == "" || creds.Channel == "" {
		return NotifyResult{}, errors.New("Slack 資格情報が読めません（トークンまたはチャンネルなし）。")
	}
	client := NewClient(creds.Token, creds.AppToken, creds.Channel, cfg.APIBase)
	ts, err := client.PostMessage(ctx, msg, nil)
	if err != nil {
		return NotifyResult{}, err
	}
	return NotifyResult{
		OK:        true,
		Type:      "message",
		Channel:   creds.Channel,
		MessageTS: ts,
	}, nil
}

// DeliverFile uploads filePath to the configured Slack channel and notifies the local Sabera hub.
// Prefers the running Slack bridge daemon's control.sock so callers do not need Slack credentials.
func DeliverFile(ctx context.Context, cfg Config, getenv func(string) string, filePath, title, comment string) (UploadResult, error) {
	if ok, reason := GateCheck(cfg, ""); !ok {
		return UploadResult{}, errors.New(reason)
	}
	absPath, err := filepath.Abs(filePath)
	if err != nil {
		absPath = filePath
	}
	if resp, handled, err := sendControlRequest(ctx, cfg.StateDir, controlRequest{
		Op:       "deliver",
		FilePath: absPath,
		Title:    title,
		Comment:  comment,
	}); handled {
		if err != nil {
			return UploadResult{}, err
		}
		if resp != nil && resp.Upload != nil {
			return *resp.Upload, nil
		}
		return UploadResult{OK: true, Type: "file", Path: absPath}, nil
	}
	creds := LoadCredentials(cfg, getenv)
	if creds.Token == "" || creds.Channel == "" {
		return UploadResult{}, errors.New("Slack 資格情報が読めません（トークンまたはチャンネルなし）。")
	}
	client := NewClient(creds.Token, creds.AppToken, creds.Channel, cfg.APIBase)
	res, err := client.UploadFile(ctx, absPath, title, comment)
	if err != nil {
		return UploadResult{}, err
	}
	display := title
	if display == "" {
		display = filepath.Base(res.Path)
	}
	res.Notified = SaberaNotify(cfg.SaberaSocket, fmt.Sprintf("「%s」を Slack に送りました", display), "slack-decisions", SaberaTimeout)
	return res, nil
}

// DeliverContext resolves selected_text from IKESU_PLUGIN_CONTEXT_JSON and uploads that file.
func DeliverContext(ctx context.Context, cfg Config, getenv func(string) string) (UploadResult, error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	var ctxObj struct {
		SelectedText   string `json:"selected_text"`
		FocusedPaneCwd string `json:"focused_pane_cwd"`
		WorkspaceCwd   string `json:"workspace_cwd"`
	}
	if raw := getenv("IKESU_PLUGIN_CONTEXT_JSON"); raw != "" {
		_ = json.Unmarshal([]byte(raw), &ctxObj)
	}
	var selected string
	for _, line := range strings.Split(ctxObj.SelectedText, "\n") {
		if t := strings.TrimSpace(line); t != "" {
			selected = t
			break
		}
	}
	if selected == "" {
		return UploadResult{}, errors.New("deliver: ペインでファイルパスを選択してから呼んでください (IKESU_PLUGIN_CONTEXT_JSON.selected_text が空です)")
	}
	base := ctxObj.FocusedPaneCwd
	if base == "" {
		base = ctxObj.WorkspaceCwd
	}
	target := selected
	if !filepath.IsAbs(selected) && base != "" {
		target = filepath.Join(base, selected)
	}
	return DeliverFile(ctx, cfg, getenv, target, "", "")
}

// CheckSabera probes the configured Sabera relay socket and returns JSON-serializable state.
func CheckSabera(cfg Config) map[string]any {
	state := SaberaGlassesState(cfg.SaberaSocket, SaberaTimeout)
	var glasses any = state
	if state == "" {
		glasses = nil
	}
	return map[string]any{
		"socket":  cfg.SaberaSocket,
		"glasses": glasses,
	}
}
