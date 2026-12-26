package android

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/kazuph/ikesu/internal/bridge/core"
)

const PluginID = "kazuph.android"

// Config holds resolved paths and runtime settings for the Android bridge.
type Config struct {
	PluginID  string
	ConfigDir string
	StateDir  string
	Enabled   bool
	IkesuBin  string
	LaterDur  time.Duration
	Version   string
}

type configDisk struct {
	Enabled      *bool    `json:"enabled"`
	IkesuBin     string   `json:"ikesu_bin"`
	LaterMinutes *float64 `json:"later_minutes"`
}

// LoadConfig resolves plugin configDir/stateDir and loads config.json cleanly.
func LoadConfig(version string, getenv func(string) string) (Config, error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return Config{}, err
	}
	configDir := getenv("IKESU_PLUGIN_CONFIG_DIR")
	if configDir == "" {
		configDir = filepath.Join(home, ".config", "ikesu", "plugins", "config", PluginID)
	}
	stateDir := getenv("IKESU_PLUGIN_STATE_DIR")
	if stateDir == "" {
		stateDir = filepath.Join(home, ".local", "state", "ikesu", "plugins", PluginID)
	}

	var disk configDisk
	if raw, err := os.ReadFile(filepath.Join(configDir, "config.json")); err == nil {
		if jerr := json.Unmarshal(raw, &disk); jerr != nil {
			return Config{}, jerr
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return Config{}, err
	}

	enabled := true
	if disk.Enabled != nil {
		enabled = *disk.Enabled
	}
	bin := getenv("IKESU_BIN_PATH")
	if bin == "" {
		bin = disk.IkesuBin
	}
	if bin == "" {
		if exe, err := os.Executable(); err == nil && exe != "" {
			bin = exe
		} else {
			bin = "ikesu"
		}
	}
	laterDur := core.DefaultLaterDuration
	if disk.LaterMinutes != nil {
		if *disk.LaterMinutes < 0 {
			return Config{}, errors.New("設定値が不正です")
		}
		laterDur = time.Duration(*disk.LaterMinutes * float64(time.Minute))
	}
	return Config{
		PluginID:  PluginID,
		ConfigDir: configDir,
		StateDir:  stateDir,
		Enabled:   enabled,
		IkesuBin:  bin,
		LaterDur:  laterDur,
		Version:   version,
	}, nil
}

// MobileRuntime ties MobileHub, RelayClient, devices.json hot-reloading, and pair.sock together.
type MobileRuntime struct {
	Hub    *MobileHub
	Client *RelayClient
	Relay  RelayConfig

	stopPoll   chan struct{}
	stopSocket func()
}

// ErrRelayNotConfigured indicates that relay.json is absent.
var ErrRelayNotConfigured = errors.New("relay.json not found")

// StartMobile initializes MobileHub + RelayClient (if relay.json exists), watches devices.json, and listens on pair.sock.
func StartMobile(opts HubOptions, stateDir string, control bool, pollInterval time.Duration) (*MobileRuntime, error) {
	relay, err := LoadRelay(opts.ConfigDir)
	if err != nil {
		return nil, err
	}
	if relay == nil {
		return nil, ErrRelayNotConfigured
	}
	kp, err := LoadNoiseKey(opts.ConfigDir)
	if err != nil {
		return nil, err
	}
	opts.Relay = *relay
	opts.NoiseKey = kp

	hub, err := NewMobileHub(opts)
	if err != nil {
		return nil, err
	}
	client := NewRelayClient(*relay, opts.Log)
	client.OnOpen = hub.OnOpen
	client.OnData = hub.OnData
	client.OnClose = hub.OnClose
	client.OnReset = hub.OnReset
	hub.opts.Transport = client

	hub.ReloadDevices()
	client.Start()

	var closeSock func()
	if control && stateDir != "" {
		closeSock, err = ListenPairControl(filepath.Join(stateDir, "pair.sock"), hub)
		if err != nil && !errors.Is(err, errPairControlActive) {
			client.Stop()
			hub.Stop()
			return nil, err
		}
	}

	if pollInterval <= 0 {
		pollInterval = time.Second
	}
	stopPoll := make(chan struct{})
	devicesPath := filepath.Join(opts.ConfigDir, "devices.json")
	go func() {
		lastVer := fileVersion(devicesPath)
		ticker := time.NewTicker(pollInterval)
		defer ticker.Stop()
		for {
			select {
			case <-stopPoll:
				return
			case <-ticker.C:
				ver := fileVersion(devicesPath)
				if ver != lastVer {
					lastVer = ver
					hub.ReloadDevices()
				}
			}
		}
	}()

	return &MobileRuntime{
		Hub:        hub,
		Client:     client,
		Relay:      *relay,
		stopPoll:   stopPoll,
		stopSocket: closeSock,
	}, nil
}

