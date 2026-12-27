//go:build linux

package platform

import (
	"errors"
	"os"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

func foregroundPID(fd int) int {
	pgid, err := unix.IoctlGetInt(fd, unix.TIOCGPGRP)
	if err != nil || pgid <= 0 {
		return 0
	}
	return pgid
}

func procName(pid int) string {
	name, _ := procNameResult(pid)
	return name
}

func procNameResult(pid int) (string, error) {
	b, err := os.ReadFile("/proc/" + itoa(pid) + "/comm")
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(b)), nil
}

func procArgs(pid int) []string {
	b, err := os.ReadFile("/proc/" + itoa(pid) + "/cmdline")
	if err != nil {
		return nil
	}
	parts := strings.Split(strings.TrimRight(string(b), "\x00"), "\x00")
	out := parts[:0]
	for _, p := range parts {
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

func procEnviron(pid int) []string {
	b, err := os.ReadFile("/proc/" + itoa(pid) + "/environ")
	if err != nil {
		return nil
	}
	return strings.FieldsFunc(string(b), func(r rune) bool { return r == 0 })
}

func procCwd(pid int) string {
	p, err := os.Readlink("/proc/" + itoa(pid) + "/cwd")
	if err != nil {
		return ""
	}
	return p
}

// foregroundJob enumerates every process in the terminal's foreground
// process group by scanning /proc for entries whose pgrp matches.
func foregroundJob(fd int) ForegroundJob {
	return foregroundJobWith(foregroundPID(fd), foregroundProbe{
		list: groupPids,
		pgrp: processGroup,
		name: procNameResult,
		args: procArgs,
		sudo: foregroundSudo,
	})
}

func processGroup(pid int) (int, bool, error) {
	g, err := unix.Getpgid(pid)
	if err != nil {
		return 0, errors.Is(err, unix.ESRCH), err
	}
	return g, false, nil
}

func groupPids(pgid int) ([]int, bool) {
	ents, err := os.ReadDir("/proc")
	if err != nil {
		return nil, false
	}
	var out []int
	for _, e := range ents {
		pid := atoi(e.Name())
		if pid <= 0 {
			continue
		}
		if procPgrp(pid) == pgid {
			out = append(out, pid)
		}
	}
	return out, true
}

// procPgrp parses the pgrp field (field 5) of /proc/<pid>/stat; comm may
// contain spaces or parens, so parsing starts after the last ')'.
func procPgrp(pid int) int {
	b, err := os.ReadFile("/proc/" + itoa(pid) + "/stat")
	if err != nil {
		return -1
	}
	s := string(b)
	i := strings.LastIndex(s, ")")
	if i < 0 {
		return -1
	}
	f := strings.Fields(s[i+1:])
	if len(f) < 3 {
		return -1
	}
	return atoi(f[2])
}

func atoi(s string) int {
	n := 0
	for _, c := range s {
		if c < '0' || c > '9' {
			return -1
		}
		n = n*10 + int(c-'0')
	}
	return n
}

func lineEditing(fd int) bool {
	t, err := unix.IoctlGetTermios(fd, unix.TCGETS)
	return err == nil && t != nil && t.Lflag&unix.ICANON == 0
}

func flushInput(fd int) error {
	return unix.IoctlSetPointerInt(fd, unix.TCFLSH, unix.TCIFLUSH)
}

func itoa(i int) string {
	if i == 0 {
		return "0"
	}
	var b [16]byte
	pos := len(b)
	for i > 0 {
		pos--
		b[pos] = byte('0' + i%10)
		i /= 10
	}
	return string(b[pos:])
}

func foregroundSudo(pid int) bool {
	seen := map[int]bool{}
	tty := ""
	for pid > 1 && !seen[pid] {
		seen[pid] = true
		if procName(pid) == "sudo" {
			return true
		}
		b, err := os.ReadFile("/proc/" + itoa(pid) + "/stat")
		if err != nil {
			return false
		}
		i := strings.LastIndex(string(b), ")")
		if i < 0 {
			return false
		}
		f := strings.Fields(string(b[i+1:]))
		if len(f) < 5 {
			return false
		}
		if len(seen) == 1 {
			tty = f[4]
		} else if f[4] != tty {
			return false
		}
		pid = atoi(f[1])
	}
	return false
}

// Linux の /proc が開始時刻に使う時計の刻み（USER_HZ）。カーネルの設定によらず、/proc では 100 に固定されている。
const procClockTicks = 100

// procStartTime は /proc/<pid>/stat の開始時刻（起動からの刻み）と /proc/stat の btime から、
// プロセスが始まった時刻を返す。同じプロセスなら何度読んでも同じ値になる（observe_agy は
// 前後2回の値が同じことで、途中で別のプロセスに入れ替わっていないことを確かめている）。
// 以前は ps の経過秒を time.Now() から引いていたため、呼ぶたびに値がずれて一致しなかった。
func procStartTime(pid int) (time.Time, bool) {
	if pid <= 0 {
		return time.Time{}, false
	}
	b, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return time.Time{}, false
	}
	i := strings.LastIndex(string(b), ")")
	if i < 0 {
		return time.Time{}, false
	}
	// ")" の後ろは3番目の項目（state）から始まる。開始時刻は22番目の項目。
	f := strings.Fields(string(b[i+1:]))
	if len(f) < 20 {
		return time.Time{}, false
	}
	ticks, err := strconv.ParseInt(f[19], 10, 64)
	if err != nil || ticks < 0 {
		return time.Time{}, false
	}
	boot, ok := bootTime()
	if !ok {
		return time.Time{}, false
	}
	return time.Unix(boot, 0).Add(time.Duration(ticks) * time.Second / procClockTicks), true
}

// processIdentity is the start time in clock ticks since boot (stat field 22).
func processIdentity(pid int) (string, bool) {
	b, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return "", false
	}
	i := strings.LastIndex(string(b), ")")
	if i < 0 {
		return "", false
	}
	f := strings.Fields(string(b[i+1:]))
	if len(f) < 20 {
		return "", false
	}
	if _, err := strconv.ParseUint(f[19], 10, 64); err != nil {
		return "", false
	}
	return f[19], true
}

