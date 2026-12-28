package api

import (
	"fmt"
	"net/url"
	"path/filepath"
	"strings"
)

const (
	MethodBrowserOpen   = "browser.open"
	MethodBrowserClose  = "browser.close"
	MethodBrowserSync   = "browser.sync"
	MethodBrowserSide   = "browser.side"
	MethodBrowserURL    = "browser.url"
	MethodBrowserReload = "browser.reload"
	MethodBrowserStatus = "browser.status"
)

// NormalizeBrowserURL validates and normalizes user/AI browser targets.
// Loopback hosts (localhost, 127.0.0.1, ::1) without a scheme default to http://;
// all other schemeless hosts default to https://; absolute paths become file:// URLs.
func NormalizeBrowserURL(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	lower := strings.ToLower(trimmed)
	if strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://") {
		u, err := url.Parse(trimmed)
		if err != nil || strings.TrimSpace(u.Hostname()) == "" {
			return "", fmt.Errorf("invalid URL %q: host is required", raw)
		}
		return trimmed, nil
	}
	if strings.HasPrefix(lower, "file://") {
		u, err := url.Parse(trimmed)
		if err != nil || u.Path == "" {
			return "", fmt.Errorf("invalid file URL %q: path is required", raw)
		}
		return trimmed, nil
	}
	if strings.HasPrefix(trimmed, "/") {
		return (&url.URL{Scheme: "file", Path: filepath.Clean(trimmed)}).String(), nil
	}
	probe, err := url.Parse("http://" + trimmed)
	if err != nil || strings.TrimSpace(probe.Hostname()) == "" {
		return "", fmt.Errorf("invalid URL %q: host is required", raw)
	}
	host := strings.ToLower(probe.Hostname())
	if host == "localhost" || host == "127.0.0.1" || host == "::1" {
		return "http://" + trimmed, nil
	}
	out := "https://" + trimmed
	u, err := url.Parse(out)
	if err != nil || strings.TrimSpace(u.Hostname()) == "" {
		return "", fmt.Errorf("invalid URL %q: host is required", raw)
	}
	return out, nil
}

type BrowserState struct {
	// Open belongs to WorkspaceID. WorkspaceOpen has every space a command
	// named. The others count as open: taking them as closed would let side or
	// reload close a pane the app shows but this server has not heard about.
	Open          bool              `json:"open"`
	WorkspaceOpen map[string]bool   `json:"workspace_open,omitempty"`
	Side          string            `json:"side"`
	URL           string            `json:"url"`
	WorkspaceID   string            `json:"workspace_id,omitempty"`
	WorkspaceURLs map[string]string `json:"workspace_urls,omitempty"`
	ReloadSeq     uint64            `json:"reload_seq"`
	Revision      uint64            `json:"revision"`
	UpdatedAt     string            `json:"updated_at,omitempty"`
}

type BrowserCommandParams struct {
	Open        *bool  `json:"open,omitempty"` // browser.sync only
	URL         string `json:"url,omitempty"`
	Side        string `json:"side,omitempty"`
	WorkspaceID string `json:"workspace_id,omitempty"`
	Global      bool   `json:"global,omitempty"`
}

type BrowserStatusResult struct {
	Type    string       `json:"type"`
	Browser BrowserState `json:"browser"`
}

type BrowserEvent struct {
	Type    string       `json:"type"`
	Action  string       `json:"action"`
	Browser BrowserState `json:"browser"`
}
