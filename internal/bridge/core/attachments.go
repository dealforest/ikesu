package core

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/childenv"
)

var safeIDRe = regexp.MustCompile(`^[-_a-zA-Z0-9.]+$`)

// SafeID validates an attachment machine or decision ID component.
func SafeID(value string) (string, error) {
	if value == "" || value == "." || value == ".." || !safeIDRe.MatchString(value) {
		return "", errors.New("保存先の ID が不正です")
	}
	return value, nil
}

func readBoundedFile(f *os.File, limit int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, errors.New("ファイルの容量上限を超えています")
	}
	return data, nil
}

// ValidateImageBytes verifies the raw image bytes decode cleanly as PNG, JPEG, GIF, or WebP.
func ValidateImageBytes(data []byte) (string, error) {
	if len(data) >= 12 && string(data[0:4]) == "RIFF" && string(data[8:12]) == "WEBP" {
		if len(data) < 20 {
			return "", errors.New("WebP 画像が壊れています")
		}
		return ".webp", nil
	}
	_, format, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil {
		return "", fmt.Errorf("画像形式を確認できません: %w", err)
	}
	switch format {
	case "png":
		return ".png", nil
	case "jpeg":
		return ".jpg", nil
	case "gif":
		return ".gif", nil
	default:
		return "", fmt.Errorf("未対応の画像形式です: %s", format)
	}
}

// ResolutionRecord persists an attachment retention/deletion action until completed remotely.
type ResolutionRecord struct {
	Machine string `json:"machine"`
	ID      string `json:"id"`
	Status  string `json:"status"`
	Now     int64  `json:"now"`
}

// AttachmentStore manages drafts, saved attachments, and deferred cleanup under stateDir.
type AttachmentStore struct {
	Root string
	Log  func(string)
}

// NewAttachmentStore creates an AttachmentStore rooted at stateDir.
func NewAttachmentStore(stateDir string, logFn func(string)) *AttachmentStore {
	if logFn == nil {
		logFn = func(msg string) { fmt.Fprintln(os.Stderr, msg) }
	}
	return &AttachmentStore{Root: filepath.Clean(stateDir), Log: logFn}
}

func (s *AttachmentStore) directory(kind, machine, id string) (string, error) {
	if _, err := SafeID(machine); err != nil {
		return "", err
	}
	if _, err := SafeID(id); err != nil {
		return "", err
	}
	if err := os.MkdirAll(s.Root, 0700); err != nil {
		return "", err
	}
	info, err := os.Lstat(s.Root)
	if err != nil {
		return "", err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return "", errors.New("状態フォルダにシンボリックリンクは使えません")
	}
	dir := s.Root
	for _, part := range []string{kind, machine, id} {
		dir = filepath.Join(dir, part)
		if err := os.Mkdir(dir, 0700); err != nil && !errors.Is(err, os.ErrExist) {
			return "", err
		}
		st, err := os.Lstat(dir)
		if err != nil {
			return "", err
		}
		if !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
			return "", errors.New("保存先にシンボリックリンクは使えません")
		}
		if err := os.Chmod(dir, 0700); err != nil {
			return "", err
		}
	}
	return dir, nil
}

// DraftDirectory returns (and creates) the private draft directory for a decision.
func (s *AttachmentStore) DraftDirectory(machine, id string) (string, error) {
	return s.directory("drafts", machine, id)
}

func (s *AttachmentStore) readResolution(file string) (ResolutionRecord, error) {
	fd, err := unix.Open(file, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return ResolutionRecord{}, err
	}
	f := os.NewFile(uintptr(fd), file)
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return ResolutionRecord{}, err
	}
	if !st.Mode().IsRegular() {
		return ResolutionRecord{}, errors.New("整理待ちの記録が通常ファイルではありません")
	}
	raw, err := readBoundedFile(f, RichPageBytes)
	if err != nil {
		return ResolutionRecord{}, err
	}
	var rec ResolutionRecord
	if err := json.Unmarshal(raw, &rec); err != nil {
		return ResolutionRecord{}, err
	}
	if _, err := SafeID(rec.Machine); err != nil {
		return ResolutionRecord{}, err
	}
	if _, err := SafeID(rec.ID); err != nil {
		return ResolutionRecord{}, err
	}
	switch rec.Status {
	case "answered", "cancelled", "expired":
	default:
		return ResolutionRecord{}, errors.New("整理待ちの記録が不正です")
	}
	return rec, nil
}

