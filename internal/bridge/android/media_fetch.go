package android

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

const (
	MediaImageMaxBytes int64 = 20 * 1024 * 1024
	MediaVideoMaxBytes int64 = 50 * 1024 * 1024
	MediaHTMLMaxBytes  int64 = 15 * 1024 * 1024
)

// MediaTypeInfo describes the validated media extension, kind, MIME, max cap, and filename.
type MediaTypeInfo struct {
	Kind     string
	Mime     string
	MaxBytes int64
	Name     string
}

var mediaTypes = map[string]struct {
	Kind     string
	Mime     string
	MaxBytes int64
}{
	".png":  {Kind: "image", Mime: "image/png", MaxBytes: MediaImageMaxBytes},
	".jpg":  {Kind: "image", Mime: "image/jpeg", MaxBytes: MediaImageMaxBytes},
	".jpeg": {Kind: "image", Mime: "image/jpeg", MaxBytes: MediaImageMaxBytes},
	".gif":  {Kind: "image", Mime: "image/gif", MaxBytes: MediaImageMaxBytes},
	".webp": {Kind: "image", Mime: "image/webp", MaxBytes: MediaImageMaxBytes},
	".mp4":  {Kind: "video", Mime: "video/mp4", MaxBytes: MediaVideoMaxBytes},
	".mov":  {Kind: "video", Mime: "video/quicktime", MaxBytes: MediaVideoMaxBytes},
	".m4v":  {Kind: "video", Mime: "video/x-m4v", MaxBytes: MediaVideoMaxBytes},
	".webm": {Kind: "video", Mime: "video/webm", MaxBytes: MediaVideoMaxBytes},
	".ogv":  {Kind: "video", Mime: "video/ogg", MaxBytes: MediaVideoMaxBytes},
	".ogg":  {Kind: "video", Mime: "video/ogg", MaxBytes: MediaVideoMaxBytes},
	".html": {Kind: "html", Mime: "text/html", MaxBytes: MediaHTMLMaxBytes},
	".htm":  {Kind: "html", Mime: "text/html", MaxBytes: MediaHTMLMaxBytes},
}

// MediaLimitForKind returns the byte limit for image/video/html.
func MediaLimitForKind(kind string) int64 {
	switch kind {
	case "video":
		return MediaVideoMaxBytes
	case "html":
		return MediaHTMLMaxBytes
	default:
		return MediaImageMaxBytes
	}
}

// SanitizeMediaName cleans a base filename removing control chars and slashes.
func SanitizeMediaName(rawName, fallback string) string {
	if fallback == "" {
		fallback = "media"
	}
	base := filepath.Base(rawName)
	var b strings.Builder
	for _, r := range base {
		if r < 0x20 || r == 0x7f || r == '/' || r == '\\' {
			b.WriteByte('_')
		} else {
			b.WriteRune(r)
		}
	}
	out := strings.TrimSpace(b.String())
	if out == "" || out == "." || out == ".." {
		return fallback
	}
	return out
}

// MediaKindAndMime detects image/video/html type by extension.
func MediaKindAndMime(filePath string) (MediaTypeInfo, bool) {
	ext := strings.ToLower(filepath.Ext(filePath))
	entry, ok := mediaTypes[ext]
	if !ok {
		return MediaTypeInfo{}, false
	}
	return MediaTypeInfo{
		Kind:     entry.Kind,
		Mime:     entry.Mime,
		MaxBytes: entry.MaxBytes,
		Name:     SanitizeMediaName(filePath, "file"+ext),
	}, true
}

func forbiddenRoots(homeDir string) []string {
	if homeDir == "" {
		homeDir, _ = os.UserHomeDir()
	}
	rawHome := filepath.Clean(homeDir)
	realHome, err := filepath.EvalSymlinks(rawHome)
	if err != nil {
		realHome = rawHome
	}
	homes := []string{rawHome}
	if realHome != rawHome {
		homes = append(homes, realHome)
	}
	bases := make([]string, 0, len(homes)*5+5)
	for _, h := range homes {
		bases = append(bases,
			filepath.Join(h, ".ssh"),
			filepath.Join(h, ".gnupg"),
			filepath.Join(h, ".aws"),
			filepath.Join(h, ".config", "ikesu"),
			filepath.Join(h, "Library", "Keychains"),
		)
	}
	bases = append(bases, "/etc", "/private/etc", "/System", "/var/db", "/private/var/db")
	seen := make(map[string]bool)
	var out []string
	add := func(p string) {
		p = filepath.Clean(p)
		if !seen[p] {
			seen[p] = true
			out = append(out, p)
		}
	}
	for _, item := range bases {
		add(item)
		if rp, err := filepath.EvalSymlinks(item); err == nil {
			add(rp)
		}
	}
	return out
}

func isUnderDir(targetPath, dirPath string) bool {
	rel, err := filepath.Rel(dirPath, targetPath)
	if err != nil {
		return false
	}
	return rel == "." || (!strings.HasPrefix(rel, "..") && !filepath.IsAbs(rel))
}

