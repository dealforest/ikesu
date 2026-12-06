package slack

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/coder/websocket"
)

var slackGetMethods = map[string]bool{
	"conversations.replies": true,
	"conversations.history": true,
	"conversations.info":    true,
	"reactions.get":         true,
	"users.info":            true,
}

// APIError represents an unsuccessful Slack Web API JSON response.
type APIError struct {
	Code    string
	Payload map[string]any
}

func (e *APIError) Error() string {
	if e.Code != "" {
		return e.Code
	}
	return "unknown_slack_error"
}

// SlackFile identifies an uploaded file attached to a Slack message.
type SlackFile struct {
	ID string `json:"id"`
}

// SlackMessage represents the subset of Slack message fields inspected by the daemon.
type SlackMessage struct {
	TS        string          `json:"ts"`
	ThreadTS  string          `json:"thread_ts,omitempty"`
	Text      string          `json:"text,omitempty"`
	User      string          `json:"user,omitempty"`
	BotID     string          `json:"bot_id,omitempty"`
	Subtype   string          `json:"subtype,omitempty"`
	Reactions []SlackReaction `json:"reactions,omitempty"`
	Files     []SlackFile     `json:"files,omitempty"`
}

// SlackReaction describes emoji reactions attached to a Slack message.
type SlackReaction struct {
	Name  string   `json:"name"`
	Users []string `json:"users"`
}

// UploadResult describes the output of UploadFile / DeliverFile.
type UploadResult struct {
	OK        bool           `json:"ok"`
	Type      string         `json:"type"`
	Channel   string         `json:"channel"`
	FileID    string         `json:"file_id"`
	MessageTS string         `json:"message_ts"`
	Path      string         `json:"path"`
	File      map[string]any `json:"file"`
	Notified  bool           `json:"notified,omitempty"`
}

// Client talks to Slack Web API and Socket Mode over HTTPS/WSS.
type Client struct {
	Token    string
	AppToken string
	Channel  string
	APIBase  string
	Mention  string

	HTTP *http.Client
}

// NewClient constructs a Slack API client with sane timeouts.
func NewClient(token, appToken, channel, apiBase string) *Client {
	if apiBase == "" {
		apiBase = "https://slack.com/api"
	}
	return &Client{
		Token:    token,
		AppToken: appToken,
		Channel:  channel,
		APIBase:  strings.TrimRight(apiBase, "/"),
		HTTP:     &http.Client{Timeout: 30 * time.Second},
	}
}

func (c *Client) httpClient() *http.Client {
	if c.HTTP != nil {
		return c.HTTP
	}
	return &http.Client{Timeout: 30 * time.Second}
}

// API calls a Slack Web API method using GET, form POST, or JSON POST as appropriate.
func (c *Client) API(ctx context.Context, method string, params map[string]any, form bool) (map[string]any, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()

	rawURL := c.APIBase + "/" + method
	u, err := url.Parse(rawURL)
	if err != nil {
		return nil, err
	}

	var req *http.Request
	if slackGetMethods[method] {
		q := u.Query()
		for k, v := range params {
			q.Set(k, fmt.Sprint(v))
		}
		u.RawQuery = q.Encode()
		req, err = http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
		if err != nil {
			return nil, err
		}
	} else if form {
		vals := url.Values{}
		for k, v := range params {
			vals.Set(k, fmt.Sprint(v))
		}
		req, err = http.NewRequestWithContext(ctx, http.MethodPost, u.String(), strings.NewReader(vals.Encode()))
		if err != nil {
			return nil, err
		}
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	} else {
		bodyBytes, merr := json.Marshal(params)
		if merr != nil {
			return nil, merr
		}
		req, err = http.NewRequestWithContext(ctx, http.MethodPost, u.String(), bytes.NewReader(bodyBytes))
		if err != nil {
			return nil, err
		}
		req.Header.Set("Content-Type", "application/json; charset=utf-8")
	}
	req.Header.Set("Authorization", "Bearer "+c.Token)

	resp, err := c.httpClient().Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 8*1024*1024))
	if err != nil {
		return nil, err
	}
	var payload map[string]any
	if err := json.Unmarshal(data, &payload); err != nil {
		return nil, err
	}
	okVal, _ := payload["ok"].(bool)
	if !okVal {
		code, _ := payload["error"].(string)
		return nil, &APIError{Code: code, Payload: payload}
	}
	return payload, nil
}

// AuthTest calls auth.test and returns the bot user ID.
func (c *Client) AuthTest(ctx context.Context) (string, error) {
	res, err := c.API(ctx, "auth.test", map[string]any{}, false)
	if err != nil {
		return "", err
	}
	uid, _ := res["user_id"].(string)
	return uid, nil
}

