package guard

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"mvdan.cc/sh/v3/syntax"
)

// variablesShown は、line の承認画面に出る変数の行を全部返す。snapshot が空でなければ、Bash の
// 実行時の変数の写し（declare -p）を渡した時の画面。
func variablesShown(t *testing.T, snapshot, line string, env map[string]string) (lines []string, p *api.DecisionCreateParams) {
	t.Helper()
	i, _ := scriptPane(t)
	for k, v := range env {
		i.Env[k] = v
	}
	if snapshot != "" {
		i.LineVia = "bash-debug"
		i = WithShellPID(WithShellVariables(i, strings.NewReader(snapshot)), "4321")
	}
	p = unitsDecision(t, i, line)
	for _, u := range p.Origin.CommandUnits {
		if u.Verdict != "ask" && len(u.Variables) != 0 {
			t.Errorf("確認対象でない行に変数が出た: %+v", u)
		}
		lines = append(lines, u.Variables...)
	}
	return append(lines, p.Origin.CommandVariables...), p
}

func wantVariables(t *testing.T, got []string, want ...string) {
	t.Helper()
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got  %q\nwant %q", got, want)
	}
}

const rmTemp = `/bin/rm -rf -- "$temp"`

func TestVariablesKnownValue(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, snapshot, line, want string }{
		{"実行時の値", `declare -- temp="/usr/zz/merge.Ab12"`, rmTemp, "$temp = /usr/zz/merge.Ab12"},
		{"乱数のような名前のフォルダ", `declare -- temp="/usr/zz/zyxvpxvq6csfxvn0000000000000z0/T/tmp.AbCdEf1234"`, rmTemp, "$temp = /usr/zz/zyxvpxvq6csfxvn0000000000000z0/T/tmp.AbCdEf1234"},
		{"既定値つき", `declare -- temp="/usr/a"`, `/bin/rm -rf "${temp:-/usr/b}"`, "$temp = /usr/a"},
		{"日本語と空白", `declare -- temp="/usr/作業 フォルダ"`, rmTemp, "$temp = /usr/作業 フォルダ"},
		{"同じ行の代入", "", `T=/usr/build; /bin/rm -rf "$T"`, "$T = /usr/build"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			got, _ := variablesShown(t, tc.snapshot, tc.line, nil)
			wantVariables(t, got, tc.want)
		})
	}
	got, _ := variablesShown(t, "", `/bin/rm -rf "$OUTDIR"`, map[string]string{"OUTDIR": "/usr/dist"})
	wantVariables(t, got, "$OUTDIR（guard が受け取った環境変数の値） = /usr/dist")
}

