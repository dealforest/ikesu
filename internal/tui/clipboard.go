package tui

import (
	"encoding/base64"
	"fmt"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/platform"
)

// SSH copies travel to the viewing terminal. Local macOS copies use the
// pasteboard when available; an unavailable pasteboard falls back to OSC 52.
func (a *App) writeClipboard(text string) error {
	if platform.UseLocalPasteboard() && platform.WritePasteboard(text) == nil {
		return nil
	}
	return a.writeOSC52(text)
}

func (a *App) writeSelectionClipboard(text string) error {
	if viewer := a.viewerContext; viewer != nil && viewer.copySelection != nil {
		viewer.copySelection(text)
		return nil
	}
	return a.writeClipboard(text)
}

func (a *App) writeLinkClipboard(text string) error {
	if a.viewerContext != nil {
		return a.writeOSC52(text)
	}
	return a.writeClipboard(text)
}

func (a *App) writeOSC52(text string) error {
	_, err := fmt.Fprintf(a.out, "\x1b]52;c;%s\a", base64.StdEncoding.EncodeToString([]byte(text)))
	return err
}

func (a *App) copiedText(text string) {
	lines := strings.Count(strings.TrimRight(text, "\n"), "\n") + 1
	unit := "lines"
	if lines == 1 {
		unit = "line"
	}
	a.copied = fmt.Sprintf("Copied %d %s", lines, unit)
	a.copiedAt = time.Now()
	a.dirty = true
}
