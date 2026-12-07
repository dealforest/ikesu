package cli

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/signal"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"time"

	"golang.org/x/term"

	"github.com/kazuph/ikesu/internal/bridge/android"
	"github.com/kazuph/ikesu/internal/bridge/core"
	"github.com/kazuph/ikesu/internal/bridge/macdialog"
	"github.com/kazuph/ikesu/internal/bridge/slack"
)

const bridgeUsage = `Usage: ikesu bridge <android|mac-dialog|slack> ...

Android:
  ikesu bridge android <ensure|run|relay-setup|pair|devices|revoke> [options]

Subcommands (android):
  ensure       Start the Android bridge via 'ikesu run' if not running (macOS)
  run          Run the Android bridge daemon in the foreground (macOS)
  relay-setup  Create relay.json (--url <wss://...> [--key <base64url>] [--force])
  pair         Display pairing QR code and confirm 6-digit SAS code (--name <pc> [--permissions ...])
  devices      List paired devices, or 'devices add --name ... --noise ... --operate ...'
  revoke       Revoke a paired device by ID (<device-id>)

Mac Dialog:
  ikesu bridge mac-dialog <ensure|run>

Slack:
  ikesu bridge slack <ensure|run|deliver|deliver-context|check-sabera>
`

const macDialogBridgeUsage = `Usage: ikesu bridge mac-dialog <ensure|run>

Subcommands:
  ensure       Start the Mac dialog bridge via 'ikesu run' if not running (macOS)
  run          Run the Mac dialog bridge daemon in the foreground (macOS)
`

const slackBridgeUsage = `Usage: ikesu bridge slack <ensure|run|notify|deliver|deliver-context|check-sabera>

Decision messages do not automatically upload local files by default.
React with :outbox_tray: on Slack to upload on demand, pass --attach to
'ikesu decision ask', or set "attach_local_media": true in config.json
(or SLACK_DECISIONS_ATTACH_LOCAL_MEDIA=1).
When the bridge daemon is running, notify / deliver delegate via control.sock
so callers do not need direct access to Slack credentials.

Subcommands:
  ensure           Start the Slack bridge via 'ikesu run' if not running
  run              Run the Slack bridge daemon in the foreground
  notify           Post a progress/status message to Slack (<message> | --message M)
  deliver          Upload a file to Slack and notify Sabera (<file> [--title T] [--comment C])
  deliver-context  Upload selected file path from IKESU_PLUGIN_CONTEXT_JSON.selected_text
  check-sabera     Probe ~/.sabera-relay.sock for Sabera glasses connection state
`

func (r *runner) bridgeCLI(args []string) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" || args[0] == "-h" {
		fmt.Fprint(r.out(), bridgeUsage)
		return 0
	}
	switch args[0] {
	case "android":
		return r.bridgeAndroidCLI(args[1:])
	case "mac-dialog":
		return r.bridgeMacDialogCLI(args[1:])
	case "slack":
		return r.bridgeSlackCLI(args[1:])
	default:
		return usageErr(r, fmt.Sprintf("unknown bridge target: %s\n%s", args[0], bridgeUsage))
	}
}