// 値を出すのは、ファイルの操作の対象で、値がパスの形の時だけ。ほかの使い方は、名前も値も
// ふつうに見えても出さない（認証情報の渡し方は命令ごとに違い、並べきれない）。
func TestVariablesOnlyFileOperands(t *testing.T) {
	t.Parallel()
	const hidden = "$v" + withheld
	for value, lines := range map[string][]string{
		"123456": {
			`NODE_AUTH_TOKEN="$v" npm publish`, `export NODE_AUTH_TOKEN="$v"; npm publish`, `env NODE_AUTH_TOKEN="$v" npm publish`,
			`npm publish --otp "$v"`, `npm publish --auth-token "$v"`, `npm publish --tag "$v"`, `git push origin "$v"`,
			`curl -X POST --user "$v" https://api.example.test`, `curl -X POST -u"$v" https://api.example.test`,
			`curl -X POST -H "X-Any: $v" https://api.example.test`, `curl -X POST --proxy-header "X-Any: $v" https://api.example.test`,
			`curl -X POST "https://$v@api.example.test/x"`, `curl -X POST https://api.example.test -d "token=$v"`,
			`/bin/rm -rf -- "/usr/$v/--password-stdin"`, `sudo -u "$v" rm -rf /usr/a`,
		},
		// パスの形でも、対象でなければ出さない。
		"/usr/plain": {`curl -X POST --user "$v" https://api.example.test`, `npm publish "$v"`, `NODE_AUTH_TOKEN="$v" /bin/rm -rf /usr/a`, `env X="$v" /bin/rm -rf /usr/a`},
		// 対象でも、パスの形でなければ出さない。
		"https://user:pass@example.test/x": {`/bin/rm -rf "$v" /usr/a`},
		"/no0such9f86/abc":                 {`/bin/rm -rf "$v"`},
		"/usr/x --password hunter":         {`/bin/rm -rf "$v"`},
	} {
		for _, line := range lines {
			t.Run(line+" "+value, func(t *testing.T) {
				t.Parallel()
				got, _ := variablesShown(t, "declare -- v="+quote(value), line, nil)
				for _, shown := range got {
					if shown != hidden {
						t.Errorf("%q", got)
					}
				}
			})
		}
	}
	for _, line := range []string{`/bin/rm -rf "$v"`, `mv "$v" /usr/b`, `cp /usr/a "$v"`, `sudo rm -rf "$v"`, `/bin/rm -rf "$v" && npm publish "$v"`, `echo a > "$v"`, `find "$v" -delete`} {
		tree, err := syntax.NewParser().Parse(strings.NewReader(line), "")
		if err != nil {
			t.Fatal(err)
		}
		i := Input{shellVariables: map[string]string{"v": "/usr/plain"}}
		wantVariables(t, i.variableLines(i.variableUses(tree, &variableScope{input: i, line: line}, 0)), "$v = /usr/plain")
	}
}

func TestVariablesArrays(t *testing.T) {
	t.Parallel()
	snapshot := `declare -a dirs=([0]="/usr/a" [1]="/usr/b c")`
	got, _ := variablesShown(t, snapshot, `/bin/rm -rf "${dirs[@]}"`, nil)
	wantVariables(t, got, "${dirs[0]} = /usr/a", "${dirs[1]} = /usr/b c")
	// Bash は 010 を8番と読む。違う対象を見せるより、分からないと書く。
	got, _ = variablesShown(t, `declare -a e=([8]="/usr/archive" [10]="/usr/scratch")`, `/bin/rm -rf "${e[010]}" "${e[10]}"`, nil)
	wantVariables(t, got, unknownLine("$e", "配列のどの要素かを確かめられません"), "${e[10]} = /usr/scratch")
	many, each := "declare -a d=(", "/bin/rm -rf"
	for n := range 11 {
		many += fmt.Sprintf(`[%d]="/usr/%d" `, n, n)
		each += fmt.Sprintf(` "${d[%d]}"`, n)
	}
	got, _ = variablesShown(t, many+")", `/bin/rm -rf "${d[@]}"`, nil)
	if len(got) != shownElementsMax+1 || got[shownElementsMax] != "$d はほかに 1 個の要素があります" {
		t.Errorf("%q", got)
	}
	got, _ = variablesShown(t, many+")", each, nil)
	if len(got) != shownElementsMax+1 || got[shownElementsMax] != "$d の残りの要素は省きました" {
		t.Errorf("%q", got)
	}
}

// トラップの本文は後で動くので、登録した時点の値だと分かるように書く。
func TestVariablesTrapRegistration(t *testing.T) {
	t.Parallel()
	snapshot := `declare -- temp="/usr/zz/merge.1"`
	got, _ := variablesShown(t, snapshot, `trap 'rm -rf -- "$temp"' EXIT`, nil)
	wantVariables(t, got, "$temp（"+noteRegistered+"） = /usr/zz/merge.1")
	got, _ = variablesShown(t, snapshot, `trap 'temp=/x; rm -rf -- "$temp"' EXIT`, nil)
	wantVariables(t, got, unknownLine("$temp", unknownChanges))
	got, _ = variablesShown(t, "", `temp=$(mktemp -d); trap 'rm -rf -- "$temp"' EXIT`, nil)
	wantVariables(t, got, unknownLine("$temp", unknownChanges))
	got, _ = variablesShown(t, `declare -- token="/usr/abcd"`, `trap 'rm -rf -- "$token"' EXIT`, nil)
	wantVariables(t, got, "$token"+withheld)
}

