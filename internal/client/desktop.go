package client

import (
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/notify"
)

var (
	desktopAppOSCWriter io.Writer = os.Stdout
	desktopDeliverFunc            = func(n endpoint.Notification, c config.Config, session, machine string, warn func(error)) error {
		return (notify.Desktop{Warn: warn}).Deliver(n, c, session, machine)
	}
)

func sanitizeOSC777Part(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		if r == ';' || r < 0x20 || r == 0x7f {
			b.WriteByte(' ')
			continue
		}
		b.WriteRune(r)
	}
	return strings.TrimSpace(b.String())
}

// warn receives delivery failures, including ones reported later by the
// notification command. A nil warn writes to stderr.
func deliverDesktop(n endpoint.Notification, c config.Config, session, machine string, warn func(error)) {
	if os.Getenv("IKESU_DESKTOP_APP") == "1" {
		// Inside ikesu.app, delegate desktop notification to the host app via OSC 777
		// instead of invoking terminal-notifier/osascript from the CLI (which would duplicate
		// notifications). If toast_delivery=terminal already emitted OSC 9, skip duplicate OSC.
		if !n.SystemToast && c.ToastDelivery() == config.ToastTerminal {
			return
		}
		title := sanitizeOSC777Part(n.Title)
		body := sanitizeOSC777Part(n.Body)
		if title == "" {
			title = "ikesu"
		}
		if paneID := sanitizeOSC777Part(n.TargetPaneID); paneID != "" {
			meta := "pane=" + paneID
			if m := sanitizeOSC777Part(machine); m != "" && m != "local" {
				meta += ",machine=" + m
			}
			title = "[ikesu:" + meta + "] " + title
		}
		_, _ = fmt.Fprintf(desktopAppOSCWriter, "\x1b]777;notify;%s;%s\x07", title, body)
		return
	}
	if warn == nil {
		warn = func(err error) { fmt.Fprintln(os.Stderr, "ikesu: notification:", err) }
	}
	if err := desktopDeliverFunc(n, c, session, machine, warn); err != nil {
		warn(err)
	}
}