func (r *runner) bridgeSlackCLI(args []string) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" || args[0] == "-h" {
		fmt.Fprint(r.out(), slackBridgeUsage)
		return 0
	}
	cfg, err := slack.LoadConfig(r.o.Version, r.o.getenv)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	logFn := func(msg string) {
		at := time.Now().Format("15:04:05")
		fmt.Fprintf(r.errOut(), "[slack-decisions %s] %s\n", at, msg)
	}
	switch args[0] {
	case "check-sabera":
		raw, err := json.Marshal(slack.CheckSabera(cfg))
		if err != nil {
			fmt.Fprintln(r.errOut(), err)
			return 1
		}
		fmt.Fprintln(r.out(), string(raw))
		return 0
	case "ensure":
		if ok, reason := slack.GateCheck(cfg, ""); !ok {
			logFn(reason)
			return 0
		}
		var extraEnv []string
		for _, key := range []string{
			"SLACK_DECISIONS_CONFIG",
			"SLACK_DECISIONS_ENABLED",
			"SLACK_DECISIONS_POST_DELAY_MS",
			"SLACK_DECISIONS_POLL_INTERVAL_MS",
			"SLACK_DECISIONS_SABERA_SOCK",
			"SLACK_DECISIONS_API_BASE",
			"SLACK_DECISIONS_ALLOWED_USER",
			"SLACK_DECISIONS_CHANNEL",
			"SLACK_DECISIONS_MENTION",
			"SLACK_DECISIONS_SOCKET_MODE",
			"SLACK_DECISIONS_ATTACH_LOCAL_MEDIA",
			"SLACK_DECISIONS_NO_KEYCHAIN",
			"SLACK_DECISIONS_NO_PASS",
		} {
			if v := r.o.getenv(key); v != "" {
				extraEnv = append(extraEnv, key+"="+v)
			}
		}
		if err := core.EnsureDaemon(core.EnsureOptions{
			BridgeName: "slack",
			Label:      slack.RunLabel,
			IkesuBin:   cfg.IkesuBin,
			ConfigDir:  cfg.ConfigDir,
			StateDir:   cfg.StateDir,
			ExtraEnv:   extraEnv,
			Getenv:     r.o.getenv,
			Log:        logFn,
		}); err != nil {
			fmt.Fprintln(r.errOut(), err)
			return 1
		}
		return 0
	case "run":
		ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
		defer stop()
		if err := slack.Run(ctx, cfg, r.o.getenv, logFn); err != nil {
			fmt.Fprintln(r.errOut(), err)
			return 1
		}
		return 0
	case "notify":
		flags, _, pos, perr := parseOptionFlags(args[1:])
		if perr != nil {
			return usageErr(r, perr.Error())
		}
		message := flags["message"]
		if message == "" && len(pos) > 0 {
			message = strings.Join(pos, " ")
		}
		if strings.TrimSpace(message) == "" {
			return usageErr(r, slackBridgeUsage)
		}
		if ok, reason := slack.GateCheck(cfg, ""); !ok {
			logFn(reason)
			return 0
		}
		res, nerr := slack.NotifyMessage(context.Background(), cfg, r.o.getenv, message)
		if nerr != nil {
			fmt.Fprintf(r.errOut(), "notify に失敗: %v\n", nerr)
			return 1
		}
		raw, _ := json.MarshalIndent(res, "", "  ")
		fmt.Fprintln(r.out(), string(raw))
		return 0
	case "deliver":
		flags, _, pos, perr := parseOptionFlags(args[1:])
		if perr != nil {
			return usageErr(r, perr.Error())
		}
		if len(pos) != 1 || pos[0] == "" {
			return usageErr(r, slackBridgeUsage)
		}
		if ok, reason := slack.GateCheck(cfg, ""); !ok {
			logFn(reason)
			return 0
		}
		res, derr := slack.DeliverFile(context.Background(), cfg, r.o.getenv, pos[0], flags["title"], flags["comment"])
		if derr != nil {
			fmt.Fprintf(r.errOut(), "deliver に失敗: %v\n", derr)
			return 1
		}
		raw, _ := json.MarshalIndent(res, "", "  ")
		fmt.Fprintln(r.out(), string(raw))
		return 0
	case "deliver-context":
		if ok, reason := slack.GateCheck(cfg, ""); !ok {
			logFn(reason)
			return 0
		}
		res, derr := slack.DeliverContext(context.Background(), cfg, r.o.getenv)
		if derr != nil {
			fmt.Fprintf(r.errOut(), "deliver に失敗: %v\n", derr)
			return 1
		}
		raw, _ := json.MarshalIndent(res, "", "  ")
		fmt.Fprintln(r.out(), string(raw))
		return 0
	default:
		return usageErr(r, slackBridgeUsage)
	}
}