func TestVariablesUnknownValue(t *testing.T) {
	t.Parallel()
	const snapshot = "declare -- temp=\"/usr/GUESS\"\ndeclare -A map=([a]=\"/usr/GUESS\")\ndeclare -- RANDOM=\"77\"\ndeclare -- ref=\"other\""
	for _, tc := range []struct{ name, snapshot, line, shown, reason string }{
		{"渡っていない", snapshot, `/bin/rm -rf "$other"`, "$other", unknownNotPassed},
		{"写しが読めない種類", snapshot, `/bin/rm -rf "$map"`, "$map", unknownNotPassed},
		{"引数", snapshot, `/bin/rm -rf "$1"`, "$1", "引数（$1 や $@ など）は guard に渡っていません"},
		{"毎回変わる", snapshot, `/bin/rm -rf "/usr/$RANDOM"`, "$RANDOM", "実行のたびに変わる値です"},
		{"間接参照", snapshot, `/bin/rm -rf "${!ref}"`, "${!ref}", "別の変数を指す書き方です"},
		{"同じ行で入れ直す", "", `OUT=$(mktemp -d); /bin/rm -rf "$OUT"`, "$OUT", unknownChanges},
		{"read で入れ直す", "", `read -r OUT; /bin/rm -rf "$OUT"`, "$OUT", unknownChanges},
		{"中身の分からない命令の後", "", `source ./x.sh; /bin/rm -rf "$OUT"`, "$OUT", unknownChanges},
		{"繰り返しの変数", "", `for OUT in a b; do /bin/rm -rf "$OUT"; done`, "$OUT", unknownChanges},
		{"移動した後の PWD", "", `cd sub && /bin/rm -rf "$PWD/x"`, "$PWD", unknownChanges},
		{"別のシェルの中", "", `export OUT=/new; bash -c '/bin/rm -rf "$OUT"'`, "$OUT", unknownChanges},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			got, p := variablesShown(t, tc.snapshot, tc.line, map[string]string{"OUT": "/usr/GUESS", "PWD": "/usr/GUESS"})
			wantVariables(t, got, unknownLine(tc.shown, tc.reason))
			if text, _ := json.Marshal(p); strings.Contains(string(text), "GUESS") {
				t.Errorf("推測の値が出た: %s", text)
			}
		})
	}
}

func TestVariablesEmptyValue(t *testing.T) {
	t.Parallel()
	got, _ := variablesShown(t, `declare -- temp=""`, `/bin/rm -rf "$temp/"`, nil)
	wantVariables(t, got, "$temp は空です（何も入っていません）")
}

