// Package slack implements the pure-Go Slack approval bridge daemon and artifact uploader.
package slack

import (
	"encoding/json"
	"errors"
	"hash/fnv"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/bridge/core"
)

const (
	PluginID                  = "kazuph.slack-decisions"
	RunLabel                  = "slack-decisions"
	Responder                 = "slack"
	ReactionGrace             = 15 * time.Second
	DefaultPostDelay          = 180 * time.Second
	DefaultPollInterval       = 5 * time.Second
	NotifyReloadInterval      = 60 * time.Second
	SaberaTimeout             = 3 * time.Second
	AnswerRetryInterval       = 15 * time.Second
	AnswerRetryLimit          = 120
	PostRetryInterval         = 60 * time.Second
	PostMutationAttempts      = 3
	StalePostMaxAge           = 7 * 24 * time.Hour
	RecreateReuseMin          = 60 * time.Second
	RecreateReuseMargin       = 30 * time.Second
	DefaultRemotePostDelay    = 3 * time.Second
	RemotePostJitterMax       = 2 * time.Second
	RecentMessagesLimit       = 30
	ExternalPostCheckInterval = 60 * time.Second
)

// Config holds resolved settings and paths for the Slack bridge.
type Config struct {
	PluginID           string
	ConfigDir          string
	ConfigPath         string
	StateDir           string
	Enabled            bool
	PostDelay          time.Duration
	PollInterval       time.Duration
	SaberaSocket       string
	APIBase            string
	AllowedUser        string
	SlackChannel       string
	Mention            string
	SocketMode         bool
	AttachLocalMedia   bool
	CredentialEnvFiles []string
	NoKeychain         bool
	NoPass             bool
	IkesuBin           string
	Version            string

	// Test/tuning overrides (zero uses defaults above).
	RecreateReuseDuration time.Duration
	AnswerRetryInterval   time.Duration
	PostRetryInterval     time.Duration
	PostMutationAttempts  int
	PostMutationRetry     time.Duration
	ReconcileDelay        time.Duration
	RemotePostDelay       time.Duration
}

// Credentials holds resolved Slack tokens and destination channel.
type Credentials struct {
	Token    string
	Channel  string
	AppToken string
	Mention  string
}

type configDisk struct {
	Enabled             *bool    `json:"enabled"`
	PostDelayMS         *float64 `json:"post_delay_ms"`
	PollIntervalMS      *float64 `json:"poll_interval_ms"`
	SaberaSocket        string   `json:"sabera_socket"`
	SlackAPIBase        string   `json:"slack_api_base"`
	AllowedUser         string   `json:"allowed_user"`
	SlackChannel        string   `json:"slack_channel"`
	Mention             *string  `json:"mention"`
	SocketMode          *bool    `json:"socket_mode"`
	AttachLocalMedia    *bool    `json:"attach_local_media"`
	CredentialsEnvFiles []string `json:"credentials_env_files"`
	NoKeychain          bool     `json:"no_keychain"`
	NoPass              bool     `json:"no_pass"`
	IkesuBin            string   `json:"ikesu_bin"`
}

func defaultCredentialEnvFiles(home string) []string {
	return []string{
		filepath.Join(home, "dotfiles", "claude", "hooks", ".env"),
		filepath.Join(home, ".claude", "hooks", ".env"),
		filepath.Join(home, ".config", "claude-slack", "credentials"),
	}
}

