package client

import (
	"bytes"
	"testing"

	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
)

func TestDeliverDesktopRoutesByDesktopAppEnv(t *testing.T) {
	origWriter := desktopAppOSCWriter
	origDeliver := desktopDeliverFunc
	t.Cleanup(func() {
		desktopAppOSCWriter = origWriter
		desktopDeliverFunc = origDeliver
	})

	var oscBuf bytes.Buffer
	desktopAppOSCWriter = &oscBuf
	cliCalls := 0
	desktopDeliverFunc = func(n endpoint.Notification, c config.Config, session, machine string, warn func(error)) error {
		cliCalls++
		return nil
	}

	n := endpoint.Notification{Title: "127 work;demo", Body: "done\nnow", Kind: "finished"}

	// 1. Inside ikesu.app (IKESU_DESKTOP_APP=1): emit OSC 777 and skip CLI OS notification.
	t.Setenv("IKESU_DESKTOP_APP", "1")
	deliverDesktop(n, config.Config{}, "default", "", nil)
	if cliCalls != 0 {
		t.Fatalf("expected 0 CLI desktop deliveries inside ikesu.app, got %d", cliCalls)
	}
	wantOSC := "\x1b]777;notify;127 work demo;done now\x07"
	if oscBuf.String() != wantOSC {
		t.Fatalf("OSC 777 = %q, want %q", oscBuf.String(), wantOSC)
	}

	// 1b. With TargetPaneID (and optional remote machine): embed metadata prefix for Ikesu.app click-to-focus.
	oscBuf.Reset()
	nLocal := n
	nLocal.TargetPaneID = "p5"
	deliverDesktop(nLocal, config.Config{}, "default", "", nil)
	if got, want := oscBuf.String(), "\x1b]777;notify;[ikesu:pane=p5] 127 work demo;done now\x07"; got != want {
		t.Fatalf("local pane OSC 777 = %q, want %q", got, want)
	}
	oscBuf.Reset()
	deliverDesktop(nLocal, config.Config{}, "default", "mini", nil)
	if got, want := oscBuf.String(), "\x1b]777;notify;[ikesu:pane=p5,machine=mini] 127 work demo;done now\x07"; got != want {
		t.Fatalf("remote pane OSC 777 = %q, want %q", got, want)
	}

	// 2. Inside ikesu.app with toast_delivery=terminal (non-SystemToast): skip duplicate OSC.
	oscBuf.Reset()
	var termCfg config.Config
	termCfg.UI.Toast.Delivery = string(config.ToastTerminal)
	deliverDesktop(n, termCfg, "default", "", nil)
	if oscBuf.Len() != 0 || cliCalls != 0 {
		t.Fatalf("expected no duplicate OSC or CLI delivery, osc=%q cli=%d", oscBuf.String(), cliCalls)
	}

	// 3. Normal terminal ikesu (IKESU_DESKTOP_APP unset): use CLI desktop delivery, no OSC 777.
	t.Setenv("IKESU_DESKTOP_APP", "")
	oscBuf.Reset()
	deliverDesktop(n, config.Config{}, "default", "", nil)
	if cliCalls != 1 {
		t.Fatalf("expected 1 CLI desktop delivery in terminal mode, got %d", cliCalls)
	}
	if oscBuf.Len() != 0 {
		t.Fatalf("unexpected OSC output in terminal mode: %q", oscBuf.String())
	}
}
