package guard

import (
	"fmt"
	"os"
	"path/filepath"
)

type Transfer struct {
	Root, Pane, Bin, MarkerPath, Executable, Active string
	Config                                          Config
	ConfigDisabled                                  bool
	Meta                                            Marker
	Injected, Prompt                                bool
	Mode, Unsupported, Issue                        string
	Native                                          executableIdentity
}

func (a *Assets) Transfer() Transfer {
	a.mu.Lock()
	defer a.mu.Unlock()
	return Transfer{Root: a.Root, Pane: a.Pane, Bin: a.Bin, MarkerPath: a.MarkerPath, Executable: a.Executable, Active: a.active, Config: a.Config, ConfigDisabled: !a.Config.Active(), Meta: a.meta, Injected: a.injected, Prompt: a.prompt, Mode: a.mode, Unsupported: a.unsupported, Issue: a.issue, Native: a.native}
}
func Import(t Transfer) *Assets {
	if t.ConfigDisabled && t.Config.Enabled == nil {
		off := false
		t.Config.Enabled = &off
	}
	a := &Assets{Root: t.Root, Pane: t.Pane, Bin: t.Bin, MarkerPath: t.MarkerPath, Executable: t.Executable, native: t.Native, active: t.Active, Config: t.Config, meta: t.Meta, injected: t.Injected, prompt: t.Prompt, mode: t.Mode, unsupported: t.Unsupported, issue: t.Issue}
	a.publishIssue()
	return a
}

// RebindSocket preserves the marker location inherited by an existing shell.
// Publication is atomic; a failed handoff can restore the old endpoint.
func (a *Assets) RebindSocket(socket string) error {
	_, err := a.RebindSocketWithCheckpoint(socket)
	return err
}

// RebindSocketWithCheckpoint captures the pre-rebind checkpoint and rebinds
// the socket under a single lock, returning the checkpoint so callers can
// roll back already-rebound panes if a later pane fails.
func (a *Assets) RebindSocketWithCheckpoint(socket string) (*RuntimeCheckpoint, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	defer a.refreshChanges()
	if !filepath.IsAbs(socket) {
		const msg = "引き継ぎ先のソケットは絶対パスで指定してください"
		if err := a.setIssue(msg); err != nil {
			return nil, err
		}
		return nil, fmt.Errorf("%s", msg)
	}
	checkpoint, err := a.checkpointLocked()
	if err != nil {
		return nil, err
	}
	// Disabled and never-injected panes must remain free of guard assets.
	if !a.injected || !a.Config.Active() {
		a.meta.Socket = socket
		return checkpoint, nil
	}
	if err := a.rebindSocket(checkpoint, socket); err != nil {
		return nil, err
	}
	return checkpoint, nil
}

func (a *Assets) rebindSocket(checkpoint *RuntimeCheckpoint, socket string) (err error) {
	defer func() {
		if err != nil {
			if restore := a.restoreCheckpointLocked(checkpoint); restore != nil {
				err = fmt.Errorf("%w; guard rollback failed: %w", err, restore)
			}
		}
	}()
	agent := a.active
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	a.Executable = exe
	info, err := os.Stat(exe)
	if err != nil {
		return err
	}
	a.native, err = executableFileIdentity(info)
	if err != nil {
		return err
	}
	a.meta.Socket, a.active = socket, ""
	if err = a.publishRuntime(); err != nil {
		return err
	}
	if agent == "" {
		return nil
	}
	if err := a.syncWithRuntime(agent, true); err != nil {
		return err
	}
	if a.issue != "" || !a.intact() {
		return fmt.Errorf("guard generation could not be rebound: %s", a.issue)
	}
	return nil
}