func (r *runner) bridgeMacDialogCLI(args []string) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" || args[0] == "-h" {
		fmt.Fprint(r.out(), macDialogBridgeUsage)
		return 0
	}
	cfg, err := macdialog.LoadConfig(r.o.Version, r.o.getenv)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	logFn := func(msg string) {
		fmt.Fprintf(r.errOut(), "[mac-dialog-decisions] %s\n", msg)
	}
	switch args[0] {
	case "ensure":
		if runtime.GOOS != "darwin" {
			fmt.Fprintln(r.errOut(), "mac-dialog bridge は macOS 専用です")
			return 1
		}
		if !cfg.Enabled {
			logFn("設定で無効化されています (enabled=false)")
			return 0
		}
		var extraEnv []string
		for _, key := range []string{
			"MAC_DIALOG_CONFIG",
			"MAC_DIALOG_APP_PATH",
			"MAC_DIALOG_HELPER_CMD",
			"MAC_DIALOG_PRESENT_DELAY_MS",
			"MAC_DIALOG_LATER_MS",
			"MAC_DIALOG_ENABLED",
		} {
			if v := r.o.getenv(key); v != "" {
				extraEnv = append(extraEnv, key+"="+v)
			}
		}
		if err := core.EnsureDaemon(core.EnsureOptions{
			BridgeName: "mac-dialog",
			Label:      macdialog.RunLabel,
			IkesuBin:   cfg.IkesuBin,
			ConfigDir:  cfg.ConfigDir,
			StateDir:   cfg.StateDir,
			ExtraEnv:   extraEnv,
			Getenv:     r.o.getenv,
			Log:        logFn,
		}); err != nil {
			fmt.Fprintln(r.errOut(), err)
			return 1
		}
		return 0
	case "run":
		if runtime.GOOS != "darwin" {
			fmt.Fprintln(r.errOut(), "mac-dialog bridge は macOS 専用です")
			return 1
		}
		if !cfg.Enabled {
			logFn("設定で無効化されています (enabled=false)")
			return 0
		}
		ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
		defer stop()
		if err := macdialog.Run(ctx, cfg, logFn); err != nil {
			fmt.Fprintln(r.errOut(), err)
			return 1
		}
		return 0
	default:
		return usageErr(r, macDialogBridgeUsage)
	}
}

func (r *runner) bridgeAndroidCLI(args []string) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" || args[0] == "-h" {
		fmt.Fprint(r.out(), bridgeUsage)
		return 0
	}
	cfg, err := android.LoadConfig(r.o.Version, r.o.getenv)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	logFn := func(msg string) {
		fmt.Fprintf(r.errOut(), "[android-decisions] %s\n", msg)
	}

	mode := args[0]
	rest := args[1:]
	switch mode {
	case "relay-setup":
		return r.bridgeAndroidRelaySetup(cfg, rest)
	case "devices":
		return r.bridgeAndroidDevices(cfg, rest)
	case "revoke":
		return r.bridgeAndroidRevoke(cfg, rest)
	case "pair":
		return r.bridgeAndroidPair(cfg, rest, logFn)
	case "ensure":
		if runtime.GOOS != "darwin" {
			fmt.Fprintln(r.errOut(), "bridge は macOS 専用です")
			return 1
		}
		if !cfg.Enabled {
			logFn("設定で無効化されています")
			return 0
		}
		if err := ensureAndroidBridgeDaemon(cfg, r.o.getenv, logFn); err != nil {
			fmt.Fprintln(r.errOut(), err)
			return 1
		}
		return 0
	case "run":
		if runtime.GOOS != "darwin" {
			fmt.Fprintln(r.errOut(), "bridge は macOS 専用です")
			return 1
		}
		if !cfg.Enabled {
			logFn("設定で無効化されています")
			return 0
		}
		ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
		defer stop()
		if err := android.Run(ctx, cfg, logFn); err != nil {
			fmt.Fprintln(r.errOut(), err)
			return 1
		}
		return 0
	default:
		return usageErr(r, bridgeUsage)
	}
}