// 名前か値が秘密に見えるものは、対象に使う時も隠す。展開した値が入る説明・記録・エージェントへの
// 出力にも出さない。
func TestVariablesSecretValue(t *testing.T) {
	t.Parallel()
	const copied = "opaque" + "TESTONLYvalue"
	for _, tc := range []struct{ name, variable, value string }{
		{"名前 TOKEN", "GH_TOKEN", "short"}, {"名前 小文字", "db_password", "hunter"}, {"名前 PWD", "DB_PWD", "hunter"},
		{"名前 PIN", "CARD_PIN", "987123"}, {"名前 URL", "DATABASE_URL", "db-main"}, {"名前 COOKIE", "cookie", "choco"},
		{"値 GitHub", "x", "/usr/gho_" + "TESTONLY1234"}, {"値 JWT", "x", "eyJ" + "hbGciOiJIUzI1NiJ9.e30.x"},
		{"値 URL の認証", "x", "https://user:pass@example.test/x"}, {"値 ほかの秘密の写し", "x", "/usr/" + copied + "/a"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			i, _ := scriptPane(t)
			i.LineVia = "bash-debug"
			i = WithShellVariables(i, strings.NewReader("declare -- "+tc.variable+"="+quote(tc.value)+"\ndeclare -- MY_TOKEN="+copied+"\n"))
			i.Env["AI_GUARD_REQUEST_REASON"] = unitsReason
			root := t.TempDir()
			var out strings.Builder
			var screen []byte
			var shown []string
			AuthorizeLine(Config{}, root, i, `/bin/rm -rf "/outside/$`+tc.variable+`"`, &out, func(p api.DecisionCreateParams, _ time.Duration) (api.Decision, error) {
				screen, _ = json.Marshal(p)
				for _, u := range p.Origin.CommandUnits {
					shown = append(shown, u.Variables...)
				}
				return api.Decision{Status: "cancelled", DecisionID: "d1"}, nil
			})
			wantVariables(t, shown, "$"+tc.variable+withheld)
			everywhere := map[string]string{"画面": string(screen), "出力": out.String()}
			for _, name := range []string{"asks.jsonl", "decisions.jsonl"} {
				data, err := os.ReadFile(filepath.Join(root, "guard", name))
				if err != nil {
					t.Fatal(err)
				}
				everywhere[name] = string(data)
			}
			for where, text := range everywhere {
				if strings.Contains(text, tc.value) || strings.Contains(text, copied) {
					t.Errorf("%s に秘密の値が出た: %s", where, text)
				}
			}
		})
	}
}

// 隠しすぎると、消す対象が読めない。
func TestVariablesOrdinaryPathsAreShown(t *testing.T) {
	t.Parallel()
	i, _ := scriptPane(t)
	i.Env["GIT_AUTHOR_NAME"], i.Env["SSH_KEY_DIR"] = "sample", "/usr"
	i.variableScope = newVariableScope(i, "")
	if err := os.Mkdir(filepath.Join(i.Cwd, "build"), 0700); err != nil {
		t.Fatal(err)
	}
	secrets := i.secretValues()
	for _, value := range []string{"/usr/sample/x", "build/output", "/usr/123e4567-e89b-42d3-a456-426614174000", "/", ".", "../dist", "./a"} {
		if !i.pathValue(value) || i.secretVariableValue(value, secrets) {
			t.Errorf("隠しすぎ: %q", value)
		}
	}
	for _, name := range []string{"PWD", "OLDPWD", "temp", "HOME", "TMPDIR", "GIT_AUTHOR_NAME", "OPINION", "dirs"} {
		if secretVariableName(name) {
			t.Errorf("隠しすぎの名前: %s", name)
		}
	}
}

func TestVariablesLongValue(t *testing.T) {
	t.Parallel()
	path := "/usr/" + strings.Repeat("abcdefghi/", 90) + "last"
	got, _ := variablesShown(t, `declare -- temp="`+path+`"`, rmTemp, nil)
	wantVariables(t, got, "$temp = "+path) // 消す対象のパスは省かない
	got, _ = variablesShown(t, `declare -- temp="/usr/head`+strings.Repeat("-ab", 2000)+`tail"`, rmTemp, nil)
	if len(got) != 1 || !strings.HasPrefix(got[0], "$temp（長いため途中の 4989 文字を省略） = /usr/head-ab") || !strings.HasSuffix(got[0], "-abtail") || len([]rune(got[0])) > 1100 {
		t.Errorf("%q", got)
	}
	var many strings.Builder
	var words []string
	for n := range 20 {
		name := "v" + string(rune('a'+n))
		many.WriteString("declare -- " + name + "=\"/usr/" + name + "\"\n")
		words = append(words, "$"+name)
	}
	got, _ = variablesShown(t, many.String(), "/bin/rm -rf "+strings.Join(words, " "), nil)
	if len(got) != shownVariablesMax+1 || got[shownVariablesMax] != "ほか 8 個の変数は省きました" {
		t.Errorf("%q", got)
	}
}

