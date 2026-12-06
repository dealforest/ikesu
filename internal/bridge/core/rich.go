package core

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"html"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/kazuph/ikesu/internal/api"
)

const (
	// RichUserAgent matches mac-dialog-decisions/rich.mjs.
	RichUserAgent = "ikesu-mac-dialog (+https://github.com/kazuph/ikesu)"

	RichMaxCards          = 3
	RichMaxImages         = 4
	RichImageBytes        = 10 * 1024 * 1024
	RichPageBytes         = 2 * 1024 * 1024
	RichMaxRedirects      = 3
	RichFetchTimeout      = 5 * time.Second
	RichAttachmentBytes   = 20 * 1024 * 1024
	RichRetentionDuration = 7 * 24 * time.Hour
)

var (
	videoExtRe = regexp.MustCompile(`(?i)\.(mp4|mov|m4v|webm|ogv|ogg)$`)
	imageExtRe = regexp.MustCompile(`(?i)\.(png|jpe?g|gif|webp)$`)
	pageExtRe  = regexp.MustCompile(`(?i)\.html?$`)

	visibleURLRe   = regexp.MustCompile(`https?://[^\s<>"'` + "`" + `「」『』]+`)
	backtickSpanRe = regexp.MustCompile("`([^`\n]+)`")
	mdLinkRe       = regexp.MustCompile(`!?\[[^\]\n]*\]\(\s*(?:<([^>\n]+)>|([^\s)]+))(?:\s+["'][^"'\n]*["'])?\s*\)`)
	wholeMediaRe   = regexp.MustCompile(`(?i)^(?:(?:画像|スクショ|添付画像|動画|HTML|ページ|資料)[:：]\s*)?(/.*\.(?:png|jpe?g|gif|webp|mp4|mov|m4v|webm|ogv|ogg|html?))\s*$`)
	quotedMediaRe  = regexp.MustCompile(`(?i)["'「<](/[^"'」>\n]+\.(?:png|jpe?g|gif|webp|mp4|mov|m4v|webm|ogv|ogg|html?))["'」>]`)
	bareMediaRe    = regexp.MustCompile(`(?i)(/[^\s<>"'` + "`" + `「」()\[\]（）【】、。，,]+\.(?:png|jpe?g|gif|webp|mp4|mov|m4v|webm|ogv|ogg|html?))`)
)

// IsVideoPath reports whether value has a supported video extension.
func IsVideoPath(value string) bool {
	if u, err := url.Parse(value); err == nil && u.Scheme != "" {
		return videoExtRe.MatchString(u.Path)
	}
	return videoExtRe.MatchString(value)
}

// IsImagePath reports whether value has a supported image extension.
func IsImagePath(value string) bool {
	if u, err := url.Parse(value); err == nil && u.Scheme != "" {
		return imageExtRe.MatchString(u.Path)
	}
	return imageExtRe.MatchString(value)
}

// IsLocalPagePath reports whether value is an absolute local .html/.htm path.
func IsLocalPagePath(value string) bool {
	return strings.HasPrefix(value, "/") && pageExtRe.MatchString(value)
}

var (
	displayBodyLabel    = `(?:[-*・•]\s+)?(?:[^\/:：` + "`" + `\n。、]{1,12}[:：]|【[^】\n]{1,12}】)?\s*`
	displayBodyPlainRe  = regexp.MustCompile(`^\s*` + displayBodyLabel + `(?:` + "`" + `(/[^` + "`" + `]+)` + "`" + `|"(/[^"]+)"|「(/[^」]+)」|<(/[^>]+)>|(/.*?))\s*$`)
	displayBodyMDRe     = regexp.MustCompile(`^\s*` + displayBodyLabel + `!?\[[^\]]*\]\(\s*(?:<(/[^>]+)>|(/[^\s)]+))(?:\s+["'][^"']*["'])?\s*\)\s*$`)
	displayBodyBlanksRe = regexp.MustCompile(`\n{3,}`)
)