// QueueResolution durably queues a decision attachment resolution record.
func (s *AttachmentStore) QueueResolution(machine, id, status string, nowMS int64) (ResolutionRecord, error) {
	switch status {
	case "answered", "cancelled", "expired":
	default:
		return ResolutionRecord{}, errors.New("解決状態が不正です")
	}
	dir, err := s.directory("resolutions", machine, id)
	if err != nil {
		return ResolutionRecord{}, err
	}
	file := filepath.Join(dir, "resolution.json")
	if existing, err := s.readResolution(file); err == nil {
		return existing, nil
	} else if !errors.Is(err, os.ErrNotExist) && !errors.Is(err, unix.ENOENT) {
		return ResolutionRecord{}, err
	}
	var rb [16]byte
	if _, err := rand.Read(rb[:]); err != nil {
		return ResolutionRecord{}, err
	}
	tmp := filepath.Join(dir, hex.EncodeToString(rb[:])+".writing")
	fd, err := unix.Open(tmp, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return ResolutionRecord{}, err
	}
	f := os.NewFile(uintptr(fd), tmp)
	rec := ResolutionRecord{Machine: machine, ID: id, Status: status, Now: nowMS}
	data, _ := json.Marshal(rec)
	_, wErr := f.Write(data)
	sErr := f.Sync()
	cErr := f.Close()
	if err := errors.Join(wErr, sErr, cErr); err != nil {
		_ = os.Remove(tmp)
		return ResolutionRecord{}, err
	}
	if err := os.Link(tmp, file); err != nil {
		if errors.Is(err, os.ErrExist) {
			_ = os.Remove(tmp)
			return s.readResolution(file)
		}
		_ = os.Remove(tmp)
		return ResolutionRecord{}, err
	}
	_ = os.Remove(tmp)
	return rec, nil
}

// PendingResolutions lists queued attachment resolutions (all machines if machine == "").
func (s *AttachmentStore) PendingResolutions(machine string) ([]ResolutionRecord, error) {
	if machine != "" {
		if _, err := SafeID(machine); err != nil {
			return nil, err
		}
	}
	base := filepath.Join(s.Root, "resolutions")
	machines, err := os.ReadDir(base)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	var records []ResolutionRecord
	for _, m := range machines {
		if !m.IsDir() || m.Type()&os.ModeSymlink != 0 {
			continue
		}
		if machine != "" && m.Name() != machine {
			continue
		}
		dir := filepath.Join(base, m.Name())
		decs, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, d := range decs {
			if !d.IsDir() || d.Type()&os.ModeSymlink != 0 {
				continue
			}
			file := filepath.Join(dir, d.Name(), "resolution.json")
			rec, err := s.readResolution(file)
			if err != nil {
				if errors.Is(err, os.ErrNotExist) || errors.Is(err, unix.ENOENT) {
					if _, lerr := os.Lstat(filepath.Join(dir, d.Name())); errors.Is(lerr, os.ErrNotExist) {
						continue
					}
				}
				s.Log(fmt.Sprintf("不完全な添付整理記録を保持（未完了）: %s: %v", file, err))
				continue
			}
			if rec.Machine != m.Name() || rec.ID != d.Name() {
				s.Log(fmt.Sprintf("不完全な添付整理記録を保持（未完了）: %s: 整理待ちの保存先が一致しません", file))
				continue
			}
			records = append(records, rec)
		}
	}
	return records, nil
}

// FinishResolution removes the queued resolution directory after completion.
func (s *AttachmentStore) FinishResolution(machine, id string) error {
	if _, err := SafeID(machine); err != nil {
		return err
	}
	if _, err := SafeID(id); err != nil {
		return err
	}
	return os.RemoveAll(filepath.Join(s.Root, "resolutions", machine, id))
}

