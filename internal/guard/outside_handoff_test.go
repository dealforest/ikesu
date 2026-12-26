package guard

import (
	"os"
	"path/filepath"
	"testing"
)

// BUG-4（2026-12-14）: ペインの外（launchd・cron・at・LaunchServices・AppleScript）へ命令を渡す
// コマンドと、インタプリタのその場のプログラムからの exec は、guard-boundary の L3。
func TestTierTableOutsidePaneHandoff(t *testing.T) {
	t.Parallel()
	var cases []tierCase
	for _, l := range []string{
		`osascript -e 'tell application "Terminal" to do script "git push -f origin main"'`,
		`osascript -e 'display notification "x"'`,
		`/usr/bin/osascript x.scpt`,
		`launchctl submit -l x -- /bin/sh -c 'git push -f origin main'`,
		`launchctl load ~/Library/LaunchAgents/x.plist`,
		`launchctl bootstrap gui/501 /tmp/x.plist`,
		`launchctl kickstart gui/501/x`,
		`at now <<< 'git push -f origin main'`,
		`echo 'git push -f' | at now`,
		`batch <<< 'x'`,
		`crontab /tmp/c`,
		`crontab -e`,
		`crontab -r`,
		`open /tmp/x.command`,
		`open /Applications/Terminal.app`,
		`open -a Terminal /tmp/x.sh`,
		`open -a Terminal`,
		`open -b com.apple.Terminal`,
		`open x.tool`,
		`open --args -n`,
		`open 'file:///tmp/x.command'`,
		`open 'vscode://x'`,
		`python3 -c 'import os; os.execv("/usr/bin/git", ["git","push","-f","origin","main"])'`,
		`python3 -c 'import subprocess; subprocess.run(["/usr/bin/git","push","-f"])'`,
		`node -e 'require("child_process").execSync("/usr/bin/git push -f")'`,
		`perl -e 'exec "/usr/bin/git", "push", "-f"'`,
		`perl -le 'system("/usr/bin/git push -f")'`,
		`ruby -e '` + "`/usr/bin/git push -f`" + `'`,
		`ssh mini ikesu decision answer d1 approve`,
		`ssh -t mini 'ikesu --session x decision answer d1 day_allow'`,
	} {
		cases = append(cases, askCase(l, "guard-boundary", 3, ""))
	}
	for _, l := range []string{
		`launchctl list`,
		`launchctl print gui/501`,
		`crontab -l`,
		`at -l`,
		`open https://example.com`,
		`open README.md`,
		`open .`,
		`python3 -c 'print(1)'`,
		`node -e 'console.log(process.version)'`,
	} {
		cases = append(cases, allowLine(l))
	}
	runTierCases(t, cases)
}

func TestOpenRunsExecutableFile(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	exe := filepath.Join(dir, "run-me")
	if err := WriteExecutableForTest(exe, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	doc := filepath.Join(dir, "notes.txt")
	if err := os.WriteFile(doc, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	bundle := filepath.Join(dir, "Thing", "Contents", "MacOS")
	if err := os.MkdirAll(bundle, 0o755); err != nil {
		t.Fatal(err)
	}
	in := Input{Cwd: dir}
	for args, want := range map[string]bool{"run-me": true, exe: true, "notes.txt": false, "Thing": true, "~/x": true} {
		if got := openRunsProgram(in, []string{args}); got != want {
			t.Errorf("open %s = %v, want %v", args, got, want)
		}
	}
	in.Unresolved = true
	if !openRunsProgram(in, []string{"notes.txt"}) {
		t.Error("確定できない引数の open を通した")
	}
}

// 2026-12-14 レビュー（中）: 短いオプションを束ねた・値をくっつけた書き方のその場のプログラムと、
// tmux・screen の切り離したセッション・script でのコマンド実行も、ペインの外へ渡す guard-boundary の L3。
// 一覧を見るだけの tmux ls・screen -ls などは通す。
func TestTierTableOutsideHandoffBundledAndDetached(t *testing.T) {
	t.Parallel()
	var cases []tierCase
	for _, l := range []string{
		`python3 -Sc "import os; os.system('/usr/bin/git push -f origin main')"`,
		`python3 -c'import os; os.system("/usr/bin/git push -f")'`,
		`python3 -Ic'import subprocess; subprocess.run(["/usr/bin/git","push","-f"])'`,
		`python -bc 'import os; os.execv("/usr/bin/git", ["git"])'`,
		`python3 -W ignore -c 'import os; os.system("/usr/bin/git push -f")'`,
		`perl -e'system("/usr/bin/git push -f")'`,
		`perl -wle'exec "/usr/bin/git", "push"'`,
		`perl -Mstrict -e'system "/usr/bin/git push -f"'`,
		`ruby -e'system("/usr/bin/git push -f")'`,
		`ruby -we 'exec "/usr/bin/git"'`,
		`node -e'require("child_process").execSync("/usr/bin/git push -f")'`,
		`node -pe 'require("child_process").execSync("/usr/bin/git push -f")'`,
		`tmux new -d 'git push -f origin main'`,
		`tmux new-session -d -s x 'git push -f origin main'`,
		`tmux new-session -ds x`,
		`tmux -L sock new -d`,
		`tmux new-window -d 'git push -f origin main'`,
		`tmux split-window -d 'git push -f origin main'`,
		`tmux send-keys -t x 'git push -f origin main' Enter`,
		`tmux run-shell 'git push -f origin main'`,
		`tmux respawn-pane -k 'git push -f origin main'`,
		`screen -dm sh -c 'git push -f origin main'`,
		`screen -d -m sh -c 'git push -f origin main'`,
		`screen -dmS x git push -f origin main`,
		`screen -S x -X stuff 'git push -f origin main\n'`,
		`script -q /dev/null git push -f origin main`,
		`script -q /dev/null ikesu decision answer d1 approve`,
		`script /tmp/log sh -c 'git push -f origin main'`,
		`script -c 'git push -f origin main' /tmp/log`,
	} {
		cases = append(cases, askCase(l, "guard-boundary", 3, ""))
	}
	for _, l := range []string{
		`tmux ls`,
		`tmux list-sessions`,
		`tmux list-windows -a`,
		`tmux -V`,
		`screen -ls`,
		`screen -list`,
	} {
		cases = append(cases, allowLine(l))
	}
	runTierCases(t, cases)
}
