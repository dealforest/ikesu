package guard

import (
	"bytes"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

func TestGuardSpaceGrantClass(t *testing.T) {
	t.Parallel()
	f := t.TempDir()
	home, state, work := filepath.Join(f, "home"), filepath.Join(f, "state"), filepath.Join(f, "work")
	for _, dir := range []string{home, filepath.Join(state, "guard"), filepath.Join(work, "repo/.git"), filepath.Join(work, "sub"), filepath.Join(home, ".ssh")} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	for _, path := range []string{filepath.Join(work, "file"), filepath.Join(work, "repo/.git/config")} {
		if err := os.WriteFile(path, []byte("fixture"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(home, filepath.Join(work, "home-link")); err != nil {
		t.Fatal(err)
	}
	input := Input{Cwd: work, Env: map[string]string{"HOME": home, "PATH": "/usr/bin:/bin"}, GuardRoot: filepath.Join(state, "guard")}
	for _, tc := range []struct {
		name    string
		command string
		args    []string
		class   string
	}{
		{"rm", "rm", []string{work + "/sub/../file"}, "rm"},
		{"mv", "mv", []string{work + "/sub/../file", filepath.Join(work, "dest")}, "mv"},
		{"symlink", "rm", []string{filepath.Join(work, "home-link")}, ""},
		{"rm-root", "rm", []string{"/"}, ""},
		{"rm-home", "rm", []string{home}, ""},
		{"mv-ssh", "mv", []string{home + "/../home/.ssh", work + "/keys"}, ""},
		{"mv-config-ikesu", "mv", []string{work + "/sub/../file", home + "/.config/ikesu"}, ""},
		{"guard-state", "rm", []string{state}, ""},
		{"guard-glob", "rm", []string{state + "/guar?"}, ""},
		{"grant-file", "touch", []string{state + "/" + api.GuardGrantsFilename}, ""},
		{"git-contents", "rm", []string{work + "/repo/.git/config"}, ""},
		{"git-root", "mv", []string{work + "/repo", work + "/moved"}, ""},
		{"timeout", "timeout", []string{"5", "/bin/echo", "ok"}, "delegate"},
		{"stdbuf", "stdbuf", []string{"-oL", "/bin/echo", "ok"}, "delegate"},
		{"arch", "arch", []string{"/bin/echo", "ok"}, "delegate"},
		{"setsid", "setsid", []string{"/bin/echo", "ok"}, "delegate"},
		{"ionice", "ionice", []string{"/bin/echo", "ok"}, "delegate"},
		{"xargs", "xargs", []string{"-0", "/bin/echo"}, "delegate"},
		{"find", "find", []string{".", "-exec", "/bin/echo", "{}", ";"}, "delegate"},
		{"timeout-push", "timeout", []string{"5", "/usr/bin/git", "push"}, "delegate"},
		{"timeout-deploy", "timeout", []string{"5", "wrangler", "deploy"}, "delegate"},
		{"timeout-protected-rm", "timeout", []string{"5", "rm", home + "/.ssh"}, "delegate"},
		{"xargs-push", "xargs", []string{"git", "push"}, "delegate"},
		{"xargs-deploy", "xargs", []string{"wrangler", "deploy"}, "delegate"},
		{"xargs-rm", "xargs", []string{"rm", "/"}, "delegate"},
		{"find-push", "find", []string{".", "-exec", "git", "push", ";"}, "delegate"},
		{"find-deploy", "find", []string{".", "-exec", "wrangler", "deploy", ";"}, "delegate"},
		{"find-rm", "find", []string{".", "-exec", "rm", "/", ";"}, "delegate"},
		{"find-mixed", "find", []string{".", "-exec", "echo", "{}", ";", "-exec", "git", "push", ";"}, "delegate"},
		{"sudo", "sudo", []string{"echo", "ok"}, "delegate"},
		{"doas", "doas", []string{"echo", "ok"}, "delegate"},
		{"chroot", "chroot", []string{"/", "echo", "ok"}, "delegate"},
		{"eval", "eval", []string{"$BODY"}, "delegate"},
		{"source", "source", []string{"opaque.sh"}, "delegate"},
		{"dot", ".", []string{"opaque.sh"}, "delegate"},
		{"debug-trap", "trap", []string{":", "DEBUG"}, ""},
		{"err-trap", "trap", []string{":", "ERR"}, ""},
		{"return-trap", "trap", []string{":", "RETURN"}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			in := input
			in.Command, in.Args = tc.command, tc.args
			v := Evaluate(Config{}, in)
			if v.Decision != "ask" || v.GrantClass != tc.class {
				t.Fatalf("verdict %+v; want ask with class %q", v, tc.class)
			}
			if (tc.name == "guard-glob" || tc.name == "grant-file") && v.Rule != "guard-boundary" {
				t.Fatalf("protected state was not classified as a guard boundary: %+v", v)
			}
		})
	}
	_, unresolved, _ := lineVerdict(Config{}, input, `rm "$UNKNOWN_TARGET"`)
	if unresolved.Decision != "ask" || unresolved.GrantClass != "" {
		t.Fatalf("unresolved rm: %+v", unresolved)
	}
	in := input
	in.trapRegistration = true
	_, verdict, _ := lineVerdict(Config{}, in, "unknown_trap_function")
	if verdict.GrantClass != "trap" || verdict.Decision != "ask" {
		t.Fatalf("opaque ordinary trap: %+v", verdict)
	}
	_, verdict, _ = lineVerdict(Config{}, in, "unknown_trap_function; unset _ikesu_guard_debug")
	for _, ask := range verdict.spaceAsks {
		if ask.tier == TierL3 && ask.class == "" {
			return
		}
	}
	t.Fatalf("protected trap body became grantable: %+v", verdict)
}

func TestGuardSpaceGrantAuthorization(t *testing.T) {
	t.Parallel()
	root, env := tierAuthorizeRoot(t)
	dir := t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, "sub"), 0700); err != nil {
		t.Fatal(err)
	}
	victim := dir + "/sub/../victim"
	if err := os.WriteFile(victim, []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	env["AI_GUARD_REQUEST_REASON"] = "隔離したファイルの整理を確認する"
	i := Input{Cwd: dir, Env: env, SpaceIdentity: &api.GuardIdentityResult{Match: true, WorkspaceID: "w1", WorkspaceGeneration: "generation"}}
	rm := "rm " + victim
	mv := "mv " + victim + " " + dir + "/dest"
	http := "curl -X POST https://example.invalid/api"
	l2 := "gh api -X POST repos/example/example/issues"
	l1 := "git clean -fd"
	fire := func(in Input, line string, wantAllow bool, wantOptions []string) {
		t.Helper()
		var got []string
		var out bytes.Buffer
		await := func(p api.DecisionCreateParams, _ time.Duration) (api.Decision, error) {
			for _, option := range p.Options {
				got = append(got, option.ID)
			}
			if idx := slices.Index(got, api.GuardSpace12h); idx >= 0 &&
				(!strings.Contains(p.Options[idx].Label, "このスペース") || len(p.GuardGrantClasses) == 0) {
				t.Errorf("opaque grant options: %+v", p)
			}
			if short := slices.Contains(got, api.GuardSpace10m); len(p.GuardGrantClasses) != 0 && short == slices.Contains(got, api.GuardSpace12h) {
				t.Errorf("grant classes need short or long space options: %+v", p)
			}
			return api.Decision{Status: "cancelled"}, nil
		}
		if allowed := AuthorizeLine(Config{}, root, in, line, &out, await); allowed != wantAllow || !slices.Equal(got, wantOptions) {
			t.Fatalf("%s: allowed=%v options=%v output=%s; want %v %v", line, allowed, got, &out, wantAllow, wantOptions)
		}
	}
	// The space grants replace the day permit where they are offered.
	l2SpaceOpts := append(append([]string{"approve"}, api.GuardSpaceOptions...), "reject")
	l2Opts := []string{"approve", "day_allow", "reject"}
	plainOpts := append(append([]string{"approve"}, api.GuardSpaceShortOptions...), "reject")
	// L3（rm・mv・source・trap など）と、L3 の ask を含む行は、10・20・30分だけ任せられる。
	fire(i, rm, false, plainOpts)
	fire(i, rm+"; "+mv, false, plainOpts)
	fire(i, rm+"; aws --profile p --endpoint-url https://example.com s3 ls", false, plainOpts)
	fire(i, "source ./opaque.sh", false, plainOpts)
	fire(i, rm+"; "+http, false, plainOpts)
	fire(i, http, false, l2SpaceOpts)
	fire(i, http+"; "+l2, false, l2SpaceOpts)
	fire(i, "trap : DEBUG", false, plainOpts)
	i.SpaceIdentity.Match = false
	fire(i, http, false, l2Opts)
	i.SpaceIdentity.Match = true
	// この変更の前に記録した L3 の class（rm）の許可は、L3 の行を通さない。
	i.SpaceIdentity.SpaceGrants = []api.GuardSpaceGrant{{Class: "rm", Expires: time.Now().Add(time.Hour)}}
	fire(i, rm, false, plainOpts)
	fire(i, rm+"; "+l1, false, plainOpts)
	// L2 の許可は L2 の行を通す。L3 の ask を含む行は、L2 までの許可では通さない。
	i.SpaceIdentity.SpaceGrants = []api.GuardSpaceGrant{{Class: "http-write", Expires: time.Now().Add(time.Hour)}, {Class: "rm", Expires: time.Now().Add(time.Hour)}}
	fire(i, http+"; "+l1, true, nil)
	fire(i, rm+"; "+http, false, plainOpts)
	fire(i, http+"; "+l2, false, l2SpaceOpts)
	_, v, _ := lineVerdict(Config{}, i, l2)
	if err := WriteApproval(tempApprovalFile(root), v.GrantKeys[0].Temp, time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	fire(i, http+"; "+l2, true, nil)
	i.SpaceIdentity.SpaceGrants[0].Expires = time.Now().Add(-time.Second)
	fire(i, http, false, l2SpaceOpts)
	i.SpaceIdentity.SpaceGrants[0].Expires = time.Now().Add(time.Hour)
	records := readAskLines(t, root)
	var allowed int
	for _, r := range records {
		if r.Outcome == OutcomeSpaceGrantAllow {
			allowed++
			if r.AllowedBy != "space-grant" || r.Workspace != "w1" || len(r.SpaceGrants) != 1 || r.SpaceGrants[0].Class != "http-write" ||
				r.AskedHuman == nil || *r.AskedHuman || r.RequestReason == "" {
				t.Errorf("audit record %+v", r)
			}
		}
	}
	if allowed != 2 {
		t.Fatalf("want two separate allow records, got %d", allowed)
	}
	if err := os.Remove(AsksPath(root)); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(AsksPath(root), 0700); err != nil {
		t.Fatal(err)
	}
	fire(i, http, false, nil)
}

func TestGuardSpaceReviewBoundaries(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	state := filepath.Join(root, "state")
	for _, name := range []string{"state/guard", "sub", "home/Library/LaunchAgents"} {
		if err := os.MkdirAll(filepath.Join(root, name), 0700); err != nil {
			t.Fatal(err)
		}
	}
	victim := filepath.Join(root, "victim")
	if err := os.WriteFile(victim, []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	i := Input{Cwd: root, Env: map[string]string{"HOME": filepath.Join(root, "home")}, GuardRoot: filepath.Join(state, "guard")}
	for _, line := range []string{
		`trap '$(cat fixture)' EXIT`,
		`trap '$CMD' EXIT`,
		`trap '$(cat fixture)' USR1; kill -USR1 $$`,
		`trap 'sh -c ":"' EXIT`,
		`trap 'eval ":"' EXIT`,
		`trap 'source ./fixture' EXIT`,
		`ikesu --session default decision answer dec-fixture approve`,
		`cp fixture ` + state + `/guar?/`,
		`touch ` + state + `/{guard,zz}/x`,
		`touch ` + state + `/guar[dz]/missing`,
	} {
		if _, v, _ := lineVerdict(Config{}, i, line); v.Decision != "ask" || v.Tier != TierL3 || v.GrantClass != "" {
			t.Errorf("%s: %+v", line, v)
		}
	}
	if runtime.GOOS == "darwin" {
		if _, v, _ := lineVerdict(Config{}, i, `touch `+state+`/GUARD/x`); v.Decision != "ask" || v.Tier != TierL3 {
			t.Errorf("case-insensitive state protection: %+v", v)
		}
	}
	for _, line := range []string{"z ssh; /bin/rm sub/../victim", "setopt autocd; ~/.ssh; /bin/rm sub/../victim",
		"/bin/rm =git", "echo next; mv sub/../victim moved"} {
		if _, v, _ := lineVerdict(Config{}, i, line); v.GrantClass != "" {
			t.Errorf("%s: %+v", line, v)
		}
	}
	if _, v, _ := lineVerdict(Config{}, i, "rm sub/../victim"); v.GrantClass != "rm" {
		t.Errorf("standalone relative removal lost its class: %+v", v)
	}
	if spacePath(i, filepath.Join(i.Env["HOME"], "Library/LaunchAgents/fixture.plist")) {
		t.Fatal("LaunchAgents is grantable")
	}
}

func TestGuardSpaceFirmlinkPaths(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("requires APFS firmlinks")
	}
	t.Parallel()
	root := filepath.Join(t.TempDir(), "home")
	if err := os.MkdirAll(filepath.Join(root, ".ssh"), 0700); err != nil {
		t.Fatal(err)
	}
	alias := "/System/Volumes/Data" + root
	a, err := os.Stat(alias)
	b, otherErr := os.Stat(root)
	if err != nil || otherErr != nil || !os.SameFile(a, b) {
		t.Skipf("fixture not on the system data volume: %v / %v", err, otherErr)
	}
	rel, sameDir := pathRelative(root, filepath.Join(alias, ".ssh"))
	if !sameDir || rel != ".ssh" {
		t.Fatalf("firmlink directory identity: %q, %v", rel, sameDir)
	}
	i := Input{Cwd: root, Env: map[string]string{"HOME": root}}
	for _, line := range []string{"rm -r " + alias + "/.ssh", "mv " + alias + "/.ssh " + root + "/moved"} {
		if _, v, _ := lineVerdict(Config{}, i, line); v.GrantClass != "" {
			t.Errorf("%s: %+v", line, v)
		}
	}
}