// PostMessage posts a message with blocks to the configured channel and returns ts.
func (c *Client) PostMessage(ctx context.Context, text string, blocks []map[string]any) (string, error) {
	res, err := c.API(ctx, "chat.postMessage", map[string]any{
		"channel": c.Channel,
		"text":    text,
		"blocks":  blocks,
	}, false)
	if err != nil {
		return "", err
	}
	ts, _ := res["ts"].(string)
	return ts, nil
}

// UpdateMessage updates an existing message by ts.
func (c *Client) UpdateMessage(ctx context.Context, ts, text string, blocks []map[string]any) error {
	_, err := c.API(ctx, "chat.update", map[string]any{
		"channel": c.Channel,
		"ts":      ts,
		"text":    text,
		"blocks":  blocks,
	}, false)
	return err
}

// DeleteMessage deletes an existing message by ts.
func (c *Client) DeleteMessage(ctx context.Context, ts string) error {
	_, err := c.API(ctx, "chat.delete", map[string]any{
		"channel": c.Channel,
		"ts":      ts,
	}, false)
	return err
}

// PostThreadReply posts a plain text reply under threadTS.
func (c *Client) PostThreadReply(ctx context.Context, threadTS, text string) (string, error) {
	res, err := c.API(ctx, "chat.postMessage", map[string]any{
		"channel":   c.Channel,
		"thread_ts": threadTS,
		"text":      text,
	}, false)
	if err != nil {
		return "", err
	}
	ts, _ := res["ts"].(string)
	return ts, nil
}

// PostThreadBlocks posts a continuation Block Kit message under threadTS.
func (c *Client) PostThreadBlocks(ctx context.Context, threadTS, text string, blocks []map[string]any) (string, error) {
	res, err := c.API(ctx, "chat.postMessage", map[string]any{
		"channel":   c.Channel,
		"thread_ts": threadTS,
		"text":      text,
		"blocks":    blocks,
	}, false)
	if err != nil {
		return "", err
	}
	ts, _ := res["ts"].(string)
	return ts, nil
}

// AddReactions best-effort adds emoji reactions to ts.
func (c *Client) AddReactions(ctx context.Context, ts string, names []string) {
	for _, name := range names {
		_, _ = c.API(ctx, "reactions.add", map[string]any{
			"channel":   c.Channel,
			"timestamp": ts,
			"name":      name,
		}, false)
	}
}

// Message fetches a single message and its reactions by exact ts.
func (c *Client) Message(ctx context.Context, ts string) (*SlackMessage, error) {
	res, err := c.API(ctx, "conversations.history", map[string]any{
		"channel":   c.Channel,
		"latest":    ts,
		"inclusive": true,
		"limit":     1,
	}, false)
	if err != nil {
		return nil, err
	}
	rawMsgs, _ := json.Marshal(res["messages"])
	var msgs []SlackMessage
	if err := json.Unmarshal(rawMsgs, &msgs); err != nil {
		return nil, err
	}
	if len(msgs) == 0 {
		return nil, nil
	}
	return &msgs[0], nil
}

// Replies fetches all messages in the thread rooted at threadTS.
func (c *Client) Replies(ctx context.Context, threadTS string) ([]SlackMessage, error) {
	res, err := c.API(ctx, "conversations.replies", map[string]any{
		"channel":   c.Channel,
		"ts":        threadTS,
		"inclusive": true,
		"limit":     100,
	}, false)
	if err != nil {
		return nil, err
	}
	raw, exists := res["messages"]
	if !exists || raw == nil {
		return nil, errors.New("Slack の返信履歴が不正です")
	}
	rawBytes, err := json.Marshal(raw)
	if err != nil {
		return nil, err
	}
	var msgs []SlackMessage
	if err := json.Unmarshal(rawBytes, &msgs); err != nil {
		return nil, errors.New("Slack の返信履歴が不正です")
	}
	return msgs, nil
}

// OpenSocketURL exchanges the app-level token for a transient Socket Mode WebSocket URL.
func (c *Client) OpenSocketURL(ctx context.Context) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.APIBase+"/apps.connections.open", nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("Authorization", "Bearer "+c.AppToken)

	resp, err := c.httpClient().Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 1024*1024))
	if err != nil {
		return "", err
	}
	var parsed struct {
		OK    bool   `json:"ok"`
		URL   string `json:"url"`
		Error string `json:"error"`
	}
	if err := json.Unmarshal(data, &parsed); err != nil {
		return "", err
	}
	if !parsed.OK || parsed.URL == "" {
		msg := parsed.Error
		if msg == "" {
			msg = "socket_mode_open_failed"
		}
		return "", errors.New(msg)
	}
	return parsed.URL, nil
}

// UploadFile uploads filePath using Slack's external upload flow (with optional preceding comment).
func (c *Client) UploadFile(ctx context.Context, filePath, title, comment string) (UploadResult, error) {
	return c.UploadFileToThread(ctx, filePath, title, comment, "")
}

