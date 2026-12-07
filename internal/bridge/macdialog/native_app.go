package macdialog

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/childenv"
)

// DeveloperIDRequirement matches the exact Team/CN codesign requirement used by mac-dialog-decisions.mjs.
const DeveloperIDRequirement = `=anchor apple generic and certificate leaf[subject.OU] = "67M8FDFZ28" and certificate leaf[subject.CN] = "Developer ID Application: KAZUHIRO HOMMA (67M8FDFZ28)"`

// VerifySignedApp verifies a signed IkesuDecisionDialog.app bundle with codesign --verify --deep --strict.
func VerifySignedApp(ctx context.Context, appPath string) error {
	cmd := exec.CommandContext(ctx, "codesign", "--verify", "--deep", "--strict", "-R", DeveloperIDRequirement, appPath)
	out, err := cmd.CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if msg == "" {
			msg = err.Error()
		}
		return fmt.Errorf("codesign 検証失敗 (%s): %s", appPath, msg)
	}
	return nil
}

func appExecutablePath(appPath string) string {
	return filepath.Join(appPath, "Contents", "MacOS", "ikesu-decision-dialog")
}

func isExecutableFile(p string) bool {
	info, err := os.Stat(p)
	return err == nil && !info.IsDir() && info.Mode().Perm()&0111 != 0
}

func verifyReleaseDir(ctx context.Context, root string, requireChannel bool) (binPath, appVer string, err error) {
	appPath := filepath.Join(root, "IkesuDecisionDialog.app")
	if requireChannel {
		ch, cerr := os.ReadFile(filepath.Join(root, "CHANNEL"))
		if cerr != nil || strings.TrimSpace(string(ch)) != "release" {
			return "", "", errors.New("release CHANNEL is missing or invalid")
		}
	}
	if err := VerifySignedApp(ctx, appPath); err != nil {
		return "", "", err
	}
	exe := appExecutablePath(appPath)
	if !isExecutableFile(exe) {
		return "", "", fmt.Errorf("実行可能ファイルが見つかりません: %s", exe)
	}
	if verBytes, verr := os.ReadFile(filepath.Join(root, "VERSION")); verr == nil {
		appVer = strings.TrimSpace(string(verBytes))
	}
	return exe, appVer, nil
}

// ResolveNativeDialog locates and verifies the signed IkesuDecisionDialog.app binary (or compiles dev Swift sources).
func ResolveNativeDialog(ctx context.Context, cfg Config, logFn func(string)) (binPath, appRoot, appVersion string, err error) {
	if len(cfg.HelperCmd) > 0 {
		return "", "", cfg.Version, nil
	}
	if logFn == nil {
		logFn = func(string) {}
	}

	// 1. Explicit app path (when configured via env or config.json).
	if cfg.AppPath != "" {
		appPath := cfg.AppPath
		if strings.HasSuffix(appPath, "ikesu-decision-dialog") {
			appPath = filepath.Dir(filepath.Dir(filepath.Dir(appPath)))
		}
		if err := VerifySignedApp(ctx, appPath); err != nil {
			return "", "", "", err
		}
		exe := appExecutablePath(appPath)
		if !isExecutableFile(exe) {
			return "", "", "", fmt.Errorf("実行可能ファイルが見つかりません: %s", exe)
		}
		root := filepath.Dir(appPath)
		if verBytes, verr := os.ReadFile(filepath.Join(root, "VERSION")); verr == nil {
			appVersion = strings.TrimSpace(string(verBytes))
		}
		logFn(fmt.Sprintf("署名済み配布パネルを起動します: %s", exe))
		return exe, root, appVersion, nil
	}

	home, err := os.UserHomeDir()
	if err == nil {
		// 2. Installed mac-dialog-decisions release under ~/.local/share/ikesu/mac-dialog-decisions/<current-version>.
		shareBase := filepath.Join(home, ".local", "share", "ikesu", "mac-dialog-decisions")
		if curBytes, rerr := os.ReadFile(filepath.Join(shareBase, "current-version")); rerr == nil {
			curVer := strings.TrimSpace(string(curBytes))
			if curVer != "" && !strings.Contains(curVer, "/") && !strings.Contains(curVer, "..") {
				candidateRoot := filepath.Join(shareBase, curVer)
				if exe, ver, verr := verifyReleaseDir(ctx, candidateRoot, true); verr == nil {
					logFn(fmt.Sprintf("署名済み配布パネルを起動します: %s", exe))
					return exe, candidateRoot, ver, nil
				} else {
					logFn(fmt.Sprintf("配布パネル (%s) の検証に失敗: %v", curVer, verr))
				}
			}
		}
	}

	// 3. Registered plugin directory (release bundle OR local swiftc dev sources).
	if cfg.IkesuBin != "" {
		if regRoot := registeredPluginRoot(ctx, cfg.IkesuBin, cfg.PluginID); regRoot != "" {
			channelPath := filepath.Join(regRoot, "CHANNEL")
			appPath := filepath.Join(regRoot, "IkesuDecisionDialog.app")
			_, chErr := os.Stat(channelPath)
			_, appErr := os.Stat(appPath)
			if chErr == nil || appErr == nil {
				exe, ver, verr := verifyReleaseDir(ctx, regRoot, true)
				if verr != nil {
					return "", "", "", fmt.Errorf("配布パネルの検証に失敗（swiftc へは戻りません）: %w", verr)
				}
				logFn(fmt.Sprintf("署名済み配布パネルを起動します: %s", exe))
				return exe, regRoot, ver, nil
			}
			if _, serr := os.Stat(filepath.Join(regRoot, "dialog.swift")); serr == nil {
				exe, berr := buildDevNativeDialog(ctx, regRoot, cfg.StateDir, logFn)
				if berr != nil {
					return "", "", "", berr
				}
				return exe, regRoot, cfg.Version, nil
			}
		}
	}

	return "", "", "", errors.New("署名済み IkesuDecisionDialog.app が見つかりません（'ikesu mac-dialog install' で導入してください）")
}