func ensureAndroidBridgeDaemon(cfg android.Config, getenv func(string) string, logFn func(string)) error {
	relay, err := android.LoadRelay(cfg.ConfigDir)
	if err != nil {
		logFn(fmt.Sprintf("relay.json を読めません: %v", err))
		return nil
	}
	if relay == nil {
		logFn("relay.json がありません。ikesu bridge android relay-setup --url <wss://…> で中継を設定してください")
		return nil
	}
	return core.EnsureDaemon(core.EnsureOptions{
		BridgeName: "android",
		Label:      "android-decisions",
		IkesuBin:   cfg.IkesuBin,
		ConfigDir:  cfg.ConfigDir,
		StateDir:   cfg.StateDir,
		Getenv:     getenv,
		Log:        logFn,
	})
}

func parseOptionFlags(args []string) (flags map[string]string, bools map[string]bool, pos []string, err error) {
	flags = make(map[string]string)
	bools = make(map[string]bool)
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if !strings.HasPrefix(arg, "--") {
			pos = append(pos, arg)
			continue
		}
		k, v, hasEq := strings.Cut(arg[2:], "=")
		if k == "force" {
			bools[k] = true
			continue
		}
		if !hasEq {
			if i+1 >= len(args) {
				return nil, nil, nil, fmt.Errorf("missing value for --%s", k)
			}
			i++
			v = args[i]
		}
		flags[k] = v
	}
	return flags, bools, pos, nil
}

func (r *runner) bridgeAndroidRelaySetup(cfg android.Config, args []string) int {
	flags, bools, _, err := parseOptionFlags(args)
	if err != nil {
		return usageErr(r, err.Error())
	}
	rawURL := flags["url"]
	if rawURL == "" {
		return usageErr(r, "usage: ikesu bridge android relay-setup --url <wss://…> [--key <base64url 32バイト>] [--force]")
	}
	existing, err := android.LoadRelay(cfg.ConfigDir)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	if existing != nil && !bools["force"] {
		fmt.Fprintln(r.errOut(), "relay.json はすでにあります。作り直すと登録済みの端末がつながらなくなります（上書きは --force）")
		return 1
	}
	var keyBytes []byte
	keyText := flags["key"]
	if keyText == "" {
		keyText = r.o.getenv("RELAY_KEY")
	}
	if keyText != "" {
		keyBytes, err = android.DecodeB64u(keyText, 32)
		if err != nil {
			fmt.Fprintln(r.errOut(), err)
			return 1
		}
	}
	saved, err := android.SaveRelay(cfg.ConfigDir, rawURL, "", keyBytes)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	fmt.Fprintf(r.out(), "relay.json を書きました。\n部屋 ID: %s\nRELAY_KEY: %s\n中継の Worker に同じ値を入れてください:\n  printf '%%s' '%s' | npx wrangler secret put RELAY_KEY\n",
		saved.Room, android.EncodeB64u(saved.RelayKey), android.EncodeB64u(saved.RelayKey))
	return 0
}

func (r *runner) bridgeAndroidDevices(cfg android.Config, args []string) int {
	if len(args) > 0 && args[0] == "add" {
		flags, _, _, err := parseOptionFlags(args[1:])
		if err != nil {
			return usageErr(r, err.Error())
		}
		var perms []string
		if p := flags["permissions"]; p != "" {
			for _, item := range strings.Split(p, ",") {
				if item != "" {
					perms = append(perms, item)
				}
			}
		}
		res, err := android.AddDeviceByHand(cfg.ConfigDir, flags["name"], flags["noise"], flags["operate"], flags["pc-name"], perms)
		if err != nil {
			fmt.Fprintln(r.errOut(), err)
			return 1
		}
		fmt.Fprintf(r.errOut(), "登録したスマホの鍵の指紋: %s（アプリの「鍵を作る」に出る指紋と同じか確かめてください）\nこの PC の鍵の指紋: %s\n",
			res.DeviceFingerprint, res.BridgeFingerprint)
		fmt.Fprintln(r.out(), res.Link)
		return 0
	}
	list, err := android.LoadDevices(cfg.ConfigDir)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	if len(list) == 0 {
		fmt.Fprintln(r.out(), "登録済みの端末はありません")
		return 0
	}
	for _, dev := range list {
		fmt.Fprintf(r.out(), "%s\t%s\t%s\t%s\n", dev.Device, dev.Name, strings.Join(dev.Permissions, ","), dev.Created)
	}
	return 0
}

