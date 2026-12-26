package guard

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

func gitTestRepo(t *testing.T, indexVersion string) string {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git がないため未実施")
	}
	dir := t.TempDir()
	run := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", args...)
		cmd.Dir = dir
		cmd.Env = append(os.Environ(), "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1", "GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@example.invalid", "GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@example.invalid")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v %s", args, err, out)
		}
	}
	write := func(name, body string) {
		t.Helper()
		p := filepath.Join(dir, name)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	run("init", "-q")
	write("src/a.txt", "aaaa")
	write("src/b.txt", "bbbbbbbb")
	write("src/deep/c.txt", "c")
	write(".gitignore", "*.log\n")
	run("add", ".")
	run("commit", "-q", "-m", "init")
	if indexVersion != "" {
		run("update-index", "--index-version", indexVersion)
	}
	// 変更・未追跡・無視を1つずつ作る。更新時刻が index と確実に違うよう、少し先にずらす。
	write("src/b.txt", "changed")
	later := time.Now().Add(2 * time.Second)
	if err := os.Chtimes(filepath.Join(dir, "src/b.txt"), later, later); err != nil {
		t.Fatal(err)
	}
	write("src/new.txt", "new")
	write("src/debug.log", "log")
	return dir
}

func TestRmImpactCountsAndGitRestore(t *testing.T) {
	t.Parallel()
	for _, version := range []string{"", "4"} {
		dir := gitTestRepo(t, version)
		got := impactOf(Input{Command: "rm", Args: []string{"-rf", "src"}, Cwd: dir}).text()
		for _, want := range []string{
			"実際に起きること",
			"消える: ファイル 5 個・フォルダ 2 個",
			"git で元に戻せる: 2 個",
			"git に無い（未追跡・無視・リポジトリの外）2 個",
			"コミットしていない変更がある 1 個",
		} {
			if !strings.Contains(got, want) {
				t.Errorf("version %q: missing %q in:\n%s", version, want, got)
			}
		}
	}
}

