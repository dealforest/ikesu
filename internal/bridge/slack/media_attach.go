package slack

import (
	"os"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	mediaAttachLimit = 4
	pageAttachBytes  = 20 * 1024 * 1024
	videoAttachBytes = 1024 * 1024 * 1024
)

var (
	mediaExtPattern = `(?:html?|mp4|mov|m4v|webm)`
	pageExtRe       = regexp.MustCompile(`(?i)\.html?$`)
	mediaWholeRe    = regexp.MustCompile(`(?i)^\s*(?:[^\/:：\n]{1,12}[:：])?\s*(/[^、。,，]*\.` + mediaExtPattern + `)\s*$`)
	mediaTokenRe    = regexp.MustCompile(`(?i)/[^\s<>"'` + "`" + `「」()（）、。,，]+\.` + mediaExtPattern)
)

func isPagePath(file string) bool {
	return pageExtRe.MatchString(file)
}

func isMediaLeadBoundary(r rune) bool {
	return unicode.IsSpace(r) || strings.ContainsRune(`(（「"'`+"`"+`:：、，,`, r)
}

func isMediaTrailBoundary(r rune) bool {
	return unicode.IsSpace(r) || strings.ContainsRune(`)）」"'`+"`"+`、。,`, r)
}

// LocalMediaPaths extracts up to 4 local HTML/video absolute paths from a decision body.
func LocalMediaPaths(body string) []string {
	found := make([]string, 0, mediaAttachLimit)
	seen := make(map[string]bool, mediaAttachLimit)
	add := func(value string) {
		if value == "" || seen[value] || strings.Contains(value, "***") || strings.HasPrefix(value, "//") {
			return
		}
		seen[value] = true
		found = append(found, value)
	}
	for _, line := range strings.Split(body, "\n") {
		if m := mediaWholeRe.FindStringSubmatch(line); m != nil && !strings.Contains(m[1], "://") {
			add(m[1])
			continue
		}
		for _, loc := range mediaTokenRe.FindAllStringIndex(line, -1) {
			start, end := loc[0], loc[1]
			if start > 0 {
				before, size := utf8.DecodeLastRuneInString(line[:start])
				if !isMediaLeadBoundary(before) {
					continue
				}
				// Reject scheme://... (e.g. https://example.test/c.html) where ':' follows a letter.
				if before == ':' && start-size > 0 {
					prev, _ := utf8.DecodeLastRuneInString(line[:start-size])
					if unicode.IsLetter(prev) || unicode.IsDigit(prev) {
						continue
					}
				}
			}
			if end < len(line) {
				after, _ := utf8.DecodeRuneInString(line[end:])
				if !isMediaTrailBoundary(after) {
					continue
				}
			}
			add(line[start:end])
		}
	}
	if len(found) > mediaAttachLimit {
		found = found[:mediaAttachLimit]
	}
	return found
}

// LocalPagePaths extracts up to 4 local HTML absolute paths from a decision body.
func LocalPagePaths(body string) []string {
	media := LocalMediaPaths(body)
	pages := make([]string, 0, len(media))
	for _, f := range media {
		if isPagePath(f) {
			pages = append(pages, f)
		}
	}
	return pages
}

// AttachableMedia returns regular, non-empty local HTML/video files within size limits.
// Symlinks, missing files, directories, empty files, and oversized files are skipped.
func AttachableMedia(body string) []string {
	paths := LocalMediaPaths(body)
	out := make([]string, 0, len(paths))
	for _, file := range paths {
		info, err := os.Lstat(file)
		if err != nil {
			continue
		}
		if !info.Mode().IsRegular() || info.Size() <= 0 {
			continue
		}
		limit := int64(videoAttachBytes)
		if isPagePath(file) {
			limit = pageAttachBytes
		}
		if info.Size() <= limit {
			out = append(out, file)
		}
	}
	return out
}

// AttachablePages returns attachable local HTML files from body.
func AttachablePages(body string) []string {
	media := AttachableMedia(body)
	pages := make([]string, 0, len(media))
	for _, f := range media {
		if isPagePath(f) {
			pages = append(pages, f)
		}
	}
	return pages
}

// FilterAttachableFiles validates explicitly whitelisted local attachment paths
// (from `ikesu decision ask --attach`). Only regular, non-empty files within
// size limits are returned (max 4, symlinks rejected).
func FilterAttachableFiles(paths []string) []string {
	out := make([]string, 0, min(len(paths), mediaAttachLimit))
	seen := make(map[string]bool, len(paths))
	for _, file := range paths {
		file = strings.TrimSpace(file)
		if file == "" || seen[file] || !strings.HasPrefix(file, "/") {
			continue
		}
		seen[file] = true
		info, err := os.Lstat(file)
		if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 {
			continue
		}
		limit := int64(videoAttachBytes)
		if isPagePath(file) {
			limit = pageAttachBytes
		}
		if info.Size() <= limit {
			out = append(out, file)
			if len(out) >= mediaAttachLimit {
				break
			}
		}
	}
	return out
}