// DisplayBody returns body with standalone lines naming a listed local media file omitted.
// The original decision body is unchanged; inline paths and http(s) links stay as written.
func DisplayBody(body string, sources []string) string {
	local := make(map[string]bool, len(sources))
	for _, s := range sources {
		if strings.HasPrefix(s, "/") {
			local[s] = true
		}
	}
	if len(local) == 0 {
		return body
	}
	lines := strings.Split(body, "\n")
	kept := make([]string, 0, len(lines))
	removed := false
	for _, line := range lines {
		source := ""
		if m := displayBodyPlainRe.FindStringSubmatch(line); m != nil {
			for _, sub := range m[1:] {
				if sub != "" {
					source = sub
					break
				}
			}
		}
		if source == "" {
			if m := displayBodyMDRe.FindStringSubmatch(line); m != nil {
				raw := m[1]
				if raw == "" {
					raw = m[2]
				}
				if decoded, err := url.PathUnescape(raw); err == nil {
					source = decoded
				}
			}
		}
		if source != "" && local[source] {
			removed = true
			continue
		}
		kept = append(kept, line)
	}
	if !removed {
		return body
	}
	out := strings.Join(kept, "\n")
	out = displayBodyBlanksRe.ReplaceAllString(out, "\n\n")
	return strings.Trim(out, "\n")
}

func isMediaPath(value string) bool {
	return IsImagePath(value) || IsVideoPath(value) || IsLocalPagePath(value)
}

func visibleURLs(text string) []string {
	matches := visibleURLRe.FindAllString(text, -1)
	out := make([]string, 0, len(matches))
	for _, s := range matches {
		s = strings.TrimRight(s, ".,;!?)）]、。")
		if s != "" && !strings.Contains(s, "***") {
			out = append(out, s)
		}
	}
	return out
}

func isAllowedBareBoundary(before, after rune, hasBefore, hasAfter bool) bool {
	if hasBefore {
		switch before {
		case ' ', '\t', '(', '（', '】', '」', '』', '：', '、', '，', ',':
		case ':':
			// Reject "http://..." style colons preceded by ASCII alphanumeric (e.g. "http:", "https:", "C:").
			// Look back handled cleanly by caller via prev2.
		default:
			return false
		}
	}
	if hasAfter {
		switch after {
		case ' ', '\t', '\r', '\n', ')', ']', '、', '。', '（', '）', '【', '「', '」', '』', ',', '，':
		default:
			return false
		}
	}
	return true
}