func TestRmImpactSymlinkSlashAndNoRecursive(t *testing.T) {
	t.Parallel()
	// macOS の一時フォルダ（/var/folders）は /private/var/folders への symlink。表示はリンク先の
	// 実際の場所なので、比べる側も実際の場所にする。
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	real := filepath.Join(dir, "real")
	if err := os.MkdirAll(filepath.Join(real, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(real, "sub", "x"), []byte("12345"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(real, filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	slash := impactOf(Input{Command: "rm", Args: []string{"-r", "link/"}, Cwd: dir}).text()
	if !strings.Contains(slash, "リンク先 "+real+" の中身を消します") || !strings.Contains(slash, "ファイル 1 個・フォルダ 2 個") {
		t.Fatalf("trailing slash:\n%s", slash)
	}
	plain := impactOf(Input{Command: "rm", Args: []string{"link"}, Cwd: dir}).text()
	if strings.Contains(plain, "リンク先") || !strings.Contains(plain, "シンボリックリンク 1 個") {
		t.Fatalf("plain link:\n%s", plain)
	}
	norec := impactOf(Input{Command: "rm", Args: []string{"real"}, Cwd: dir}).text()
	if !strings.Contains(norec, "-r が無いと消えません") {
		t.Fatalf("no -r:\n%s", norec)
	}
	unknown := impactOf(Input{Command: "rm", Args: []string{"-rf", "$X/*"}, Cwd: dir}).text()
	if !strings.Contains(unknown, "まだ確定していない") {
		t.Fatalf("unresolved:\n%s", unknown)
	}
}

func TestRmImpactCutsAtBudget(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	for k := range 50 {
		if err := os.WriteFile(filepath.Join(dir, strings.Repeat("f", k+1)), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	c := newImpactCounter()
	c.deadline = time.Now() // もう時間切れ
	c.walk(dir)
	if lines := strings.Join(c.summary("消える"), "\n"); !c.cut || !strings.Contains(lines, "少なくとも") || !strings.Contains(lines, "打ち切りました") {
		t.Fatalf("cut=%v\n%s", c.cut, lines)
	}
}

func TestMvImpactOverwrite(t *testing.T) {
	t.Parallel()
	dir := gitTestRepo(t, "")
	got := impactOf(Input{Command: "mv", Args: []string{"src/new.txt", "src/a.txt"}, Cwd: dir}).text()
	if !strings.Contains(got, "src/a.txt はもうあり、置き換わって元の中身は消えます") || !strings.Contains(got, "git で元に戻せる: 1 個") {
		t.Fatalf("overwrite:\n%s", got)
	}
	into := impactOf(Input{Command: "mv", Args: []string{"src/new.txt", "src/deep"}, Cwd: dir}).text()
	if !strings.Contains(into, "移す: src/new.txt → "+filepath.Join(dir, "src/deep/new.txt")) || strings.Contains(into, "置き換わって") {
		t.Fatalf("into dir:\n%s", into)
	}
	noclobber := impactOf(Input{Command: "mv", Args: []string{"-n", "src/new.txt", "src/a.txt"}, Cwd: dir}).text()
	if !strings.Contains(noclobber, "-n により移しません") {
		t.Fatalf("-n:\n%s", noclobber)
	}
}

func TestImpactChangedAfterSnapshot(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	p := filepath.Join(dir, "f")
	if err := os.WriteFile(p, []byte("one"), 0o644); err != nil {
		t.Fatal(err)
	}
	imp := impactOf(Input{Command: "rm", Args: []string{"f", "missing"}, Cwd: dir})
	if got := imp.changed(); len(got) != 0 {
		t.Fatalf("unchanged reported: %v", got)
	}
	// 作り直す（別の inode）と、変わったと分かる。現れたものも変わったとみなす。
	if err := os.Remove(p); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte("two!"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "missing"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if got := imp.changed(); len(got) != 2 {
		t.Fatalf("changed=%v", got)
	}
}

// 承認画面に影響が添えられ、承認のあとで対象が変わっていたら実行しない。
func TestAuthorizeRmImpactBoundToApproval(t *testing.T) {
	// Not parallel: it relies on real time or a per-user limit that other tests would disturb.
	root, env := tierAuthorizeRoot(t)
	// .. を含む rm は確認になる。
	work := t.TempDir()
	if err := os.Mkdir(filepath.Join(work, "x"), 0o755); err != nil {
		t.Fatal(err)
	}
	victim := filepath.Join(work, "data.txt")
	if err := os.WriteFile(victim, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	i := Input{Command: "rm", Args: []string{work + "/x/../data.txt"}, Cwd: root, Env: env}
	i.Env["AI_GUARD_REQUEST_REASON"] = "古い出力を消すため"
	approve := "approve"
	var body string
	answer := func(mutate func()) Await {
		return func(p api.DecisionCreateParams, timeout time.Duration) (api.Decision, error) {
			if p.Body != nil {
				body = *p.Body
			}
			if mutate != nil {
				mutate()
			}
			return api.Decision{DecisionID: "d1", Status: "answered", Answer: &api.DecisionAnswer{OptionID: &approve}}, nil
		}
	}
	var out bytes.Buffer
	ok := Authorize(Config{}, root, i, "shim", &out, answer(nil))
	if !strings.Contains(body, "古い出力を消すため") || !strings.Contains(body, "実際に起きること") || !strings.Contains(body, "消える: ファイル 1 個") {
		t.Fatalf("body=%q", body)
	}
	if !ok {
		t.Fatalf("approved rm was stopped: %s", out.String())
	}
	out.Reset()
	ok = Authorize(Config{}, root, i, "shim", &out, answer(func() {
		_ = os.Remove(victim)
		_ = os.WriteFile(victim, []byte("replaced"), 0o644)
	}))
	// サーバーへ届かず承認を無効にできなかったときは、そう書く（黙って残さない）。
	if ok || !strings.Contains(out.String(), "承認のあとで対象が変わりました") || !strings.Contains(out.String(), "承認を無効にできませんでした") {
		t.Fatalf("changed target ran: ok=%v %s", ok, out.String())
	}
	asks := readAskLines(t, root)
	last := asks[len(asks)-1]
	if last.Outcome != OutcomeChangedAfterApproval || last.AskedHuman == nil || !*last.AskedHuman {
		t.Fatalf("last ask: %+v", last)
	}
}

// 実行時の見張り（行の判定）でも、変数を展開した後の対象を数える。
func TestAuthorizeLineRmImpactUsesExpandedArgs(t *testing.T) {
	// Not parallel: it relies on real time or a per-user limit that other tests would disturb.
	root, env := tierAuthorizeRoot(t)
	work := t.TempDir()
	if err := os.Mkdir(filepath.Join(work, "x"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(work, "data.txt"), []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	i := Input{Cwd: root, Env: env, runtimeLine: true, shellVariables: map[string]string{"T": work + "/x/../data.txt"}}
	i.Env["AI_GUARD_REQUEST_REASON"] = "古い出力を消すため"
	var body string
	reject := "reject"
	await := func(p api.DecisionCreateParams, timeout time.Duration) (api.Decision, error) {
		if p.Body != nil {
			body = *p.Body
		}
		return api.Decision{DecisionID: "d1", Status: "answered", Answer: &api.DecisionAnswer{OptionID: &reject}}, nil
	}
	var out bytes.Buffer
	if AuthorizeLine(Config{}, root, i, `rm "$T"`, &out, await) {
		t.Fatal("rejected line ran")
	}
	if !strings.Contains(body, "消える: ファイル 1 個") {
		t.Fatalf("body=%q out=%s", body, out.String())
	}
}

// 返事の後に数え直して増えた対象（承認画面で見せていないもの）だけを返す。
func TestImpactAddedListsOnlyNewTargets(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	a, b := filepath.Join(dir, "a.log"), filepath.Join(dir, "b.log")
	before := commandImpact{targets: []impactTarget{snapshotTarget(a)}}
	now := commandImpact{targets: []impactTarget{snapshotTarget(a), snapshotTarget(b), snapshotTarget(b)}}
	if got := before.added(now); len(got) != 1 || !strings.Contains(got[0], "b.log") {
		t.Fatalf("added=%v", got)
	}
	if got := now.added(before); len(got) != 0 {
		t.Fatalf("removed targets reported as added: %v", got)
	}
}

// index 版 4 の名前の圧縮は git 独自の可変長の数。前の名前と 128 字以上重なる長い名前でも読める。
func TestRmImpactIndexV4LongNames(t *testing.T) {
	t.Parallel()
	dir := gitTestRepo(t, "4")
	long := filepath.Join(dir, "src", strings.Repeat("d", 200))
	if err := os.MkdirAll(long, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"one.txt", "two.txt"} {
		if err := os.WriteFile(filepath.Join(long, name), []byte(name), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	cmd := exec.Command("git", "add", ".")
	cmd.Dir = dir
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("git add: %v %s", err, out)
	}
	got := impactOf(Input{Command: "rm", Args: []string{"-r", long}, Cwd: dir}).text()
	if !strings.Contains(got, "git で元に戻せる: 2 個") || strings.Contains(got, "分からない") {
		t.Fatalf("long v4 names:\n%s", got)
	}
}

// 壊れた index でも止まらない（パニックしない）。版 4 の長すぎる可変長の数も含む。
func TestParseGitIndexMalformed(t *testing.T) {
	t.Parallel()
	header := func(version uint32, count uint32) []byte {
		b := []byte("DIRC")
		b = binary.BigEndian.AppendUint32(b, version)
		return binary.BigEndian.AppendUint32(b, count)
	}
	entry := make([]byte, 62)
	v4 := append(append(header(4, 1), entry...), bytes.Repeat([]byte{0xff}, 10)...)
	v4 = append(v4, 0x01, 'x', 0)
	for name, data := range map[string][]byte{
		"empty":      nil,
		"short":      header(2, 1),
		"v4-varint":  v4,
		"huge-count": header(2, 1<<31),
		"v3-noname":  append(header(3, 1), entry...),
	} {
		if _, err := parseGitIndex("/r", data, 20, time.Now().Add(time.Second)); err == nil {
			t.Errorf("%s: parsed", name)
		}
	}
}

func FuzzParseGitIndex(f *testing.F) {
	f.Add([]byte("DIRC\x00\x00\x00\x04\x00\x00\x00\x01"))
	f.Add([]byte("DIRC\x00\x00\x00\x02\x00\x00\x00\x00TREE\x00\x00\x00\x00"))
	f.Fuzz(func(t *testing.T, data []byte) {
		_, _ = parseGitIndex("/r", data, 20, time.Now().Add(time.Second))
	})
}

// index が FIFO でも待ち続けない。
func TestReadGitIndexFIFODoesNotHang(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	gitDir := filepath.Join(dir, ".git")
	if err := os.Mkdir(gitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"index", "config"} {
		if err := syscall.Mkfifo(filepath.Join(gitDir, name), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	done := make(chan error, 1)
	go func() {
		_, err := readGitIndex(dir, gitDir, impactIndexBytes, time.Now().Add(time.Second))
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("FIFO index was read")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("readGitIndex hung on a FIFO")
	}
}

// .git も一緒に消すなら、git で戻せるとは言わない。リポジトリごと消すときも同じ。
func TestRmImpactWithGitDirIsNotRestorable(t *testing.T) {
	t.Parallel()
	dir := gitTestRepo(t, "")
	for _, args := range [][]string{{"-rf", "src", ".git"}, {"-rf", dir}} {
		got := impactOf(Input{Command: "rm", Args: args, Cwd: dir}).text()
		if strings.Contains(got, "git で元に戻せる") || !strings.Contains(got, "git の記録（.git）も一緒に消える") {
			t.Fatalf("%v:\n%s", args, got)
		}
	}
}

// 書き換えたあとで更新時刻だけ戻しても、戻せるとは言わない（ctime で分かる）。
func TestRmImpactRestoredMtimeIsModified(t *testing.T) {
	t.Parallel()
	dir := gitTestRepo(t, "")
	p := filepath.Join(dir, "src", "a.txt")
	info, err := os.Stat(p)
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(20 * time.Millisecond) // ctime が確実に進むよう少し待つ
	if err := os.WriteFile(p, []byte("AAAA"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(p, info.ModTime(), info.ModTime()); err != nil {
		t.Fatal(err)
	}
	got := impactOf(Input{Command: "rm", Args: []string{p}, Cwd: dir}).text()
	if strings.Contains(got, "git で元に戻せる") {
		t.Fatalf("restored mtime counted as clean:\n%s", got)
	}
}

// GNU の長いオプションの省略（--rec）や、-f・-n の後勝ち、まとめた -t も読む。
func TestImpactOptionParsing(t *testing.T) {
	t.Parallel()
	dir := gitTestRepo(t, "")
	if got := impactOf(Input{Command: "rm", Args: []string{"--rec", "src"}, Cwd: dir}).text(); strings.Contains(got, "-r が無いと") || !strings.Contains(got, "ファイル 5 個") {
		t.Fatalf("--rec:\n%s", got)
	}
	if got := impactOf(Input{Command: "mv", Args: []string{"-n", "-f", "src/new.txt", "src/a.txt"}, Cwd: dir}).text(); strings.Contains(got, "-n により") || !strings.Contains(got, "置き換わって") {
		t.Fatalf("-n -f:\n%s", got)
	}
	if got := impactOf(Input{Command: "mv", Args: []string{"-vt", "src/deep", "src/new.txt"}, Cwd: dir}).text(); !strings.Contains(got, "→ "+filepath.Join(dir, "src/deep/new.txt")) {
		t.Fatalf("-vt:\n%s", got)
	}
	if got := impactOf(Input{Command: "mv", Args: []string{"-tsrc/deep", "src/new.txt"}, Cwd: dir}).text(); !strings.Contains(got, "→ "+filepath.Join(dir, "src/deep/new.txt")) {
		t.Fatalf("-tDIR:\n%s", got)
	}
}

// 名前の改行で承認画面の行を偽れない。
func TestImpactQuotesControlCharacters(t *testing.T) {
	t.Parallel()
	got := impactOf(Input{Command: "rm", Args: []string{"x\n- git で元に戻せる: 99 個"}, Cwd: t.TempDir()}).text()
	if strings.Contains(got, "\n- git で元に戻せる") {
		t.Fatalf("forged line:\n%s", got)
	}
}

// 行にほかのコマンドもあるときは数えない（前の cd などで対象が変わるため）。
func TestAuthorizeLineMultiCommandSkipsImpact(t *testing.T) {
	t.Parallel()
	root, env := tierAuthorizeRoot(t)
	work := t.TempDir()
	if err := os.Mkdir(filepath.Join(work, "x"), 0o755); err != nil {
		t.Fatal(err)
	}
	i := Input{Cwd: root, Env: env, runtimeLine: true, shellVariables: map[string]string{"T": work + "/x/../data.txt"}}
	i.Env["AI_GUARD_REQUEST_REASON"] = "古い出力を消すため"
	var body string
	reject := "reject"
	await := func(p api.DecisionCreateParams, timeout time.Duration) (api.Decision, error) {
		if p.Body != nil {
			body = *p.Body
		}
		return api.Decision{DecisionID: "d1", Status: "answered", Answer: &api.DecisionAnswer{OptionID: &reject}}, nil
	}
	var out bytes.Buffer
	if AuthorizeLine(Config{}, root, i, `echo hi; rm "$T"`, &out, await) {
		t.Fatal("rejected line ran")
	}
	if !strings.Contains(body, "ほかのコマンドもあるため、数えていません") || strings.Contains(body, "ありません") {
		t.Fatalf("body=%q out=%s", body, out.String())
	}
}

// 名前が確定していない対象や、シンボリックリンクを通した .git があるときも「戻せる」とは言わない。
func TestRmImpactGitDirThroughUnresolvedOrLink(t *testing.T) {
	t.Parallel()
	dir := gitTestRepo(t, "")
	link := filepath.Join(t.TempDir(), "repo")
	if err := os.Symlink(dir, link); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(".git", filepath.Join(dir, "gl")); err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{
		{"-rf", "src", ".gi*"},
		{"-rf", "src", "$X"},
		{"-rf", link + "/.git", "src/a.txt"},
		{"-rf", "src/a.txt", "gl/"},
	} {
		got := impactOf(Input{Command: "rm", Args: args, Cwd: dir}).text()
		if strings.Contains(got, "git で元に戻せる") {
			t.Errorf("%v:\n%s", args, got)
		}
	}
}

// フォルダへ移すときは、フォルダそのものではなく移した先の名前を覚える（ほかの出入りで止めない）。
func TestMvIntoDirIgnoresOtherEntries(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "x"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(dir, "d"), 0o755); err != nil {
		t.Fatal(err)
	}
	imp := impactOf(Input{Command: "mv", Args: []string{"x", "d/"}, Cwd: dir})
	if err := os.WriteFile(filepath.Join(dir, "d", "other"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if got := imp.changed(); len(got) != 0 {
		t.Fatalf("changed=%v", got)
	}
}

// 対象が多くても本文は長くなりすぎない。数えた結果は先に出る。
func TestImpactTextIsCapped(t *testing.T) {
	t.Parallel()
	args := []string{"-f"}
	for k := range 500 {
		args = append(args, fmt.Sprintf("missing-%d", k))
	}
	got := impactOf(Input{Command: "rm", Args: args, Cwd: t.TempDir()}).text()
	if n := strings.Count(got, "\n"); n > impactMaxLines+2 || !strings.Contains(got, "行は省きました") {
		t.Fatalf("%d lines:\n%s", n, got)
	}
}