// LoadConfig loads slack-decisions configuration from disk and environment variables.
func LoadConfig(version string, getenv func(string) string) (Config, error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	home := getenv("HOME")
	if home == "" {
		var err error
		home, err = os.UserHomeDir()
		if err != nil {
			return Config{}, err
		}
	}
	configDir := getenv("IKESU_PLUGIN_CONFIG_DIR")
	if configDir == "" {
		configDir = filepath.Join(home, ".config", "ikesu", "plugins", "config", PluginID)
	}
	configPath := getenv("SLACK_DECISIONS_CONFIG")
	if configPath == "" {
		configPath = filepath.Join(configDir, "config.json")
	}

	var disk configDisk
	if raw, err := os.ReadFile(configPath); err == nil {
		if jerr := json.Unmarshal(raw, &disk); jerr != nil {
			return Config{}, jerr
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return Config{}, err
	}

	stateDir := getenv("SLACK_DECISIONS_STATE_DIR")
	if stateDir == "" {
		stateDir = getenv("IKESU_PLUGIN_STATE_DIR")
	}
	if stateDir == "" {
		stateDir = filepath.Join(home, ".local", "state", "ikesu", "plugins", PluginID)
	}

	enabled := true
	if disk.Enabled != nil {
		enabled = *disk.Enabled
	}
	if v := getenv("SLACK_DECISIONS_ENABLED"); v != "" {
		if v == "0" || strings.EqualFold(v, "false") {
			enabled = false
		} else if v == "1" || strings.EqualFold(v, "true") {
			enabled = true
		}
	}

	postDelay := DefaultPostDelay
	if v := getenv("SLACK_DECISIONS_POST_DELAY_MS"); v != "" {
		if parsed, err := strconv.ParseFloat(v, 64); err == nil && parsed >= 0 {
			postDelay = time.Duration(parsed * float64(time.Millisecond))
		}
	} else if disk.PostDelayMS != nil && *disk.PostDelayMS >= 0 {
		postDelay = time.Duration(*disk.PostDelayMS * float64(time.Millisecond))
	}

	pollInterval := DefaultPollInterval
	if v := getenv("SLACK_DECISIONS_POLL_INTERVAL_MS"); v != "" {
		if parsed, err := strconv.ParseFloat(v, 64); err == nil && parsed >= 0 {
			pollInterval = time.Duration(parsed * float64(time.Millisecond))
		}
	} else if disk.PollIntervalMS != nil && *disk.PollIntervalMS >= 0 {
		pollInterval = time.Duration(*disk.PollIntervalMS * float64(time.Millisecond))
	}

	saberaSocket := firstNonEmpty(getenv("SLACK_DECISIONS_SABERA_SOCK"), disk.SaberaSocket, filepath.Join(home, ".sabera-relay.sock"))
	apiBase := firstNonEmpty(getenv("SLACK_DECISIONS_API_BASE"), disk.SlackAPIBase, "https://slack.com/api")
	allowedUser := strings.TrimSpace(firstNonEmpty(getenv("SLACK_DECISIONS_ALLOWED_USER"), disk.AllowedUser))
	slackChannel := firstNonEmpty(getenv("SLACK_DECISIONS_CHANNEL"), disk.SlackChannel)
	mention := ""
	if disk.Mention != nil {
		mention = *disk.Mention
	}
	if v := getenv("SLACK_DECISIONS_MENTION"); v != "" {
		mention = v
	}

	socketMode := true
	if disk.SocketMode != nil {
		socketMode = *disk.SocketMode
	}
	if v := getenv("SLACK_DECISIONS_SOCKET_MODE"); v != "" {
		if v == "0" || strings.EqualFold(v, "false") {
			socketMode = false
		} else if v == "1" || strings.EqualFold(v, "true") {
			socketMode = true
		}
	}

	attachLocalMedia := false
	if disk.AttachLocalMedia != nil {
		attachLocalMedia = *disk.AttachLocalMedia
	}
	if v := getenv("SLACK_DECISIONS_ATTACH_LOCAL_MEDIA"); v != "" {
		if v == "0" || strings.EqualFold(v, "false") {
			attachLocalMedia = false
		} else if v == "1" || strings.EqualFold(v, "true") {
			attachLocalMedia = true
		}
	}

	var envFiles []string
	if len(disk.CredentialsEnvFiles) > 0 {
		for _, p := range disk.CredentialsEnvFiles {
			if strings.HasPrefix(p, "~/") {
				p = filepath.Join(home, p[2:])
			} else if p == "~" {
				p = home
			}
			envFiles = append(envFiles, p)
		}
	} else {
		envFiles = defaultCredentialEnvFiles(home)
	}

	noKeychain := getenv("SLACK_DECISIONS_NO_KEYCHAIN") == "1" || disk.NoKeychain
	noPass := getenv("SLACK_DECISIONS_NO_PASS") == "1" || disk.NoPass
	ikesuBin := resolveIkesuBin(firstNonEmpty(getenv("IKESU_BIN_PATH"), disk.IkesuBin), home, getenv)

	return Config{
		PluginID:           PluginID,
		ConfigDir:          configDir,
		ConfigPath:         configPath,
		StateDir:           stateDir,
		Enabled:            enabled,
		PostDelay:          postDelay,
		PollInterval:       pollInterval,
		SaberaSocket:       saberaSocket,
		APIBase:            strings.TrimRight(apiBase, "/"),
		AllowedUser:        allowedUser,
		SlackChannel:       slackChannel,
		Mention:            mention,
		SocketMode:         socketMode,
		AttachLocalMedia:   attachLocalMedia,
		CredentialEnvFiles: envFiles,
		NoKeychain:         noKeychain,
		NoPass:             noPass,
		IkesuBin:           ikesuBin,
		Version:            version,
		RemotePostDelay:    defaultRemotePostDelay(),
	}, nil
}

// defaultRemotePostDelay staggers remote-machine Slack posts behind the origin host
// (and across multiple remote watchers via a deterministic host hash) so only one
// daemon posts when several machines share the same Slack channel.
func defaultRemotePostDelay() time.Duration {
	host, err := os.Hostname()
	if err != nil || host == "" {
		return DefaultRemotePostDelay
	}
	h := fnv.New32a()
	if _, err := h.Write([]byte(host)); err != nil {
		return DefaultRemotePostDelay
	}
	jitterMS := int64(h.Sum32()) % RemotePostJitterMax.Milliseconds()
	return DefaultRemotePostDelay + time.Duration(jitterMS)*time.Millisecond
}

func resolveIkesuBin(configured, home string, getenv func(string) string) string {
	if configured != "" && configured != "ikesu" {
		if _, err := os.Stat(configured); err == nil {
			return configured
		}
	}
	var candidates []string
	for _, dir := range filepath.SplitList(getenv("PATH")) {
		if dir != "" {
			candidates = append(candidates, filepath.Join(dir, "ikesu"))
		}
	}
	candidates = append(candidates, "/opt/homebrew/bin/ikesu", filepath.Join(home, ".local", "bin", "ikesu"))
	for _, c := range candidates {
		if info, err := os.Stat(c); err == nil && !info.IsDir() {
			return c
		}
	}
	return core.ResolvedExecutable()
}

// ParseEnvFile parses KEY=VALUE lines from an env credentials file without touching process env.
func ParseEnvFile(path string) map[string]string {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	out := make(map[string]string)
	for _, rawLine := range strings.Split(string(raw), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") || !strings.Contains(line, "=") {
			continue
		}
		k, v, _ := strings.Cut(line, "=")
		v = strings.TrimSpace(v)
		v = strings.Trim(v, `"'`)
		out[strings.TrimSpace(k)] = v
	}
	return out
}