// Save copies validated draft image files into the permanent attachments folder.
func (s *AttachmentStore) Save(machine, id string, sourcePaths []string) ([]string, error) {
	if len(sourcePaths) > RichMaxImages {
		return nil, errors.New("添付は4枚までです")
	}
	dir, err := s.directory("attachments", machine, id)
	if err != nil {
		return nil, err
	}
	draft, err := s.DraftDirectory(machine, id)
	if err != nil {
		return nil, err
	}
	saved := make([]string, 0, len(sourcePaths))
	for i, raw := range sourcePaths {
		src := filepath.Clean(raw)
		if filepath.Dir(src) != draft || !IsImagePath(src) {
			return nil, errors.New("添付の下書きパスが不正です")
		}
		fd, err := unix.Open(src, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
		if err != nil {
			return nil, err
		}
		f := os.NewFile(uintptr(fd), src)
		st, err := f.Stat()
		if err != nil {
			_ = f.Close()
			return nil, err
		}
		if !st.Mode().IsRegular() {
			_ = f.Close()
			return nil, errors.New("通常ファイルだけを添付できます")
		}
		if st.Size() > RichAttachmentBytes {
			_ = f.Close()
			return nil, errors.New("添付は1枚20MBまでです")
		}
		data, err := readBoundedFile(f, RichAttachmentBytes)
		_ = f.Close()
		if err != nil {
			return nil, err
		}
		ext := strings.ToLower(filepath.Ext(src))
		dest := filepath.Join(dir, fmt.Sprintf("%d%s", i+1, ext))
		outFD, err := unix.Open(dest, unix.O_WRONLY|unix.O_CREAT|unix.O_TRUNC|unix.O_NOFOLLOW, 0600)
		if err != nil {
			return nil, err
		}
		out := os.NewFile(uintptr(outFD), dest)
		_ = out.Chmod(0600)
		_, wErr := out.Write(data)
		cErr := out.Close()
		if err := errors.Join(wErr, cErr); err != nil {
			return nil, err
		}
		saved = append(saved, dest)
	}
	return saved, nil
}

// Resolve records answered retention time or deletes attachments immediately on cancel/expire.
func (s *AttachmentStore) Resolve(machine, id, status string, nowMS int64) error {
	if _, err := SafeID(machine); err != nil {
		return err
	}
	if _, err := SafeID(id); err != nil {
		return err
	}
	switch status {
	case "answered":
		dir, err := s.directory("attachments", machine, id)
		if err != nil {
			return err
		}
		file := filepath.Join(dir, "answered.json")
		fd, err := unix.Open(file, unix.O_WRONLY|unix.O_CREAT|unix.O_TRUNC|unix.O_NOFOLLOW, 0600)
		if err != nil {
			return err
		}
		f := os.NewFile(uintptr(fd), file)
		payload, _ := json.Marshal(struct {
			Answered int64 `json:"answered"`
		}{Answered: nowMS})
		_, wErr := f.Write(payload)
		cErr := f.Close()
		if err := errors.Join(wErr, cErr); err != nil {
			return err
		}
	case "cancelled", "expired":
		_ = os.RemoveAll(filepath.Join(s.Root, "attachments", machine, id))
	}
	if status == "answered" || status == "cancelled" || status == "expired" {
		_ = os.RemoveAll(filepath.Join(s.Root, "drafts", machine, id))
	}
	return nil
}

// Cleanup deletes expired answered attachments and returns the earliest upcoming expiry timestamp (ms) or 0.
func (s *AttachmentStore) Cleanup(nowMS int64) (int64, error) {
	base := filepath.Join(s.Root, "attachments")
	machines, err := os.ReadDir(base)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return 0, nil
		}
		return 0, err
	}
	var next int64
	retentionMS := RichRetentionDuration.Milliseconds()
	for _, m := range machines {
		if !m.IsDir() || m.Type()&os.ModeSymlink != 0 {
			continue
		}
		mdir := filepath.Join(base, m.Name())
		decs, err := os.ReadDir(mdir)
		if err != nil {
			continue
		}
		for _, d := range decs {
			if !d.IsDir() || d.Type()&os.ModeSymlink != 0 {
				continue
			}
			folder := filepath.Join(mdir, d.Name())
			ansPath := filepath.Join(folder, "answered.json")
			fd, err := unix.Open(ansPath, unix.O_RDONLY|unix.O_NOFOLLOW, 0)
			if err != nil {
				if errors.Is(err, os.ErrNotExist) || errors.Is(err, unix.ENOENT) {
					continue
				}
				return next, err
			}
			f := os.NewFile(uintptr(fd), ansPath)
			raw, rerr := readBoundedFile(f, RichPageBytes)
			_ = f.Close()
			if rerr != nil {
				return next, rerr
			}
			var rec struct {
				Answered int64 `json:"answered"`
			}
			if json.Unmarshal(raw, &rec) == nil && rec.Answered > 0 {
				deadline := rec.Answered + retentionMS
				if nowMS >= deadline {
					_ = os.RemoveAll(folder)
				} else if next == 0 || deadline < next {
					next = deadline
				}
			}
		}
	}
	return next, nil
}