// NormalizeMediaInputPath accepts absolute paths, ~/... paths, and localhost file:// URLs.
func NormalizeMediaInputPath(rawPath, homeDir string) (string, error) {
	if homeDir == "" {
		homeDir, _ = os.UserHomeDir()
	}
	v := strings.TrimSpace(rawPath)
	if v == "" || strings.ContainsRune(v, 0) {
		return "", errors.New("ファイルパスが不正です")
	}
	if len(v) >= 7 && strings.EqualFold(v[:7], "file://") {
		u, err := url.Parse(v)
		if err != nil {
			return "", errors.New("file URL が不正です")
		}
		if u.Hostname() != "" && u.Hostname() != "localhost" {
			return "", errors.New("別ホストの file URL は開けません")
		}
		v = u.Path
	}
	if v == "~" {
		v = homeDir
	} else if strings.HasPrefix(v, "~/") {
		v = filepath.Join(homeDir, v[2:])
	}
	if !filepath.IsAbs(v) {
		return "", errors.New("絶対パスが必要です")
	}
	return filepath.Clean(v), nil
}

// ResolvedMedia holds validated path, size, and media metadata.
type ResolvedMedia struct {
	FilePath string
	Size     int64
	MediaTypeInfo
}

// ResolveLocalMediaPath enforces extensions before & after symlink resolution,
// blocks sensitive directories, and enforces regular-file + size caps.
func ResolveLocalMediaPath(rawPath, homeDir string) (ResolvedMedia, error) {
	candidate, err := NormalizeMediaInputPath(rawPath, homeDir)
	if err != nil {
		return ResolvedMedia{}, err
	}
	if _, ok := MediaKindAndMime(candidate); !ok {
		return ResolvedMedia{}, errors.New("対応していないファイル形式です（画像・動画・HTMLのみ）")
	}
	resolved, err := filepath.EvalSymlinks(candidate)
	if err != nil {
		return ResolvedMedia{}, errors.New("ファイルが見つかりません")
	}
	info, ok := MediaKindAndMime(resolved)
	if !ok {
		return ResolvedMedia{}, errors.New("実体ファイルが対応していない形式です")
	}
	blocked := forbiddenRoots(homeDir)
	for _, dir := range blocked {
		if isUnderDir(candidate, dir) || isUnderDir(resolved, dir) {
			return ResolvedMedia{}, errors.New("保護されたディレクトリのファイルは開けません")
		}
	}
	st, err := os.Stat(resolved)
	if err != nil {
		return ResolvedMedia{}, errors.New("ファイルを読めません")
	}
	if !st.Mode().IsRegular() {
		return ResolvedMedia{}, errors.New("通常ファイルのみ開けます")
	}
	if st.Size() > info.MaxBytes {
		mb := (info.MaxBytes + (512 * 1024)) / (1024 * 1024)
		return ResolvedMedia{}, fmt.Errorf("ファイルサイズが上限（%d MB）を超えています", mb)
	}
	return ResolvedMedia{
		FilePath:      resolved,
		Size:          st.Size(),
		MediaTypeInfo: info,
	}, nil
}

// MediaPayload represents an open stream or in-memory buffer ready for 32KB chunked transfer.
type MediaPayload struct {
	Name    string
	Mime    string
	Kind    string
	Size    int64
	Buffer  []byte
	Open    func() (io.ReadCloser, error)
	Cleanup func()
}

// OpenLocalMedia validates rawPath and returns an O_NOFOLLOW opener for streaming.
func OpenLocalMedia(rawPath, homeDir string) (*MediaPayload, error) {
	resolved, err := ResolveLocalMediaPath(rawPath, homeDir)
	if err != nil {
		return nil, err
	}
	fd, err := unix.Open(resolved.FilePath, unix.O_RDONLY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), resolved.FilePath)
	st, statErr := f.Stat()
	_ = f.Close()
	if statErr != nil {
		return nil, statErr
	}
	if !st.Mode().IsRegular() {
		return nil, errors.New("通常ファイルのみ開けます")
	}
	if st.Size() > resolved.MaxBytes {
		return nil, errors.New("ファイルサイズが上限を超えています")
	}
	return &MediaPayload{
		Name: resolved.Name,
		Mime: resolved.Mime,
		Kind: resolved.Kind,
		Size: st.Size(),
		Open: func() (io.ReadCloser, error) {
			fd, err := unix.Open(resolved.FilePath, unix.O_RDONLY|unix.O_NOFOLLOW, 0)
			if err != nil {
				return nil, err
			}
			return os.NewFile(uintptr(fd), resolved.FilePath), nil
		},
	}, nil
}

// SHA256Hex returns lowercase hex SHA-256 of buf.
func SHA256Hex(buf []byte) string {
	sum := sha256.Sum256(buf)
	return hex.EncodeToString(sum[:])
}