func fileVersion(p string) string {
	st, err := os.Stat(p)
	if err != nil {
		return "missing"
	}
	return fmt.Sprintf("%d:%d", st.ModTime().UnixNano(), st.Size())
}

// Stop shuts down polling, control socket, relay client, and hub cleanly.
func (m *MobileRuntime) Stop() {
	if m == nil {
		return
	}
	if m.stopPoll != nil {
		close(m.stopPoll)
	}
	if m.stopSocket != nil {
		m.stopSocket()
	}
	m.Client.Stop()
	m.Hub.Stop()
}

// Run starts the long-running Android bridge daemon until ctx is cancelled.
func Run(ctx context.Context, cfg Config, logFn func(string)) error {
	if logFn == nil {
		logFn = func(msg string) { fmt.Fprintf(os.Stderr, "[android-decisions] %s\n", msg) }
	}
	relay, err := LoadRelay(cfg.ConfigDir)
	if err != nil {
		return err
	}
	if relay == nil {
		logFn("relay.json がありません。ikesu bridge android relay-setup --url <wss://…> で中継を設定してください")
		return ErrRelayNotConfigured
	}
	if err := os.MkdirAll(cfg.StateDir, 0700); err != nil {
		return err
	}
	unlock, err := core.AcquireDaemonLock(cfg.StateDir)
	if errors.Is(err, core.ErrLockHeld) {
		return nil
	}
	if err != nil {
		return err
	}
	defer unlock()

	exePath := core.ResolvedExecutable()
	realStateDir, err := filepath.EvalSymlinks(cfg.StateDir)
	if err != nil {
		realStateDir = cfg.StateDir
	}
	_ = core.WriteDaemonInfo(cfg.StateDir, core.DaemonInfo{
		PID:        os.Getpid(),
		Bridge:     "android",
		Version:    cfg.Version,
		Executable: exePath,
		StateDir:   realStateDir,
		Started:    time.Now().UnixMilli(),
	})
	defer func() {
		// Clean up only if daemon.json still points to us.
		if info, ok, _ := core.ReadDaemonInfo(cfg.StateDir); ok && info.PID == os.Getpid() {
			_ = os.Remove(core.DaemonJSONPath(cfg.StateDir))
		}
	}()

	cv := core.NewClientViews(nil)
	rich := core.NewRichService(cfg.PluginID, cfg.IkesuBin, cfg.StateDir, logFn)
	reg := NewDecisionRegistry(cfg.IkesuBin, cfg.LaterDur, rich, cv, logFn)

	runtime, err := StartMobile(HubOptions{
		ConfigDir:          cfg.ConfigDir,
		IkesuBin:           cfg.IkesuBin,
		Log:                logFn,
		Snapshot:           reg.Snapshot,
		Answer:             reg.Answer,
		Later:              reg.Later,
		Shown:              reg.Shown,
		FetchDecisionMedia: reg.FetchDecisionMedia,
		CreatedOf:          reg.CreatedOf,
	}, cfg.StateDir, true, time.Second)
	if err != nil {
		return err
	}
	defer runtime.Stop()

	reg.OnSnapshot = runtime.Hub.Publish
	reg.HasClients = func() bool { return runtime.Hub.ClientCount() > 0 }

	if err := reg.Start(ctx); err != nil {
		return err
	}
	defer reg.Stop()

	logFn(fmt.Sprintf("中継 %s につなぎます", runtime.Relay.URL))
	<-ctx.Done()
	core.LogStop(logFn, core.StopRelay)
	return nil
}
