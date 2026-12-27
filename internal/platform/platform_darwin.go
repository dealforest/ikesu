//go:build darwin

package platform

import (
	"bytes"
	"encoding/binary"
	"errors"
	"strconv"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

func foregroundPID(fd int) int {
	pgid, err := unix.IoctlGetInt(fd, unix.TIOCGPGRP)
	if err != nil || pgid <= 0 {
		return 0
	}
	return pgid
}

func processIdentity(pid int) (string, bool) {
	kp, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
	if err != nil || kp.Proc.P_pid != int32(pid) || kp.Proc.P_starttime.Sec <= 0 {
		return "", false
	}
	return strconv.FormatInt(int64(kp.Proc.P_starttime.Sec), 10) + ":" + strconv.FormatInt(int64(kp.Proc.P_starttime.Usec), 10), true
}

func procStartTime(pid int) (time.Time, bool) {
	kp, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
	if err != nil || kp.Proc.P_pid != int32(pid) || kp.Proc.P_starttime.Sec <= 0 {
		return time.Time{}, false
	}
	return time.Unix(int64(kp.Proc.P_starttime.Sec), 0), true
}

func procName(pid int) string {
	name, _ := procNameResult(pid)
	return name
}

func procNameResult(pid int) (string, error) {
	kp, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
	if err != nil {
		return "", err
	}
	if kp.Proc.P_pid != int32(pid) {
		return "", unix.ESRCH
	}
	name := kp.Proc.P_comm[:]
	if i := bytes.IndexByte(name, 0); i >= 0 {
		name = name[:i]
	}
	return string(name), nil
}

// procArgs parses KERN_PROCARGS2: int32 argc, NUL-terminated exec path
// (followed by NUL padding), then argv[0..argc-1] as NUL-terminated strings.
func procArgs(pid int) []string {
	args, _ := procArgsEnviron(pid)
	return args
}

// procEnviron reads the strings after argv in the same buffer. The kernel
// leaves them out for programs it protects, such as /bin/sh.
func procEnviron(pid int) []string {
	_, environ := procArgsEnviron(pid)
	return environ
}

func procArgsEnviron(pid int) (args, environ []string) {
	buf, err := unix.SysctlRaw("kern.procargs2", pid)
	if err != nil || len(buf) < 8 {
		return nil, nil
	}
	argc := int(binary.LittleEndian.Uint32(buf))
	if argc <= 0 || argc > 4096 {
		return nil, nil
	}
	pos := 4
	// Skip the executable path.
	for pos < len(buf) && buf[pos] != 0 {
		pos++
	}
	pos++
	// The executable path is followed by NUL padding, not a fixed alignment.
	for pos < len(buf) && buf[pos] == 0 {
		pos++
	}
	next := func() string {
		start := pos
		for pos < len(buf) && buf[pos] != 0 {
			pos++
		}
		pos++
		return string(buf[start:min(pos-1, len(buf))])
	}
	args = make([]string, 0, argc)
	for len(args) < argc && pos < len(buf) {
		args = append(args, next())
	}
	// A program that shortens its title leaves NULs after argv.
	for pos < len(buf) && buf[pos] == 0 {
		pos++
	}
	// An empty string ends the environment; what follows is the kernel's own.
	for pos < len(buf) && buf[pos] != 0 {
		environ = append(environ, next())
	}
	return args, environ
}

// procCwd uses proc_info(PROC_PIDVNODEPATHINFO): the returned
// proc_vnodepathinfo is 2352 bytes and the cdir path sits at offset 152
// (verified empirically on macOS/arm64).
func procCwd(pid int) string {
	const (
		callPIDInfo         = 2
		flavorVnodePathInfo = 9
		vnodePathInfoSize   = 2352
		cdirPathOffset      = 152
		maxPath             = 1024
	)
	buf := make([]byte, vnodePathInfoSize+16)
	n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, callPIDInfo, uintptr(pid),
		flavorVnodePathInfo, 0,
		uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf))) // SAFETY: proc_info の同期呼び出しに空でない出力配列の先頭とバイト数を渡す。
	if errno != 0 || n <= 0 {
		return ""
	}
	path := buf[cdirPathOffset : cdirPathOffset+maxPath]
	if i := bytes.IndexByte(path, 0); i >= 0 {
		path = path[:i]
	}
	if len(path) == 0 || path[0] != '/' {
		return ""
	}
	return string(path)
}