// UploadFileToThread uploads filePath and optionally attaches it to threadTS.
func (c *Client) UploadFileToThread(ctx context.Context, filePath, title, comment, threadTS string) (UploadResult, error) {
	resolved, err := filepath.Abs(filePath)
	if err != nil {
		resolved = filePath
	}
	data, err := os.ReadFile(resolved)
	if err != nil {
		if os.IsNotExist(err) {
			return UploadResult{}, fmt.Errorf("file not found: %s", resolved)
		}
		return UploadResult{}, err
	}
	fileName := filepath.Base(resolved)
	fileTitle := title
	if fileTitle == "" {
		fileTitle = fileName
	}

	messageTS := ""
	if strings.TrimSpace(comment) != "" {
		ts, err := c.PostMessage(ctx, comment, nil)
		if err != nil {
			return UploadResult{}, err
		}
		messageTS = ts
	}

	meta, err := c.API(ctx, "files.getUploadURLExternal", map[string]any{
		"filename": fileName,
		"length":   strconv.Itoa(len(data)),
	}, true)
	if err != nil {
		return UploadResult{}, err
	}
	uploadURL, _ := meta["upload_url"].(string)
	fileID, _ := meta["file_id"].(string)
	if uploadURL == "" || fileID == "" {
		return UploadResult{}, errors.New("files.getUploadURLExternal returned incomplete metadata")
	}

	// Five minutes, and longer for a large video (about 1 MB/s at worst).
	uploadTimeout := max(300*time.Second, time.Duration((len(data)+999_999)/1_000_000)*time.Second)
	upCtx, cancel := context.WithTimeout(ctx, uploadTimeout)
	defer cancel()
	upReq, err := http.NewRequestWithContext(upCtx, http.MethodPost, uploadURL, bytes.NewReader(data))
	if err != nil {
		return UploadResult{}, err
	}
	upClient := c.httpClient()
	if upClient.Timeout > 0 && upClient.Timeout < uploadTimeout {
		cloned := *upClient
		cloned.Timeout = uploadTimeout
		upClient = &cloned
	}
	upResp, err := upClient.Do(upReq)
	if err != nil {
		return UploadResult{}, err
	}
	_ = upResp.Body.Close()
	if upResp.StatusCode < 200 || upResp.StatusCode >= 300 {
		return UploadResult{}, fmt.Errorf("binary upload failed: %d", upResp.StatusCode)
	}

	completeParams := map[string]any{
		"files":      []map[string]string{{"id": fileID, "title": fileTitle}},
		"channel_id": c.Channel,
	}
	if threadTS != "" {
		completeParams["thread_ts"] = threadTS
	}
	completed, err := c.API(ctx, "files.completeUploadExternal", completeParams, false)
	if err != nil {
		return UploadResult{}, err
	}
	var firstFile map[string]any
	if files, ok := completed["files"].([]any); ok && len(files) > 0 {
		if m, ok := files[0].(map[string]any); ok {
			firstFile = m
		}
	}
	return UploadResult{
		OK:        true,
		Type:      "file",
		Channel:   c.Channel,
		FileID:    fileID,
		MessageTS: messageTS,
		Path:      resolved,
		File:      firstFile,
	}, nil
}

// SocketLoop maintains the Slack Socket Mode connection until ctx is cancelled.
func (c *Client) SocketLoop(ctx context.Context, logFn func(string), onPayload func(map[string]any)) {
	if logFn == nil {
		logFn = func(string) {}
	}
	for {
		if ctx.Err() != nil {
			return
		}
		wsURL, err := c.OpenSocketURL(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			logFn(fmt.Sprintf("Socket Mode URL の取得に失敗: %v", err))
			select {
			case <-ctx.Done():
				return
			case <-time.After(time.Second):
			}
			continue
		}
		c.runSocketOnce(ctx, wsURL, onPayload)
		if ctx.Err() != nil {
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(time.Second):
		}
	}
}

func (c *Client) runSocketOnce(ctx context.Context, wsURL string, onPayload func(map[string]any)) {
	conn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		return
	}
	defer conn.CloseNow()

	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		var env struct {
			EnvelopeID string         `json:"envelope_id"`
			Type       string         `json:"type"`
			Payload    map[string]any `json:"payload"`
		}
		if json.Unmarshal(data, &env) != nil {
			continue
		}
		if env.EnvelopeID != "" {
			ack, _ := json.Marshal(map[string]string{"envelope_id": env.EnvelopeID})
			_ = conn.Write(ctx, websocket.MessageText, ack)
		}
		if env.Type == "disconnect" {
			_ = conn.Close(websocket.StatusNormalClosure, "")
			return
		}
		if env.Payload != nil && onPayload != nil {
			go onPayload(env.Payload)
		}
	}
}

// IsTransportError reports whether an error looks like a transient HTTP/network failure eligible for retry.
func IsTransportError(err error) bool {
	if err == nil {
		return false
	}
	var apiErr *APIError
	return !errors.As(err, &apiErr)
}
