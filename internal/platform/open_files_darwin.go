//go:build darwin

package platform

import (
	"bytes"
	"errors"
	"strconv"
	"strings"
	"unsafe"

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/childenv"
)

// OpenRegularFiles returns paths held by numeric file descriptors only.
func OpenRegularFiles(pid int) ([]string, error) {
	output, err := childenv.Command("/usr/sbin/lsof", "-a", "-p", strconv.Itoa(pid), "-Fftn").Output()
	if err != nil {
		return nil, err
	}
	var paths []string
	numeric, regular := false, false
	for _, line := range strings.Split(string(output), "\n") {
		if len(line) == 0 {
			continue
		}
		switch line[0] {
		case 'f':
			_, err := strconv.Atoi(line[1:])
			numeric = err == nil && line[1:] != ""
			regular = false
		case 't':
			regular = line[1:] == "REG"
		case 'n':
			if numeric && regular {
				paths = append(paths, line[1:])
			}
		}
	}
	return paths, nil
}

// OpenJSONLFiles returns the .jsonl files pid holds open, or none when any of
// them cannot be told. It asks the kernel, because the app loop waits for it and
// lsof takes about 0.1 s for each process.
func OpenJSONLFiles(pid int) []string {
	fds, err := vnodeFDs(pid)
	if err != nil {
		return nil
	}
	return jsonlPaths(fds, func(fd int32) (string, error) { return vnodeFDPath(pid, fd) })
}

func jsonlPaths(fds []int32, pathOf func(int32) (string, error)) []string {
	var paths []string
	for _, fd := range fds {
		path, err := pathOf(fd)
		if errors.Is(err, unix.EBADF) || errors.Is(err, unix.ENOENT) {
			continue // closed since it was listed, or its file has been removed
		}
		if err != nil {
			return nil // the files read so far may not be all of them
		}
		if strings.HasSuffix(path, ".jsonl") {
			paths = append(paths, path)
		}
	}
	return paths
}

// The numbers and sizes below are those of <sys/proc_info.h>.
const (
	procCallPIDInfo   = 2 // PROC_INFO_CALL_PIDINFO
	procCallPIDFDInfo = 3 // PROC_INFO_CALL_PIDFDINFO
)

// vnodeFDs lists the descriptors of pid that are files.
func vnodeFDs(pid int) ([]int32, error) {
	const (
		listFDs     = 1 // PROC_PIDLISTFDS
		typeVnode   = 1 // PROX_FDTYPE_VNODE
		maxCapacity = 1 << 20
		fdInfoSize  = 8 // struct proc_fdinfo
	)
	type fdInfo struct { // struct proc_fdinfo
		fd     int32
		fdType uint32
	}
	for capacity := 256; capacity <= maxCapacity; capacity *= 4 {
		buf := make([]fdInfo, capacity)
		n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, procCallPIDInfo, uintptr(pid), listFDs, 0,
			uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)*fdInfoSize)) // SAFETY: proc_info の同期呼び出しに空でない fdInfo 配列の先頭と、その全体のバイト数を渡す。
		if errno != 0 {
			return nil, errno
		}
		count := int(n) / fdInfoSize
		if count == capacity {
			continue // there may be more
		}
		var fds []int32
		for _, info := range buf[:count] {
			if info.fdType == typeVnode {
				fds = append(fds, info.fd)
			}
		}
		return fds, nil
	}
	return nil, unix.EOVERFLOW
}

func vnodeFDPath(pid int, fd int32) (string, error) {
	const (
		vnodePathInfo = 2    // PROC_PIDFDVNODEPATHINFO
		infoSize      = 1200 // struct vnode_fdinfowithpath
		pathOffset    = 176  // its pvip.vip_path, which fills the rest
	)
	var info [infoSize]byte
	n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, procCallPIDFDInfo, uintptr(pid), vnodePathInfo, uintptr(fd),
		uintptr(unsafe.Pointer(&info[0])), infoSize) // SAFETY: proc_info の同期呼び出しに固定長配列の先頭と、その長さを渡す。
	if errno != 0 {
		return "", errno
	}
	if n != infoSize {
		return "", unix.EIO
	}
	path, _, ended := bytes.Cut(info[pathOffset:], []byte{0})
	if !ended {
		return "", unix.ENAMETOOLONG
	}
	return string(path), nil
}