func (r *runner) bridgeAndroidRevoke(cfg android.Config, args []string) int {
	if len(args) != 1 || args[0] == "" {
		return usageErr(r, "usage: ikesu bridge android revoke <device>")
	}
	ok, err := android.RevokeDevice(cfg.ConfigDir, args[0])
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	if !ok {
		fmt.Fprintln(r.errOut(), "その端末 ID は登録されていません")
		return 1
	}
	fmt.Fprintln(r.out(), "外しました。run 中の bridge は再起動なしでその端末の接続を切ります")
	return 0
}

func (r *runner) bridgeAndroidPair(cfg android.Config, args []string, logFn func(string)) int {
	flags, _, _, err := parseOptionFlags(args)
	if err != nil {
		return usageErr(r, err.Error())
	}
	name := flags["name"]
	if name == "" {
		return usageErr(r, "usage: ikesu bridge android pair --name <PC の名前> [--permissions notify,answer,screen,input]")
	}
	perms := append([]string(nil), android.Permissions...)
	if rawPerms, hasPerms := flags["permissions"]; hasPerms {
		perms = nil
		for _, item := range strings.Split(rawPerms, ",") {
			if item != "" {
				if !slices.Contains(android.Permissions, item) {
					fmt.Fprintf(r.errOut(), "権限は %s から選んでください\n", strings.Join(android.Permissions, ","))
					return 1
				}
				perms = append(perms, item)
			}
		}
	}

	releaseLock, err := android.AcquirePairLock(cfg.StateDir)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	defer releaseLock()

	sess, err := android.RemotePairSession(cfg.StateDir)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	var runtime *android.MobileRuntime
	if sess == nil {
		runtime, err = android.StartMobile(android.HubOptions{
			ConfigDir: cfg.ConfigDir,
			IkesuBin:  cfg.IkesuBin,
			Log:       logFn,
		}, cfg.StateDir, false, time.Second)
		if err != nil {
			fmt.Fprintln(r.errOut(), err)
			return 1
		}
		if runtime == nil {
			fmt.Fprintln(r.errOut(), "relay.json がありません。先に relay-setup --url <wss://…> を実行してください")
			return 1
		}
		defer runtime.Stop()
		logFn("run 中の bridge が見つからないため、この端末で一時的に中継へつなぎます")
		hub := runtime.Hub
		var hookID int64
		sess = &android.PairSession{
			Start: func(pcName string, p []string) (string, error) {
				pr, perr := hub.StartPairing(pcName, p)
				if perr != nil {
					return "", perr
				}
				return pr.QR(), nil
			},
			Confirm: func(code string) (string, bool, error) {
				dev, active, cerr := hub.ConfirmPairing(code)
				if cerr != nil || dev == nil {
					return "", active, cerr
				}
				return dev.Device, active, nil
			},
			OnCandidate: func(fn func(string)) {
				hookID = hub.SetCandidateHook(hub.CurrentPairing(), func(c *android.PairingCandidate) {
					fn(c.Name)
				})
			},
			OnClose: func(func()) {},
			Cancel: func() {
				if hookID != 0 {
					hub.ClearCandidateHook(hookID)
				}
				hub.ClosePairing()
			},
			Close: func() {},
		}
	}
	defer sess.Close()

	qr, err := sess.Start(name, perms)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	defer sess.Cancel()

	kp, err := android.LoadNoiseKey(cfg.ConfigDir)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	qrArt, err := android.SmallQRString(qr)
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	if ok, code := waitQRDisplayFit(r, qrArt); !ok {
		return code
	}

	fmt.Fprintf(r.out(), "%s\n", strings.TrimRight(qrArt, "\n"))
	fmt.Fprintf(r.out(), "この PC の鍵の指紋: %s\n", android.Fingerprint(kp.PublicKey))
	fmt.Fprintln(r.out(), "アプリで QR を読み、鍵の指紋を照合してください。\n5分以内にアプリに出た6桁を入力してください。")

	sess.OnCandidate(func(candName string) {
		fmt.Fprintf(r.out(), "\n候補が接続しました（%s）\n", candName)
	})

	abortCh := make(chan string, 2)
	sess.OnClose(func() {
		select {
		case abortCh <- "常駐の bridge との接続が切れました。もう一度 pair を実行してください":
		default:
		}
	})

	expTimer := time.AfterFunc(android.PairTTL, func() {
		select {
		case abortCh <- "この QR の期限が切れました。もう一度 pair を実行してください":
		default:
		}
	})
	defer expTimer.Stop()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	defer signal.Stop(sigCh)

	lineCh := make(chan string, 1)
	go func() {
		reader := bufio.NewReader(os.Stdin)
		for {
			fmt.Fprint(r.out(), "6桁: ")
			line, rerr := reader.ReadString('\n')
			if rerr != nil {
				close(lineCh)
				return
			}
			lineCh <- strings.TrimSpace(line)
		}
	}()

	for {
		select {
		case s := <-sigCh:
			if s == syscall.SIGINT {
				return 130
			}
			return 143
		case msg := <-abortCh:
			fmt.Fprintln(r.errOut(), msg)
			return 1
		case code, open := <-lineCh:
			if !open {
				return 1
			}
			devID, active, cerr := sess.Confirm(code)
			if cerr != nil {
				fmt.Fprintf(r.errOut(), "登録に失敗しました: %v\n", cerr)
				return 1
			}
			if devID != "" {
				fmt.Fprintf(r.out(), "登録しました（端末 ID %s）\n", devID)
				return 0
			}
			if !active {
				fmt.Fprintln(r.out(), "この QR は無効になりました。もう一度 pair を実行してください")
				return 1
			}
			fmt.Fprintln(r.out(), "一致しません")
		}
	}
}

