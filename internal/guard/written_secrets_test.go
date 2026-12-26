package guard

import (
	"encoding/json"
	"strings"
	"testing"
)

// じかに書いた代入とヘッダーは、見せてよいと分かる値だけを残す。値はすべて架空のもの。
func TestRedactHidesWrittenAssignmentsAndHeaders(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ line, want string }{
		// 代入
		{`CARD_PIN=462801; rm /tmp/x`, `CARD_PIN=***; rm /tmp/x`},
		{`declare -x CARD_PIN=$'462802'; rm /tmp/x`, `declare -x CARD_PIN=***; rm /tmp/x`},
		{`export "CARD_PIN=462803" B='4 6'`, `export "CARD_PIN=***" B=***`},
		{`a="plum 04" make`, `a=*** make`},
		{`X=(plum04 /tmp/a "$Y")`, `X=(*** /tmp/a "$Y")`},
		{`X[2]=plum04; Y+=plum05`, `X[2]=***; Y+=***`},
		{`env -u HOME CARD_PIN=462801 make`, `env -u HOME CARD_PIN=*** make`},
		{`sudo -u root 'CARD_PIN=462801' make`, `sudo -u root 'CARD_PIN=***' make`},
		{`X=${Y:-plum04}`, `X=***`},
		{`X=ab/plum04`, `X=***`},
		{`X=/9jplum04/AB`, `X=***`},
		{`bash -c 'CARD_PIN=462801; rm /tmp/x'`, `bash -c 'CARD_PIN=***; rm /tmp/x'`},
		{`docker exec web sh -c "CARD_PIN=462801 make"`, `docker exec web sh -c "CARD_PIN=*** make"`},
		{`echo "$(CARD_PIN=462801 make)"`, `echo "$(CARD_PIN=*** make)"`},
		{`CARD_PIN=462801; mysql -p"$CARD_PIN"; bash run.sh "$CARD_PIN"; sudo login "$CARD_PIN"`, `CARD_PIN=***; mysql -p"$CARD_PIN"; bash run.sh "$CARD_PIN"; sudo login "$CARD_PIN"`},
		// 構文を分解できない行
		{`CARD_PIN=462801 make "`, `CARD_PIN=*** make "`},
		{`CARD_PIN='4628`, `CARD_PIN=***`},
		{`curl -H "X-Api-Key: plum04" 'x`, `curl -H "X-Api-Key: ***" 'x`},
		// 見せる値
		{`T=/tmp/a; T="$HOME/a b"; T=$X; T="$X$Y"; T=; T=../a; T=~/a; T=$((N+1))`, ``},
		{`PATH=/usr/bin:/bin:$PATH make`, ``},
		{`X=$(rm -rf /tmp/x); Y="a $(date)"`, ``},
		{`GIT_SSH_COMMAND='rm -rf /tmp/x' git fetch`, ``},
		{`X='rm -rf /tmp/x'; $X`, ``},
		{`X='rm -rf /tmp/x'; sudo $X`, ``},
		{`X='rm -rf /tmp/x'; eval "$X"`, ``},
		{`X='rm -rf /tmp/x' bash -c 'eval "$X"'`, ``},
		{`X='rm -rf /tmp/x'; trap "$X" EXIT`, ``},
		{`X='rm -rf /tmp/x'; echo "$X" | sh`, ``},
		{`X='rm -rf /tmp/x'; bash <<< "$X"`, ``},
		{`dd if=/dev/zero of=/tmp/x bs=1m; make V=1; echo CARD=1`, ``},
		// ヘッダー
		{`curl -X POST -H 'X-Api-Key: plum04' https://e.test`, `curl -X POST -H 'X-Api-Key: ***' https://e.test`},
		{`curl -H 'Authorization: Basic plum04' https://e.test`, `curl -H 'Authorization: Basic ***' https://e.test`},
		{`curl -sSH "X-Plum: plum04" --header="Cookie: a=plum04"`, `curl -sSH "X-Plum: ***" --header="Cookie: ***"`},
		{`curl '-HX-Plum: plum04' -H'X-Plum: plum04' '--header=X-Plum: plum04'`, `curl '-HX-Plum: ***' -H'X-Plum: ***' '--header=X-Plum: ***'`},
		{`curl -H X-Plum:plum04 -H X-Plum:\ plum04 -H "X-"Plum:plum04`, `curl -H X-Plum:*** -H X-Plum:*** -H ***`},
		{`curl -H 'X-Plum: a'"plum04" -H "X-Plum: plum04$Y"`, `curl -H 'X-Plum: ***' -H "X-Plum: ***"`},
		{`curl -H $'Accept: a\r\nX-Plum: plum04'`, `curl -H $'Accept: ***'`},
		{`ssh host "curl -H 'X-Plum: plum04' e.test"`, `ssh host "curl -H 'X-Plum: ***' e.test"`},
		{`curl -H 'Content-Type: application/json' -H "Accept: a/b" -H @file -H "$H" -H "X-Plum: $KEY" -H "Authorization: Bearer $T" -H "X-Plum: $(rm /tmp/x)"`, ``},
		{`grep -H plum04 a:b; sudo -H make`, ``},
	} {
		want := tc.want
		if want == "" {
			want = tc.line
		}
		i := Input{RawLine: tc.line, Cwd: "/"}
		got := i.redact(tc.line)
		if got != want {
			t.Errorf("redact(%q)\n got %q\nwant %q", tc.line, got, want)
		}
		if again := (Input{RawLine: got, Cwd: "/"}).redact(got); again != got {
			t.Errorf("not stable: %q then %q", got, again)
		}
	}
}