const remoteAttachmentPython = `
import os,sys,json,stat,base64,time
r=json.load(sys.stdin)
def safe(v):
 if not v or any(c not in 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_. ' for c in v) or v in ['.','..']: raise ValueError('invalid ID')
def directory(parts):
 d=os.path.expanduser('~')
 for p in ['.local','state','ikesu','plugins',r.get('pluginId','kazuph.mac-dialog-decisions')]+parts:
  safe(p); d=os.path.join(d,p)
  try: os.mkdir(d,0o700)
  except FileExistsError: pass
  if not stat.S_ISDIR(os.lstat(d).st_mode): raise ValueError('symlink directory')
  os.chmod(d,0o700)
 return d
if r['action'] in ['read','video']:
 if not os.path.isabs(r['path']): raise ValueError('absolute path required')
 fd=os.open(r['path'],os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
 with os.fdopen(fd,'rb') as f:
  info=os.fstat(f.fileno())
  if not stat.S_ISREG(info.st_mode): raise ValueError('regular image file required')
  if r['action']=='video':
   import shutil
   shutil.copyfileobj(f,sys.stdout.buffer); sys.exit(0)
  if info.st_size>r['limit']: raise ValueError('image exceeds 10MB')
  data=f.read(r['limit']+1)
  if len(data)>r['limit']: raise ValueError('image exceeds 10MB')
  sys.stdout.buffer.write(data)
elif r['action']=='save':
 d=directory(['attachments',r['machine'],r['id']]); result=[]
 for i,item in enumerate(r['files']):
  ext=item['extension']
  if ext not in ['.png','.jpg','.jpeg','.gif','.webp']: raise ValueError('format')
  data=base64.b64decode(item['data'],validate=True)
  if len(data)>r['limit']: raise ValueError('attachment exceeds 20MB')
  dest=os.path.join(d,str(i+1)+ext)
  fd=os.open(dest,os.O_WRONLY|os.O_CREAT|os.O_TRUNC|os.O_NOFOLLOW,0o600)
  with os.fdopen(fd,'wb') as f: os.fchmod(f.fileno(),0o600); f.write(data)
  result.append(dest)
 print(json.dumps(result))
elif r['action']=='resolve':
 import shutil
 d=directory(['attachments',r['machine'],r['id']])
 if r['status']=='answered':
  fd=os.open(os.path.join(d,'answered.json'),os.O_WRONLY|os.O_CREAT|os.O_TRUNC|os.O_NOFOLLOW,0o600)
  with os.fdopen(fd,'w') as f: json.dump({'answered':r['now']},f)
  if int(time.time()*1000)-r['now']>=r['retention']: shutil.rmtree(d)
 else: shutil.rmtree(d)
elif r['action']=='cleanup':
 import shutil
 base=directory(['attachments'])
 for m in os.scandir(base):
  if not m.is_dir(follow_symlinks=False): continue
  for d in os.scandir(m.path):
   if not d.is_dir(follow_symlinks=False): continue
   try:
    fd=os.open(os.path.join(d.path,'answered.json'),os.O_RDONLY|os.O_NOFOLLOW)
    with os.fdopen(fd) as f: record=json.load(f)
    if r['now']-record['answered']>=r['retention']: shutil.rmtree(d.path)
   except FileNotFoundError: pass
`

// RichService handles remote/local media caching, attachment persistence, and cleanup.
type RichService struct {
	PluginID       string
	IkesuBin       string
	StateDir       string
	Store          *AttachmentStore
	Log            func(string)
	ImageValidator func(ctx context.Context, filePath string) error

	mu          sync.Mutex
	cleanupTm   *time.Timer
	nextCleanup int64
	resolving   map[string]chan struct{}
}

// NewRichService initializes a RichService.
func NewRichService(pluginID, ikesuBin, stateDir string, logFn func(string)) *RichService {
	if pluginID == "" {
		pluginID = "kazuph.mac-dialog-decisions"
	}
	if logFn == nil {
		logFn = func(msg string) { fmt.Fprintln(os.Stderr, msg) }
	}
	return &RichService{
		PluginID:  pluginID,
		IkesuBin:  ikesuBin,
		StateDir:  stateDir,
		Store:     NewAttachmentStore(stateDir, logFn),
		Log:       logFn,
		resolving: make(map[string]chan struct{}),
	}
}

// Start runs initial local attachment cleanup and retries pending remote resolutions.
func (r *RichService) Start(ctx context.Context) error {
	return r.Cleanup(ctx, "local")
}

// Stop cancels any scheduled cleanup timer.
func (r *RichService) Stop() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.cleanupTm != nil {
		r.cleanupTm.Stop()
		r.cleanupTm = nil
	}
}

// SettleResolutions waits for all in-flight attachment resolution goroutines.
func (r *RichService) SettleResolutions() {
	r.mu.Lock()
	chans := make([]chan struct{}, 0, len(r.resolving))
	for _, ch := range r.resolving {
		chans = append(chans, ch)
	}
	r.mu.Unlock()
	for _, ch := range chans {
		<-ch
	}
}