func keychainValue(service string) string {
	out, err := exec.Command("security", "find-generic-password", "-w", "-a", "claude-slack", "-s", service).Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func passValue(entry string) string {
	out, err := exec.Command("pass", "show", entry).Output()
	if err != nil {
		return ""
	}
	first, _, _ := strings.Cut(string(out), "\n")
	return strings.TrimSpace(first)
}

// LoadCredentials resolves Slack tokens using the exact lookup hierarchy of slack-decisions.mjs.
func LoadCredentials(cfg Config, getenv func(string) string) Credentials {
	if getenv == nil {
		getenv = os.Getenv
	}
	token := getenv("SLACK_BOT_TOKEN")
	channel := firstNonEmpty(getenv("SLACK_CHANNEL"), getenv("SLACK_CHANNEL_ID"))
	appToken := getenv("SLACK_APP_TOKEN")
	mention := cfg.Mention

	for _, filePath := range cfg.CredentialEnvFiles {
		parsed := ParseEnvFile(filePath)
		if token == "" {
			token = parsed["SLACK_BOT_TOKEN"]
		}
		if channel == "" {
			channel = firstNonEmpty(parsed["SLACK_CHANNEL"], parsed["SLACK_CHANNEL_ID"])
		}
		if appToken == "" {
			appToken = parsed["SLACK_APP_TOKEN"]
		}
		if mention == "" {
			mention = firstNonEmpty(parsed["SLACK_APPROVAL_MENTION"], parsed["SLACK_DECISIONS_MENTION"])
		}
	}

	if !cfg.NoKeychain {
		if token == "" {
			token = keychainValue("SLACK_BOT_TOKEN")
		}
		if channel == "" {
			channel = firstNonEmpty(keychainValue("SLACK_CHANNEL"), keychainValue("SLACK_CHANNEL_ID"))
		}
		if appToken == "" {
			appToken = keychainValue("SLACK_APP_TOKEN")
		}
	}
	if !cfg.NoPass {
		if token == "" {
			token = passValue("claude/slack-bot-token")
		}
		if channel == "" {
			channel = passValue("claude/slack-channel")
		}
		if appToken == "" {
			appToken = passValue("claude/slack-app-token")
		}
	}
	if cfg.SlackChannel != "" {
		channel = cfg.SlackChannel
	}
	return Credentials{
		Token:    token,
		Channel:  channel,
		AppToken: appToken,
		Mention:  mention,
	}
}

// GateCheck enforces enabled and allowed_user checks before starting or sending Slack messages.
func GateCheck(cfg Config, username string) (bool, string) {
	if !cfg.Enabled {
		return false, "設定で無効化されています (enabled=false)"
	}
	allowed := strings.TrimSpace(cfg.AllowedUser)
	if allowed != "" {
		if username == "" {
			if u, err := user.Current(); err == nil {
				username = u.Username
			}
		}
		if username != allowed {
			return false, "このマシンでは Slack 送信をしません (whoami=" + username + "; 許可: " + allowed + ")"
		}
	}
	return true, ""
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}