// foregroundJob enumerates every process in the terminal's foreground
// process group via proc_info(PROC_LISTPIDS, PROC_PGRP_ONLY).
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

// groupPids lists the pids in process group pgid using the proc_info
// syscall directly (libproc's proc_listpids is a thin wrapper over
// proc_info(PROC_LISTPIDS), so no cgo is required).
func groupPids(pgid int) ([]int, bool) {
	const (
		callListPids = 1 // PROC_LISTPIDS
		typePgrpOnly = 2 // PROC_PGRP_ONLY
	)
	for capacity := 16; capacity <= 1<<16; capacity *= 4 {
		buf := make([]int32, capacity)
		bufBytes := len(buf) * 4
		n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, callListPids,
			typePgrpOnly, uintptr(pgid), 0,
			uintptr(unsafe.Pointer(&buf[0])), uintptr(bufBytes)) // SAFETY: proc_info の同期呼び出しに空でない int32 配列と、要素数を 4 倍したバイト長を渡す。
		if errno != 0 {
			return nil, false
		}
		if n == 0 {
			return nil, true
		}
		// proc_info(PROC_LISTPIDS) returns the number of bytes written.
		if int(n) < bufBytes {
			count := int(n) / 4
			out := make([]int, 0, count)
			for i := range count {
				if buf[i] > 0 {
					out = append(out, int(buf[i]))
				}
			}
			return out, true
		}
	}
	return nil, false
}

func lineEditing(fd int) bool {
	t, err := unix.IoctlGetTermios(fd, unix.TIOCGETA)
	return err == nil && t != nil && t.Lflag&unix.ICANON == 0
}

func flushInput(fd int) error {
	return unix.IoctlSetPointerInt(fd, unix.TIOCFLUSH, unix.TCIFLUSH)
}

// A sudo monitor can remain outside the child's foreground group. Follow
// ancestors only across this terminal, including sudo at a PTY boundary.
func foregroundSudo(pid int) bool {
	seen := map[int]bool{}
	var tty int32
	for pid > 1 && !seen[pid] {
		seen[pid] = true
		kp, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
		if err != nil {
			return false
		}
		if bytes.Equal(bytes.TrimRight(kp.Proc.P_comm[:], "\x00"), []byte("sudo")) {
			return true
		}
		if len(seen) == 1 {
			tty = kp.Eproc.Tdev
		} else if kp.Eproc.Tdev != tty {
			return false
		}
		pid = int(kp.Eproc.Ppid)
	}
	return false
}

func procSession(pid int) (int, bool, bool) {
	sid, err := unix.Getsid(pid)
	if err != nil || sid <= 0 {
		return 0, false, false
	}
	kp, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
	if err != nil || kp.Proc.P_pid != int32(pid) {
		return 0, false, false
	}
	// e_tdev is NODEV (-1) without a controlling terminal.
	return sid, kp.Eproc.Tdev != -1 && kp.Eproc.Tdev != 0, true
}

// darwinZombie is SZOMB in the Darwin SDK sys/proc.h.
const darwinZombie = 5

func liveSessions(sids map[int]bool) (map[int]bool, bool) {
	procs, err := unix.SysctlKinfoProcSlice("kern.proc.all")
	if err != nil {
		return nil, false
	}
	live := map[int]bool{}
	for _, p := range procs {
		if p.Proc.P_stat == darwinZombie {
			continue
		}
		sid, err := unix.Getsid(int(p.Proc.P_pid))
		if err == nil && sids[sid] {
			live[sid] = true
		}
	}
	return live, true
}
