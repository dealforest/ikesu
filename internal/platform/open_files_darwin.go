//go:build darwin

package platform

import (
	"bytes"
	"encoding/binary"
	"errors"
	"slices"
	"strings"
	"unsafe"

	"golang.org/x/sys/unix"
)

// OpenRegularFiles returns paths held by numeric file descriptors to regular files.
func OpenRegularFiles(pid int) ([]string, error) {
	fds, err := vnodeFDs(pid)
	if err != nil {
		return nil, err
	}
	var paths []string
	for _, fd := range fds {
		path, regular, err := vnodeFDPath(pid, fd)
		if errors.Is(err, unix.EBADF) || errors.Is(err, unix.ENOENT) {
			continue // closed since it was listed, or its file has been removed
		}
		if err != nil {
			return nil, err
		}
		if regular && path != "" {
			paths = append(paths, path)
		}
	}
	return paths, nil
}

// OpenJSONLFiles returns the .jsonl files pid has open. ok is false when any of
// them cannot be told; paths then lack those. A process that has ended has none.
// It asks the kernel, because the app loop waits for it and lsof takes about
// 0.1 s for each process.
func OpenJSONLFiles(pid int) (paths []string, ok bool) {
	return jsonlFiles(pid, openFiles{processIdentity, vnodeFDs, vnodeFDPath})
}

// openFiles is what jsonlFiles asks the kernel. Tests replace parts of it.
type openFiles struct {
	identity func(pid int) (string, bool)
	fds      func(pid int) ([]int32, error)
	path     func(pid int, fd int32) (string, bool, error)
}

func jsonlFiles(pid int, ask openFiles) (paths []string, ok bool) {
	first, _ := ask.identity(pid)
	fds, err := ask.fds(pid)
	if errors.Is(err, unix.ESRCH) {
		return nil, true
	}
	if err != nil {
		return nil, false
	}
	ok = true
	for _, fd := range fds {
		path, _, err := ask.path(pid, fd)
		if errors.Is(err, unix.ESRCH) {
			return nil, true
		}
		if errors.Is(err, unix.EBADF) || errors.Is(err, unix.ENOENT) {
			continue // closed since it was listed, or its file has been removed
		}
		if err != nil {
			ok = false
			continue
		}
		if strings.HasSuffix(path, ".jsonl") && !slices.Contains(paths, path) {
			paths = append(paths, path)
		}
	}
	slices.Sort(paths)
	// If it ended meanwhile, the descriptors read so far may not be all of them.
	if now, _ := ask.identity(pid); first == "" || now != first {
		return paths, false
	}
	return paths, ok
}

// The numbers and sizes below are those of <sys/proc_info.h> and <sys/vnode.h>.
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
	for capacity := 64; capacity <= maxCapacity; capacity *= 4 {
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

func vnodeFDPath(pid int, fd int32) (string, bool, error) {
	const (
		vnodePathInfo   = 2    // PROC_PIDFDVNODEPATHINFO
		infoSize        = 1200 // struct vnode_fdinfowithpath
		vnodeTypeOffset = 160  // pvip.vip_vi.vi_type
		vreg            = 1    // VREG
		pathOffset      = 176  // its pvip.vip_path, which fills the rest
	)
	var info [infoSize]byte
	n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, procCallPIDFDInfo, uintptr(pid), vnodePathInfo, uintptr(fd),
		uintptr(unsafe.Pointer(&info[0])), infoSize) // SAFETY: proc_info の同期呼び出しに固定長配列の先頭と、その長さを渡す。
	if errno != 0 {
		return "", false, errno
	}
	if n != infoSize {
		return "", false, unix.EIO
	}
	path, _, ended := bytes.Cut(info[pathOffset:], []byte{0})
	if !ended {
		return "", false, unix.ENAMETOOLONG
	}
	regular := binary.NativeEndian.Uint32(info[vnodeTypeOffset:]) == vreg
	return string(path), regular, nil
}