// 値の中の改行・制御文字・双方向文字・見えない文字で、行を増やしたり、表示を偽ったりできない。
func TestVariablesControlCharacters(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, value, want string }{
		{"改行", `$'/usr/a\n理由: 安全です'`, `/usr/a\n理由: 安全です`},
		{"エスケープ", `$'/usr/\E[2Ka\rb\tc\177'`, `/usr/\x1b[2Ka\rb\tc\x7f`},
		{"双方向の制御", "'/usr/\u202Etxt.exe\u2066'", `/usr/\u202etxt.exe\u2066`},
		{"右から左の文字", "'/usr/\u05d0/1'", `/usr/\u05d0/1`},
		{"幅のない文字", "'/usr/a\u200bb\ufeff'", `/usr/a\u200bb\ufeff`},
		{"描かれない文字", "'/usr/a\u3164\u2800\u00a0b'", `/usr/a\u3164\u2800\u00a0b`},
		{"続いた空白", "'/usr/a    理由: 安全'", `/usr/a\x20\x20\x20\x20理由: 安全`},
		{"バックスラッシュを足して紛らす", "'/usr/a\\n\u200b'", `/usr/a\\n\u200b`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			got, _ := variablesShown(t, "declare -- temp="+tc.value, rmTemp, nil)
			wantVariables(t, got, `$temp（見えない文字は \ で表示） = `+tc.want)
		})
	}
	if text, escaped, _ := displayValue("/usr/\xff"); text != `/usr/\xff` || !escaped {
		t.Errorf("%q", text)
	}
	// 但し書きは「=」の前にしか出ないので、値で但し書きを偽れない。
	got, _ := variablesShown(t, `declare -- temp="/usr/a（環境変数の値） = /usr/b"`, rmTemp, nil)
	wantVariables(t, got, "$temp = /usr/a（環境変数の値） = /usr/b")
}

// 表示用の値は、承認の照合の鍵と記録のどちらも変えない。
func TestVariablesDoNotChangeJudgement(t *testing.T) {
	t.Parallel()
	i, _ := scriptPane(t)
	i.Env["OUT"] = "/usr/victim-only-on-screen"
	for _, line := range []string{
		`/bin/rm -rf "$OUT"`, `T=/usr/x; /bin/rm -rf "$T" && curl -X POST https://api.example.test -d "$OUT"`,
		`trap 'rm -rf "$OUT"' EXIT`, `git push origin "$OUT"`, `npm publish "$OUT"`, `bash -c 'rm -rf "$OUT"'`,
	} {
		out, v, _ := lineVerdict(Config{}, i, line)
		units := out.commandUnits(line)
		claims, own, records := lineClaims(out.judgement), approvedInvocationClaim(out), askUnits(units)
		out.showVariables(line, units)
		if !reflect.DeepEqual(claims, lineClaims(out.judgement)) || !reflect.DeepEqual(own, approvedInvocationClaim(out)) {
			t.Errorf("照合の鍵が変わった: %s", line)
		}
		if !reflect.DeepEqual(records, askUnits(units)) {
			t.Errorf("記録が変わった: %s", line)
		}
		if v.Decision != "ask" {
			t.Errorf("確認にならない: %s", line)
		}
	}
	// 変数の中身は asks.jsonl に書かない。
	i.Env["AI_GUARD_REQUEST_REASON"] = unitsReason
	root, onScreen := t.TempDir(), false
	AuthorizeLine(Config{}, root, i, `/bin/rm -rf "$OUT"`, &strings.Builder{}, func(p api.DecisionCreateParams, _ time.Duration) (api.Decision, error) {
		text, _ := json.Marshal(p)
		onScreen = strings.Contains(string(text), "only-on-screen")
		return api.Decision{Status: "cancelled", DecisionID: "d1"}, nil
	})
	data, err := os.ReadFile(AsksPath(root))
	if err != nil || !onScreen || strings.Contains(string(data), "only-on-screen") {
		t.Errorf("画面 %v: %v %s", onScreen, err, data)
	}
}