func isASCIIAlphaNum(r rune) bool {
	return (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9')
}

// DiscoverRichContent extracts HTTP links and image/video/HTML paths/URLs from decision text.
func DiscoverRichContent(title, body string, options []api.DecisionOption) RichContent {
	var allText strings.Builder
	allText.WriteString(title)
	allText.WriteByte('\n')
	allText.WriteString(body)
	for _, opt := range options {
		allText.WriteByte('\n')
		if opt.Description != nil {
			allText.WriteString(*opt.Description)
		}
	}
	linkSet := make(map[string]bool)
	links := make([]string, 0, RichMaxCards)
	for _, u := range visibleURLs(allText.String()) {
		if !linkSet[u] {
			linkSet[u] = true
			links = append(links, u)
			if len(links) >= RichMaxCards {
				break
			}
		}
	}

	type mediaCandidate struct {
		value   string
		index   int
		encoded bool
	}

	var images, videos, pages []string
	imgSeen, vidSeen, pageSeen := map[string]bool{}, map[string]bool{}, map[string]bool{}

	for _, line := range strings.Split(body, "\n") {
		var candidates []mediaCandidate
		plainBytes := []byte(line)
		mask := func(start, end int) {
			for i := start; i < end && i < len(plainBytes); i++ {
				plainBytes[i] = ' '
			}
		}

		for _, loc := range backtickSpanRe.FindAllStringSubmatchIndex(line, -1) {
			val := line[loc[2]:loc[3]]
			if isMediaPath(val) {
				candidates = append(candidates, mediaCandidate{value: val, index: loc[0], encoded: false})
			}
			mask(loc[0], loc[1])
		}
		maskedAfterBacktick := string(plainBytes)
		for _, loc := range mdLinkRe.FindAllStringSubmatchIndex(maskedAfterBacktick, -1) {
			var val string
			if loc[2] >= 0 {
				val = maskedAfterBacktick[loc[2]:loc[3]]
			} else if loc[4] >= 0 {
				val = maskedAfterBacktick[loc[4]:loc[5]]
			}
			if val != "" {
				candidates = append(candidates, mediaCandidate{value: val, index: loc[0], encoded: true})
			}
			mask(loc[0], loc[1])
		}
		plain := string(plainBytes)

		if m := wholeMediaRe.FindStringSubmatch(plain); m != nil {
			candidates = append(candidates, mediaCandidate{value: m[1], index: 0, encoded: false})
		} else {
			for _, loc := range quotedMediaRe.FindAllStringSubmatchIndex(plain, -1) {
				candidates = append(candidates, mediaCandidate{value: plain[loc[2]:loc[3]], index: loc[0], encoded: false})
			}
			for _, loc := range bareMediaRe.FindAllStringSubmatchIndex(plain, -1) {
				start, end := loc[2], loc[3]
				var before, after rune
				var hasBefore, hasAfter bool
				if start > 0 {
					r, _ := utf8.DecodeLastRuneInString(plain[:start])
					before, hasBefore = r, true
					if before == ':' && start-1 > 0 {
						prev2, _ := utf8.DecodeLastRuneInString(plain[:start-1])
						if isASCIIAlphaNum(prev2) {
							continue
						}
					}
				}
				if end < len(plain) {
					r, _ := utf8.DecodeRuneInString(plain[end:])
					after, hasAfter = r, true
				}
				if isAllowedBareBoundary(before, after, hasBefore, hasAfter) {
					candidates = append(candidates, mediaCandidate{value: plain[start:end], index: start, encoded: false})
				}
			}
			for _, val := range visibleURLs(plain) {
				if isMediaPath(val) {
					candidates = append(candidates, mediaCandidate{value: val, index: strings.Index(plain, val), encoded: false})
				}
			}
		}

		sort.SliceStable(candidates, func(i, j int) bool {
			return candidates[i].index < candidates[j].index
		})
		for _, c := range candidates {
			src := c.value
			if c.encoded && strings.HasPrefix(src, "/") {
				decoded, err := url.PathUnescape(src)
				if err != nil {
					continue
				}
				src = decoded
			}
			if !isMediaPath(src) || strings.Contains(src, "***") {
				continue
			}
			if !strings.HasPrefix(src, "/") && !strings.HasPrefix(src, "http:") && !strings.HasPrefix(src, "https:") {
				continue
			}
			switch {
			case IsLocalPagePath(src):
				if !pageSeen[src] {
					pageSeen[src] = true
					pages = append(pages, src)
				}
			case IsVideoPath(src):
				if !vidSeen[src] {
					vidSeen[src] = true
					videos = append(videos, src)
				}
			default:
				if !imgSeen[src] {
					imgSeen[src] = true
					images = append(images, src)
				}
			}
		}
	}

	if len(images) > RichMaxImages {
		images = images[:RichMaxImages]
	}
	if len(videos) > RichMaxImages {
		videos = videos[:RichMaxImages]
	}
	if len(pages) > RichMaxCards {
		pages = pages[:RichMaxCards]
	}
	if images == nil {
		images = []string{}
	}
	return RichContent{
		Links:  links,
		Images: images,
		Videos: videos,
		Pages:  pages,
	}
}

// PublicAddress reports whether addr is a globally routable unicast IP (blocking SSRF targets).
func PublicAddress(addr netip.Addr) bool {
	if !addr.IsValid() {
		return false
	}
	if addr.Is4In6() {
		addr = addr.Unmap()
	}
	if addr.Is4() {
		b := addr.As4()
		a0, a1 := b[0], b[1]
		return !(a0 == 0 ||
			a0 == 10 ||
			a0 == 127 ||
			a0 >= 224 ||
			(a0 == 100 && a1 >= 64 && a1 <= 127) ||
			(a0 == 169 && a1 == 254) ||
			(a0 == 172 && a1 >= 16 && a1 <= 31) ||
			(a0 == 192 && (a1 == 168 || a1 == 0)) ||
			(a0 == 198 && (a1 == 18 || a1 == 19)) ||
			(a0 == 192 && a1 == 2) ||
			(a0 == 198 && a1 == 51) ||
			(a0 == 203 && a1 == 0))
	}
	// IPv6: only 2000::/3 global unicast, excluding 2001:0..2001:01ff, 2001:db8::/32, 2002::/16, 3fff::/16.
	b := addr.As16()
	first := uint16(b[0])<<8 | uint16(b[1])
	second := uint16(b[2])<<8 | uint16(b[3])
	if first < 0x2000 || first > 0x3fff {
		return false
	}
	if first == 0x2001 && (second < 0x0200 || second == 0x0db8) {
		return false
	}
	return first != 0x2002 && first != 0x3fff
}

var credentialQueryRe = regexp.MustCompile(`(?i)^(?:token|access_token|api_?key|password|secret|authorization)$`)

func validatePublicCandidate(raw string) (*url.URL, string, error) {
	u, err := url.Parse(raw)
	if err != nil {
		return nil, "", err
	}
	host := strings.ToLower(strings.Trim(u.Hostname(), "[]"))
	unescaped, _ := url.QueryUnescape(raw)
	if (u.Scheme != "http" && u.Scheme != "https") ||
		u.User != nil ||
		strings.Contains(unescaped, "***") ||
		host == "localhost" ||
		strings.HasSuffix(host, ".localhost") ||
		host == "ts.net" ||
		strings.HasSuffix(host, ".ts.net") {
		return nil, "", errors.New("自動取得しない URL です")
	}
	for k := range u.Query() {
		if credentialQueryRe.MatchString(k) {
			return nil, "", errors.New("資格情報付き URL は取得しません")
		}
	}
	return u, host, nil
}

// FetchResponse is the result of FetchPublic.
type FetchResponse struct {
	Data        []byte
	URL         string
	ContentType string
}

// FetchPublic safely downloads a public HTTP(S) resource with SSRF IP validation and size cap.
func FetchPublic(ctx context.Context, rawURL string, maxBytes int64) (FetchResponse, error) {
	return fetchPublicWithLookup(ctx, rawURL, maxBytes, nil, nil)
}

type lookupIPFunc func(ctx context.Context, host string) ([]netip.Addr, error)

func defaultLookup(ctx context.Context, host string) ([]netip.Addr, error) {
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if err != nil {
		return nil, err
	}
	return ips, nil
}

func fetchPublicWithLookup(
	ctx context.Context,
	rawURL string,
	maxBytes int64,
	lookup lookupIPFunc,
	roundTripper func(selected netip.Addr) http.RoundTripper,
) (FetchResponse, error) {
	if maxBytes <= 0 {
		maxBytes = RichPageBytes
	}
	if lookup == nil {
		lookup = defaultLookup
	}
	ctx, cancel := context.WithTimeout(ctx, RichFetchTimeout)
	defer cancel()

	current := rawURL
	for redirects := 0; ; redirects++ {
		if err := ctx.Err(); err != nil {
			return FetchResponse{}, err
		}
		u, host, err := validatePublicCandidate(current)
		if err != nil {
			return FetchResponse{}, err
		}
		var addrs []netip.Addr
		if parsed, parseErr := netip.ParseAddr(host); parseErr == nil {
			addrs = []netip.Addr{parsed}
		} else {
			addrs, err = lookup(ctx, host)
			if err != nil {
				return FetchResponse{}, err
			}
		}
		if len(addrs) == 0 {
			return FetchResponse{}, errors.New("非公開の宛先は自動取得しません")
		}
		for _, a := range addrs {
			if !PublicAddress(a) {
				return FetchResponse{}, errors.New("非公開の宛先は自動取得しません")
			}
		}
		selected := addrs[0]

		var transport http.RoundTripper
		if roundTripper != nil {
			transport = roundTripper(selected)
		} else {
			dialer := &net.Dialer{Timeout: RichFetchTimeout}
			port := u.Port()
			if port == "" {
				if u.Scheme == "https" {
					port = "443"
				} else {
					port = "80"
				}
			}
			pinned := net.JoinHostPort(selected.String(), port)
			tr := &http.Transport{
				DisableKeepAlives: true,
				TLSClientConfig:   &tls.Config{ServerName: host},
				DialContext: func(dctx context.Context, network, _ string) (net.Conn, error) {
					return dialer.DialContext(dctx, network, pinned)
				},
			}
			defer tr.CloseIdleConnections()
			transport = tr
		}

		client := &http.Client{
			Transport: transport,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
		if err != nil {
			return FetchResponse{}, err
		}
		req.Header.Set("Accept", "text/html,image/*")
		req.Header.Set("Accept-Encoding", "identity")
		req.Header.Set("User-Agent", RichUserAgent)

		resp, err := client.Do(req)
		if err != nil {
			return FetchResponse{}, err
		}
		if resp.StatusCode == 301 || resp.StatusCode == 302 || resp.StatusCode == 303 || resp.StatusCode == 307 || resp.StatusCode == 308 {
			loc := resp.Header.Get("Location")
			_ = resp.Body.Close()
			if redirects >= RichMaxRedirects || loc == "" {
				return FetchResponse{}, errors.New("転送回数の上限です")
			}
			nextURL, err := u.Parse(loc)
			if err != nil {
				return FetchResponse{}, err
			}
			current = nextURL.String()
			continue
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			_ = resp.Body.Close()
			return FetchResponse{}, fmt.Errorf("HTTP %d", resp.StatusCode)
		}
		if cl := resp.Header.Get("Content-Length"); cl != "" {
			if n, convErr := strconv.ParseInt(cl, 10, 64); convErr == nil && n > maxBytes {
				_ = resp.Body.Close()
				return FetchResponse{}, errors.New("取得サイズの上限です")
			}
		}
		data, readErr := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
		_ = resp.Body.Close()
		if readErr != nil {
			return FetchResponse{}, readErr
		}
		if int64(len(data)) > maxBytes {
			return FetchResponse{}, errors.New("取得サイズの上限です")
		}
		return FetchResponse{
			Data:        data,
			URL:         u.String(),
			ContentType: resp.Header.Get("Content-Type"),
		}, nil
	}
}

// PageMetadata holds OpenGraph / HTML title metadata for a rich link preview card.
type PageMetadata struct {
	Title string `json:"title"`
	Site  string `json:"site"`
	Image string `json:"image"`
}

var (
	metaTagRe   = regexp.MustCompile(`(?is)<meta\b([^>]*)>`)
	metaAttrRe  = regexp.MustCompile(`(?is)([a-zA-Z_:][-a-zA-Z0-9_.:]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))`)
	htmlTitleRe = regexp.MustCompile(`(?is)<title\b[^>]*>(.*?)</title>`)
)

// ExtractPageMetadata parses og:title, og:site_name, og:image, and <title> from HTML bytes in pure Go.
func ExtractPageMetadata(data []byte, baseURL string) PageMetadata {
	src := string(data)
	var ogTitle, ogSite, ogImage string

	for _, m := range metaTagRe.FindAllStringSubmatch(src, -1) {
		attrs := m[1]
		var prop, content string
		for _, a := range metaAttrRe.FindAllStringSubmatch(attrs, -1) {
			name := strings.ToLower(a[1])
			val := a[2]
			if val == "" && a[3] != "" {
				val = a[3]
			} else if val == "" && a[4] != "" {
				val = a[4]
			}
			val = strings.TrimSpace(html.UnescapeString(val))
			switch name {
			case "property", "name":
				if prop == "" {
					prop = strings.ToLower(val)
				}
			case "content":
				content = val
			}
		}
		switch prop {
		case "og:title":
			if ogTitle == "" && content != "" {
				ogTitle = content
			}
		case "og:site_name":
			if ogSite == "" && content != "" {
				ogSite = content
			}
		case "og:image":
			if ogImage == "" && content != "" {
				ogImage = content
			}
		}
	}

	if ogTitle == "" {
		if tm := htmlTitleRe.FindStringSubmatch(src); len(tm) > 1 {
			ogTitle = strings.TrimSpace(html.UnescapeString(tm[1]))
		}
	}
	base, err := url.Parse(baseURL)
	if ogSite == "" && err == nil {
		ogSite = base.Hostname()
	}
	if ogImage != "" && err == nil {
		if resolved, rerr := base.Parse(ogImage); rerr == nil {
			ogImage = resolved.String()
		} else {
			ogImage = ""
		}
	}
	return PageMetadata{
		Title: ogTitle,
		Site:  ogSite,
		Image: ogImage,
	}
}