// 語に分かれた引数（シェルの行が無い呼び出し）と、行の一部を写した文でも同じ値を伏せる。
func TestRedactHidesWrittenValuesInArgvAndExcerpts(t *testing.T) {
	t.Parallel()
	i := Input{Command: "curl", Args: []string{"-X", "POST", "-H", "X-Api-Key: plum04", "-HX-Plum: plum05", "https://e.test"}, Cwd: "/"}
	if got := strings.Join(i.redactedArgv(), "|"); got != "curl|-X|POST|-H|X-Api-Key: ***|-HX-Plum: ***|https://e.test" {
		t.Errorf("argv: %s", got)
	}
	if got := i.redact("対象コマンド：" + i.Line()); strings.Contains(got, "plum0") || !strings.Contains(got, "https://e.test") {
		t.Errorf("target: %s", got)
	}
	env := Input{Command: "env", Args: []string{"CARD_PIN=462801", "make"}, Cwd: "/"}
	if got := strings.Join(env.redactedArgv(), "|"); got != "env|CARD_PIN=***|make" {
		t.Errorf("env argv: %s", got)
	}
	line := Input{RawLine: "N=4; CARD_PIN=462801 make", Cwd: "/"}
	if got := line.redact("理由：`CARD_PIN=462801 make` を MAIN=4 で動かします"); got != "理由：`CARD_PIN=*** make` を MAIN=4 で動かします" {
		t.Errorf("excerpt: %s", got)
	}
}

// 承認画面・判断待ちの記録・guard の記録・エージェントへの出力のどこにも残らない。
func TestWrittenSecretsStayOutOfEverySurface(t *testing.T) {
	for _, tc := range []struct {
		command string
		args    []string
		raw     string
	}{
		{"curl", []string{"-X", "POST", "https://e.test"}, "CARD_PIN=462801; curl -X POST https://e.test"},
		{"curl", []string{"-X", "POST", "-H", "X-Api-Key: 462801", "https://e.test"}, "curl -X POST -H 'X-Api-Key: 462801' https://e.test"},
		{"curl", []string{"-X", "POST", "-H", "X-Api-Key: 462801", "https://e.test"}, ""},
	} {
		p, out, record := presentationFixture(t, tc.command, tc.args, tc.raw, nil)
		if p.Origin == nil || !strings.Contains(p.Origin.Command, "***") {
			t.Fatalf("the approval does not show the masked command: %+v", p.Origin)
		}
		encoded, _ := json.Marshal(p)
		for name, value := range map[string]string{"decision": string(encoded), "feedback": out, "record": record} {
			if strings.Contains(value, "462801") {
				t.Errorf("%s of %q kept the value: %s", name, tc.raw, value)
			}
		}
	}
}
