//go:build darwin

package platform

import (
	"bytes"
	"cmp"
	"encoding/binary"
	"errors"
	"slices"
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

// OpenJSONLFiles returns the .jsonl files pid has open or mapped, as lsof does.
// ok is false when any of them cannot be told; paths are then those of the last
// look, which may lack some. A process that has ended has none.
// It asks the kernel, because the app loop waits for it and lsof takes about
// 0.1 s for each process.
func OpenJSONLFiles(pid int) (paths []string, ok bool) {
	return jsonlFiles(pid, openFiles{processIdentity, vnodeFDs, vnodeFDPath, mappedFiles})
}

// openFiles is what jsonlFiles asks the kernel. Tests replace parts of it.
type openFiles struct {
	identity func(pid int) (string, bool)
	fds      func(pid int) ([]int32, error)
	path     func(pid int, fd int32) (string, error)
	mapped   func(pid int) ([]string, error)
}

func jsonlFiles(pid int, ask openFiles) (paths []string, ok bool) {
	// The files are read one by one, so look twice: another conversation may be
	// opened meanwhile. The pid must stay that of the same process all along.
	first, _ := ask.identity(pid)
	for range 3 {
		var err error
		paths, err = readJSONLFiles(pid, ask)
		if errors.Is(err, unix.ESRCH) {
			return nil, true
		}
		if err != nil && !errors.Is(err, errFilesChanged) {
			return paths, false
		}
		if now, _ := ask.identity(pid); first == "" || now != first {
			return paths, false
		}
		if err == nil {
			return paths, true
		}
	}
	return paths, false
}

var errFilesChanged = errors.New("the open files changed while they were read")

// readJSONLFiles looks twice at the descriptors. With an error, which is
// errFilesChanged when the two looks differ, it returns what could be read.
func readJSONLFiles(pid int, ask openFiles) ([]string, error) {
	before, beforeErr := openJSONL(pid, ask)
	mapped, mappedErr := ask.mapped(pid)
	paths, err := openJSONL(pid, ask)
	var changed error
	if !slices.Equal(before, paths) {
		changed = errFilesChanged
	}
	for _, path := range mapped {
		if strings.HasSuffix(path, ".jsonl") && !slices.Contains(paths, path) {
			paths = append(paths, path)
		}
	}
	return paths, cmp.Or(beforeErr, mappedErr, err, changed)
}

// openJSONL returns, with an error, those that could be read.
func openJSONL(pid int, ask openFiles) (paths []string, unread error) {
	fds, err := ask.fds(pid)
	if err != nil {
		return nil, err
	}
	for _, fd := range fds {
		path, err := ask.path(pid, fd)
		if errors.Is(err, unix.EBADF) || errors.Is(err, unix.ENOENT) {
			continue // closed since it was listed, or its file has been removed
		}
		if err != nil {
			unread = cmp.Or(unread, err)
			continue
		}
		if strings.HasSuffix(path, ".jsonl") && !slices.Contains(paths, path) {
			paths = append(paths, path)
		}
	}
	slices.Sort(paths)
	return paths, unread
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

// mappedFiles lists the files in the memory of pid. A file stays there after its
// descriptor is closed. With an error, it returns those found so far.
func mappedFiles(pid int) ([]string, error) {
	const (
		regionPathInfo = 8    // PROC_PIDREGIONPATHINFO: the region at an address or the next one
		infoSize       = 1272 // struct proc_regionwithpathinfo
		addressOffset  = 80   // its prp_prinfo.pri_address
		sizeOffset     = 88   // its prp_prinfo.pri_size
		pathOffset     = 248  // its prp_vip.vip_path, which fills the rest
	)
	var paths []string
	var info [infoSize]byte
	for address := uint64(0); ; {
		n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, procCallPIDInfo, uintptr(pid), regionPathInfo, uintptr(address),
			uintptr(unsafe.Pointer(&info[0])), infoSize) // SAFETY: proc_info の同期呼び出しに固定長配列の先頭と、その長さを渡す。
		if errno == unix.EINVAL {
			return paths, nil // no region from here on
		}
		if errno != 0 {
			return paths, errno
		}
		if n != infoSize {
			return paths, unix.EIO
		}
		path, _, ended := bytes.Cut(info[pathOffset:], []byte{0})
		if !ended {
			return paths, unix.ENAMETOOLONG
		}
		if len(path) != 0 {
			paths = append(paths, string(path))
		}
		next := binary.NativeEndian.Uint64(info[addressOffset:]) + binary.NativeEndian.Uint64(info[sizeOffset:])
		if next <= address {
			return paths, unix.EIO
		}
		address = next
	}
}