func (r *RichService) scheduleCleanup(deadlineMS int64) {
	if deadlineMS <= 0 {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.nextCleanup > 0 && r.nextCleanup <= deadlineMS {
		return
	}
	if r.cleanupTm != nil {
		r.cleanupTm.Stop()
	}
	r.nextCleanup = deadlineMS
	delay := max(0, time.Until(time.UnixMilli(deadlineMS)))
	r.cleanupTm = time.AfterFunc(delay, func() {
		r.mu.Lock()
		r.nextCleanup = 0
		r.mu.Unlock()
		if err := r.Cleanup(context.Background(), "local"); err != nil {
			r.Log(fmt.Sprintf("添付の整理に失敗: %v", err))
		}
	})
}

type machineProfile struct {
	ID      string `json:"id"`
	Target  string `json:"target"`
	Enabled bool   `json:"enabled"`
}

func (r *RichService) profile(ctx context.Context, machineID string) (machineProfile, error) {
	cmd := childenv.CommandContext(ctx, r.IkesuBin, "machine", "list", "--json")
	out, err := cmd.Output()
	if err != nil {
		return machineProfile{}, fmt.Errorf("machine list 失敗: %w", err)
	}
	var env struct {
		Result struct {
			Machines []machineProfile `json:"machines"`
			Profiles []machineProfile `json:"profiles"`
		} `json:"result"`
		Machines []machineProfile `json:"machines"`
	}
	var profiles []machineProfile
	if err := json.Unmarshal(out, &profiles); err != nil {
		if err := json.Unmarshal(out, &env); err != nil {
			return machineProfile{}, err
		}
		profiles = env.Result.Machines
		if len(profiles) == 0 {
			profiles = env.Machines
		}
		if len(profiles) == 0 {
			profiles = env.Result.Profiles
		}
	}
	for _, p := range profiles {
		if p.ID == machineID && p.Enabled && p.Target != "" {
			return p, nil
		}
	}
	return machineProfile{}, errors.New("出どころマシンの SSH 設定が見つかりません")
}

func shellSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'"
}

func (r *RichService) remote(ctx context.Context, machineID string, req map[string]any) ([]byte, error) {
	prof, err := r.profile(ctx, machineID)
	if err != nil {
		return nil, err
	}
	req["pluginId"] = r.PluginID
	inputBytes, err := json.Marshal(req)
	if err != nil {
		return nil, err
	}
	cmd := exec.CommandContext(ctx, "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "--", prof.Target,
		shellSingleQuote("python3"), shellSingleQuote("-c"), shellSingleQuote(remoteAttachmentPython))
	cmd.Stdin = bytes.NewReader(inputBytes)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		return nil, errors.New(msg)
	}
	return stdout.Bytes(), nil
}

// ReadImage reads an image from HTTP(S), local filesystem, or remote SSH machine up to limit bytes.
func (r *RichService) ReadImage(ctx context.Context, machineID, source string, limit int64) ([]byte, error) {
	if limit <= 0 {
		limit = RichImageBytes
	}
	if strings.HasPrefix(source, "http://") || strings.HasPrefix(source, "https://") {
		resp, err := FetchPublic(ctx, source, limit)
		if err != nil {
			return nil, err
		}
		return resp.Data, nil
	}
	if !filepath.IsAbs(source) {
		return nil, errors.New("画像の絶対パスが必要です")
	}
	if machineID != "local" {
		return r.remote(ctx, machineID, map[string]any{
			"action": "read",
			"path":   source,
			"limit":  limit,
		})
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	fd, err := unix.Open(source, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), source)
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !st.Mode().IsRegular() {
		return nil, errors.New("通常ファイルの画像だけを表示できます")
	}
	if st.Size() > limit {
		return nil, fmt.Errorf("メディアは%dバイトまでです", limit)
	}
	return readBoundedFile(f, limit)
}

func (r *RichService) cacheEmptyFile(ext string) (string, error) {
	dir := filepath.Join(r.StateDir, "rich-cache")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	st, err := os.Lstat(dir)
	if err != nil || st.Mode()&os.ModeSymlink != 0 {
		return "", errors.New("画像保存先が不正です")
	}
	var rb [16]byte
	if _, err := rand.Read(rb[:]); err != nil {
		return "", err
	}
	p := filepath.Join(dir, hex.EncodeToString(rb[:])+ext)
	fd, err := unix.Open(p, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return "", err
	}
	_ = unix.Close(fd)
	return p, nil
}