func registeredPluginRoot(ctx context.Context, ikesuBin, pluginID string) string {
	cmd := childenv.CommandContext(ctx, ikesuBin, "plugin", "list", "--json")
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	var payload struct {
		Result struct {
			Plugins []struct {
				PluginID     string `json:"plugin_id"`
				Enabled      bool   `json:"enabled"`
				ManifestPath string `json:"manifest_path"`
			} `json:"plugins"`
		} `json:"result"`
	}
	if err := json.Unmarshal(out, &payload); err != nil {
		return ""
	}
	for _, p := range payload.Result.Plugins {
		if p.PluginID == pluginID && p.Enabled && p.ManifestPath != "" {
			return filepath.Dir(p.ManifestPath)
		}
	}
	return ""
}

func buildDevNativeDialog(ctx context.Context, sourceDir, stateDir string, logFn func(string)) (string, error) {
	logFn("開発用パネルを使用します (swiftc)")
	names := []string{"dialog.swift", "inbox.swift", "main.swift", "host.swift", "preview.swift", "unicode-width.swift"}
	h := sha256.New()
	sources := make([]string, 0, len(names))
	for _, name := range names {
		p := filepath.Join(sourceDir, name)
		data, err := os.ReadFile(p)
		if err != nil {
			return "", fmt.Errorf("開発用 Swift ソースを読めません (%s): %w", p, err)
		}
		h.Write(data)
		sources = append(sources, p)
	}
	sum := hex.EncodeToString(h.Sum(nil))[:12]
	binary := filepath.Join(stateDir, "bin", "ikesu-decision-dialog-"+sum)
	if isExecutableFile(binary) {
		return binary, nil
	}
	if err := os.MkdirAll(filepath.Dir(binary), 0700); err != nil {
		return "", err
	}
	tmp := fmt.Sprintf("%s.tmp-%d", binary, os.Getpid())
	logFn("ダイアログをビルドします (swiftc、初回は1〜2分かかります)")
	args := append([]string{"-O"}, sources...)
	args = append(args, "-o", tmp)
	buildCtx, cancel := context.WithTimeout(ctx, 10*time.Minute)
	defer cancel()
	cmd := exec.CommandContext(buildCtx, "swiftc", args...)
	env := make([]string, 0, len(os.Environ()))
	for _, e := range os.Environ() {
		if !strings.HasPrefix(e, "DEVELOPER_DIR=") {
			env = append(env, e)
		}
	}
	cmd.Env = env
	out, err := cmd.CombinedOutput()
	if err != nil {
		_ = os.Remove(tmp)
		msg := strings.TrimSpace(string(out))
		if len(msg) > 2000 {
			msg = msg[:2000]
		}
		return "", fmt.Errorf("ダイアログのビルドに失敗: %w (%s)", err, msg)
	}
	if err := os.Rename(tmp, binary); err != nil {
		_ = os.Remove(tmp)
		return "", err
	}
	logFn(fmt.Sprintf("ダイアログをビルドしました: %s", binary))
	return binary, nil
}

// ValidateImageInfo validates an attachment file with native dialog --image-info when available.
func ValidateImageInfo(ctx context.Context, nativeBin, filePath string) error {
	if nativeBin == "" {
		return nil
	}
	cmd := exec.CommandContext(ctx, nativeBin, "--image-info", filePath)
	out, err := cmd.CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if msg == "" {
			msg = err.Error()
		}
		return errors.New(msg)
	}
	return nil
}