func waitQRDisplayFit(r *runner, qrArt string) (bool, int) {
	if !term.IsTerminal(int(os.Stdout.Fd())) {
		return true, 0
	}
	lines := strings.Split(strings.TrimRight(qrArt, "\n"), "\n")
	needCols := 0
	for _, l := range lines {
		if n := len([]rune(l)); n > needCols {
			needCols = n
		}
	}
	needCols += 2
	needRows := len(lines) + 4
	fits := func() bool {
		w, h, err := term.GetSize(int(os.Stdout.Fd()))
		return err != nil || (w >= needCols && h >= needRows)
	}
	if fits() {
		return true, 0
	}
	w, h, _ := term.GetSize(int(os.Stdout.Fd()))
	fmt.Fprintf(r.out(), "画面が小さいため QR 全体が収まりません（現在 %d×%d / 必要 %d×%d）。ウィンドウを広げると自動で QR を表示します（中止: Ctrl-C）\n", w, h, needCols, needRows)

	winch := make(chan os.Signal, 2)
	signal.Notify(winch, syscall.SIGWINCH)
	defer signal.Stop(winch)
	sig := make(chan os.Signal, 2)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sig)

	deadline := time.NewTimer(270 * time.Second)
	defer deadline.Stop()
	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()

	for {
		if fits() {
			fmt.Fprint(r.out(), "\x1b[2J\x1b[H")
			return true, 0
		}
		select {
		case <-winch:
		case <-ticker.C:
		case <-sig:
			return false, 130
		case <-deadline.C:
			fmt.Fprintln(r.errOut(), "画面の拡大待ちの間に QR の有効期限が切れました。もう一度ペアリングを実行してください。")
			return false, 1
		}
	}
}