// CacheVideo streams a remote SSH video (or HTTP/local video) into rich-cache and returns the temp file path.
func (r *RichService) CacheVideo(ctx context.Context, machineID, source string, maxBytes int64) (string, error) {
	ext := filepath.Ext(source)
	if u, err := url.Parse(source); err == nil && u.Scheme != "" {
		ext = filepath.Ext(u.Path)
	}
	cacheFile, err := r.cacheEmptyFile(ext)
	if err != nil {
		return "", err
	}
	cleanupOnErr := true
	defer func() {
		if cleanupOnErr {
			_ = os.Remove(cacheFile)
		}
	}()

	if strings.HasPrefix(source, "http://") || strings.HasPrefix(source, "https://") {
		resp, err := FetchPublic(ctx, source, maxBytes)
		if err != nil {
			return "", err
		}
		if err := os.WriteFile(cacheFile, resp.Data, 0600); err != nil {
			return "", err
		}
		cleanupOnErr = false
		return cacheFile, nil
	}
	if machineID == "local" {
		fd, err := unix.Open(source, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
		if err != nil {
			return "", err
		}
		srcFile := os.NewFile(uintptr(fd), source)
		defer srcFile.Close()
		st, err := srcFile.Stat()
		if err != nil || !st.Mode().IsRegular() {
			return "", errors.New("通常ファイルの動画だけを表示できます")
		}
		if maxBytes > 0 && st.Size() > maxBytes {
			return "", errors.New("動画サイズが上限を超えています")
		}
		dstFile, err := os.OpenFile(cacheFile, os.O_WRONLY|os.O_TRUNC, 0600)
		if err != nil {
			return "", err
		}
		_, copyErr := io.Copy(dstFile, srcFile)
		closeErr := dstFile.Close()
		if err := errors.Join(copyErr, closeErr); err != nil {
			return "", err
		}
		cleanupOnErr = false
		return cacheFile, nil
	}

	prof, err := r.profile(ctx, machineID)
	if err != nil {
		return "", err
	}
	reqBytes, _ := json.Marshal(map[string]any{"action": "video", "path": source})
	cmd := exec.CommandContext(ctx, "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "--", prof.Target,
		shellSingleQuote("python3"), shellSingleQuote("-c"), shellSingleQuote(remoteAttachmentPython))
	cmd.Stdin = bytes.NewReader(reqBytes)
	dstFile, err := os.OpenFile(cacheFile, os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil {
		return "", err
	}
	cmd.Stdout = dstFile
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	runErr := cmd.Run()
	closeErr := dstFile.Close()
	if runErr != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = runErr.Error()
		}
		return "", errors.New(msg)
	}
	if closeErr != nil {
		return "", closeErr
	}
	cleanupOnErr = false
	return cacheFile, nil
}

// Save saves validated draft images locally and mirrors them onto remote machines via SSH when needed.
func (r *RichService) Save(ctx context.Context, machineID, decisionID string, sourcePaths []string) ([]string, error) {
	files, err := r.Store.Save(machineID, decisionID, sourcePaths)
	if err != nil {
		return nil, err
	}
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			return nil, err
		}
		if _, err := ValidateImageBytes(data); err != nil {
			return nil, err
		}
		if r.ImageValidator != nil {
			if err := r.ImageValidator(ctx, file); err != nil {
				return nil, err
			}
		}
	}
	if machineID == "local" {
		return files, nil
	}
	if _, err := SafeID(machineID); err != nil {
		return nil, err
	}
	if _, err := SafeID(decisionID); err != nil {
		return nil, err
	}
	type remoteItem struct {
		Extension string `json:"extension"`
		Data      string `json:"data"`
	}
	payload := make([]remoteItem, 0, len(files))
	for _, f := range files {
		data, err := os.ReadFile(f)
		if err != nil {
			return nil, err
		}
		payload = append(payload, remoteItem{
			Extension: filepath.Ext(f),
			Data:      base64.StdEncoding.EncodeToString(data),
		})
	}
	out, err := r.remote(ctx, machineID, map[string]any{
		"action":  "save",
		"machine": machineID,
		"id":      decisionID,
		"files":   payload,
		"limit":   RichAttachmentBytes,
	})
	if err != nil {
		return nil, err
	}
	var result []string
	if err := json.Unmarshal(out, &result); err != nil || len(result) != len(files) {
		return nil, errors.New("別マシンへの画像保存を確認できません")
	}
	for _, p := range result {
		if !filepath.IsAbs(p) {
			return nil, errors.New("別マシンへの画像保存を確認できません")
		}
	}
	return result, nil
}