func bootTime() (int64, bool) {
	b, err := os.ReadFile("/proc/stat")
	if err != nil {
		return 0, false
	}
	for _, line := range strings.Split(string(b), "\n") {
		if v, ok := strings.CutPrefix(line, "btime "); ok {
			n, err := strconv.ParseInt(strings.TrimSpace(v), 10, 64)
			return n, err == nil && n > 0
		}
	}
	return 0, false
}

// procSession parses session (field 6) and tty_nr (field 7) of /proc/<pid>/stat.
func procSession(pid int) (int, bool, bool) {
	b, err := os.ReadFile("/proc/" + itoa(pid) + "/stat")
	if err != nil {
		return 0, false, false
	}
	s := string(b)
	i := strings.LastIndex(s, ")")
	if i < 0 {
		return 0, false, false
	}
	f := strings.Fields(s[i+1:])
	if len(f) < 5 {
		return 0, false, false
	}
	sid, err := strconv.Atoi(f[3])
	if err != nil || sid <= 0 {
		return 0, false, false
	}
	tty, err := strconv.Atoi(f[4])
	if err != nil {
		return 0, false, false
	}
	return sid, tty != 0, true
}

func liveSessions(sids map[int]bool) (map[int]bool, bool) {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil, false
	}
	live := map[int]bool{}
	for _, entry := range entries {
		if _, err := strconv.Atoi(entry.Name()); err != nil {
			continue
		}
		b, err := os.ReadFile("/proc/" + entry.Name() + "/stat")
		if err != nil {
			if !os.IsNotExist(err) && !os.IsPermission(err) {
				return nil, false
			}
			continue
		}
		s := string(b)
		i := strings.LastIndex(s, ")")
		if i < 0 {
			continue
		}
		f := strings.Fields(s[i+1:])
		if len(f) < 4 || f[0] == "Z" || f[0] == "X" {
			continue
		}
		if sid, err := strconv.Atoi(f[3]); err == nil && sids[sid] {
			live[sid] = true
		}
	}
	return live, true
}