// Resolve marks a decision's attachments as resolved locally and remotely.
func (r *RichService) Resolve(ctx context.Context, machineID, decisionID, status string, nowMS int64) error {
	if _, err := SafeID(machineID); err != nil {
		return err
	}
	if _, err := SafeID(decisionID); err != nil {
		return err
	}
	key := machineID + "/" + decisionID
	r.mu.Lock()
	prev := r.resolving[key]
	done := make(chan struct{})
	r.resolving[key] = done
	r.mu.Unlock()

	defer func() {
		close(done)
		r.mu.Lock()
		if r.resolving[key] == done {
			delete(r.resolving, key)
		}
		r.mu.Unlock()
	}()
	if prev != nil {
		<-prev
	}

	rec, err := r.Store.QueueResolution(machineID, decisionID, status, nowMS)
	if err != nil {
		return err
	}
	if err := r.Store.Resolve(machineID, decisionID, rec.Status, rec.Now); err != nil {
		return err
	}
	if machineID != "local" {
		if _, err := r.remote(ctx, machineID, map[string]any{
			"action":    "resolve",
			"machine":   machineID,
			"id":        decisionID,
			"status":    rec.Status,
			"now":       rec.Now,
			"retention": RichRetentionDuration.Milliseconds(),
		}); err != nil {
			return err
		}
	}
	if err := r.Store.FinishResolution(machineID, decisionID); err != nil {
		return err
	}
	if rec.Status == "answered" {
		r.scheduleCleanup(rec.Now + RichRetentionDuration.Milliseconds())
	}
	return nil
}

// RetryResolutions retries previously queued unresolved remote attachment cleanups.
func (r *RichService) RetryResolutions(ctx context.Context, machineFilter string) {
	recs, err := r.Store.PendingResolutions(machineFilter)
	if err != nil {
		return
	}
	for _, rec := range recs {
		if err := r.Resolve(ctx, rec.Machine, rec.ID, rec.Status, rec.Now); err != nil {
			r.Log(fmt.Sprintf("添付の整理待ちを保持: %v", err))
		}
	}
}

// Cleanup resolves queued cleanups and prunes expired attachments locally and remotely.
func (r *RichService) Cleanup(ctx context.Context, machineID string) error {
	if machineID == "" {
		machineID = "local"
	}
	filter := ""
	if machineID != "local" {
		filter = machineID
	}
	r.RetryResolutions(ctx, filter)
	nowMS := time.Now().UnixMilli()
	retentionMS := RichRetentionDuration.Milliseconds()
	if machineID != "local" {
		if _, err := r.remote(ctx, machineID, map[string]any{
			"action":    "cleanup",
			"now":       nowMS,
			"retention": retentionMS,
		}); err != nil {
			return err
		}
	}
	base := filepath.Join(r.Store.Root, "attachments")
	if entries, err := os.ReadDir(base); err == nil {
		for _, m := range entries {
			if !m.IsDir() || m.Type()&os.ModeSymlink != 0 || m.Name() == "local" {
				continue
			}
			_, _ = r.remote(ctx, m.Name(), map[string]any{
				"action":    "cleanup",
				"now":       nowMS,
				"retention": retentionMS,
			})
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	next, err := r.Store.Cleanup(nowMS)
	if err != nil {
		return err
	}
	r.scheduleCleanup(next)
	return nil
}

func (r *RichService) cacheBytes(data []byte, ext string) (string, error) {
	file, err := r.cacheEmptyFile(ext)
	if err != nil {
		return "", err
	}
	if err := os.WriteFile(file, data, 0600); err != nil {
		_ = os.Remove(file)
		return "", err
	}
	return file, nil
}

// Load discovers rich links/images/videos in spec, caches media safely, and publishes updates until ctx is cancelled.
func (r *RichService) Load(ctx context.Context, spec DialogSpec, machineID string, publish func(map[string]any)) {
	opts := make([]api.DecisionOption, 0, len(spec.Options))
	for _, o := range spec.Options {
		desc := o.Description
		opts = append(opts, api.DecisionOption{
			ID:          o.ID,
			Label:       o.Label,
			Description: &desc,
		})
	}
	found := DiscoverRichContent(spec.Title, spec.Body, opts)
	linkCards := make([]string, 0, len(found.Links))
	for _, u := range found.Links {
		if !IsVideoPath(u) && !IsImagePath(u) {
			linkCards = append(linkCards, u)
		}
	}

	var mu sync.Mutex
	var cached []string
	nextCard := len(linkCards)
	addCached := func(file string) {
		mu.Lock()
		cached = append(cached, file)
		mu.Unlock()
	}
	safePublish := func(msg map[string]any) {
		if ctx.Err() != nil || publish == nil {
			return
		}
		publish(msg)
	}
	publishCard := func(rawURL string, resp FetchResponse, cardIndex int) {
		meta := ExtractPageMetadata(resp.Data, resp.URL)
		if meta.Title == "" {
			return
		}
		thumb := ""
		if meta.Image != "" {
			if imgResp, err := FetchPublic(ctx, meta.Image, RichImageBytes); err == nil {
				if f, cerr := r.cacheBytes(imgResp.Data, ".image"); cerr == nil {
					addCached(f)
					thumb = f
				}
			}
		}
		if ctx.Err() != nil {
			return
		}
		safePublish(map[string]any{
			"status": "rich_card",
			"index":  cardIndex,
			"url":    rawURL,
			"title":  meta.Title,
			"site":   meta.Site,
			"path":   thumb,
		})
	}

	var wg sync.WaitGroup
	for i, src := range found.Videos {
		wg.Add(1)
		go func() {
			defer wg.Done()
			limit := int64(0)
			if strings.HasPrefix(src, "http://") || strings.HasPrefix(src, "https://") {
				limit = 100 * 1024 * 1024
			}
			file, err := r.CacheVideo(ctx, machineID, src, limit)
			if err != nil {
				if ctx.Err() == nil {
					safePublish(map[string]any{
						"status":  "rich_error",
						"source":  src,
						"message": fmt.Sprintf("動画を表示できません: %v", err),
					})
				}
				return
			}
			addCached(file)
			safePublish(map[string]any{
				"status": "rich_video",
				"index":  i,
				"path":   file,
				"source": src,
			})
		}()
	}

	for i, src := range found.Pages {
		wg.Add(1)
		go func() {
			defer wg.Done()
			data, err := r.ReadImage(ctx, machineID, src, RichAttachmentBytes)
			if err != nil {
				if ctx.Err() == nil {
					safePublish(map[string]any{
						"status":  "rich_error",
						"source":  src,
						"message": fmt.Sprintf("ページを表示できません: %v", err),
					})
				}
				return
			}
			file, err := r.cacheBytes(data, ".html")
			if err != nil {
				if ctx.Err() == nil {
					safePublish(map[string]any{
						"status":  "rich_error",
						"source":  src,
						"message": fmt.Sprintf("ページを表示できません: %v", err),
					})
				}
				return
			}
			addCached(file)
			safePublish(map[string]any{
				"status": "rich_page",
				"index":  i,
				"path":   file,
				"source": src,
			})
		}()
	}

	for i, src := range found.Images {
		wg.Add(1)
		go func() {
			defer wg.Done()
			var data []byte
			if strings.HasPrefix(src, "http://") || strings.HasPrefix(src, "https://") {
				resp, err := FetchPublic(ctx, src, RichImageBytes)
				if err != nil {
					if ctx.Err() == nil {
						safePublish(map[string]any{
							"status":  "rich_error",
							"message": fmt.Sprintf("画像を表示できません: %v", err),
						})
					}
					return
				}
				if strings.Contains(strings.ToLower(resp.ContentType), "html") {
					mu.Lock()
					idx := nextCard
					nextCard++
					mu.Unlock()
					publishCard(src, resp, idx)
					return
				}
				data = resp.Data
			} else {
				var err error
				data, err = r.ReadImage(ctx, machineID, src, RichImageBytes)
				if err != nil {
					if ctx.Err() == nil {
						safePublish(map[string]any{
							"status":  "rich_error",
							"message": fmt.Sprintf("画像を表示できません: %v", err),
						})
					}
					return
				}
			}
			file, err := r.cacheBytes(data, ".image")
			if err != nil {
				if ctx.Err() == nil {
					safePublish(map[string]any{
						"status":  "rich_error",
						"message": fmt.Sprintf("画像を表示できません: %v", err),
					})
				}
				return
			}
			addCached(file)
			safePublish(map[string]any{
				"status": "rich_image",
				"index":  i,
				"path":   file,
				"source": src,
			})
		}()
	}

	for i, rawURL := range linkCards {
		wg.Add(1)
		go func() {
			defer wg.Done()
			resp, err := FetchPublic(ctx, rawURL, RichPageBytes)
			if err != nil || !strings.Contains(strings.ToLower(resp.ContentType), "html") {
				return
			}
			publishCard(rawURL, resp, i)
		}()
	}

	wg.Wait()
	cleanupCached := func() {
		mu.Lock()
		files := append([]string(nil), cached...)
		mu.Unlock()
		for _, f := range files {
			_ = os.Remove(f)
		}
	}
	if ctx.Err() != nil {
		cleanupCached()
	} else if ctx.Done() != nil {
		go func() {
			<-ctx.Done()
			cleanupCached()
		}()
	}
}
