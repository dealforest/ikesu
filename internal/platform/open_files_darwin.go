//go:build darwin

package platform

import (
	"bytes"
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
// ok is false when any of them cannot be told; a process that has ended has none.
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

func jsonlFiles(pid int, ask openFiles) ([]string, bool) {
	// The files are read one by one, so look twice: another conversation may be
	// opened meanwhile. The pid must stay that of the same process all along.
	first, _ := ask.identity(pid)
	for range 3 {
		paths, err := readJSONLFiles(pid, ask)
		if errors.Is(err, unix.ESRCH) {
			return nil, true
		}
		if err != nil {
			return nil, false
		}
		if now, _ := ask.identity(pid); first == "" || now != first {
			return nil, false
		}
		if paths != nil {
			return *paths, true
		}
	}
	return nil, false
}

// readJSONLFiles returns nil when the two looks differ.
func readJSONLFiles(pid int, ask openFiles) (*[]string, error) {
	paths, err := openJSONL(pid, ask)
	if err != nil {
		return nil, err
	}
	mapped, err := ask.mapped(pid)
	if err != nil {
		return nil, err
	}
	again, err := openJSONL(pid, ask)
	if err != nil {
		return nil, err
	}
	if !slices.Equal(paths, again) {
		return nil, nil
	}
	for _, path := range mapped {
		if strings.HasSuffix(path, ".jsonl") && !slices.Contains(paths, path) {
			paths = append(paths, path)
		}
	}
	return &paths, nil
}

func openJSONL(pid int, ask openFiles) ([]string, error) {
	fds, err := ask.fds(pid)
	if err != nil {
		return nil, err
	}
	var paths []string
	for _, fd := range fds {
		path, err := ask.path(pid, fd)
		if errors.Is(err, unix.EBADF) || errors.Is(err, unix.ENOENT) {
			continue // closed since it was listed, or its file has been removed
		}
		if err != nil {
			return nil, err
		}
		if strings.HasSuffix(path, ".jsonl") && !slices.Contains(paths, path) {
			paths = append(paths, path)
		}
	}
	slices.Sort(paths)
	return paths, nil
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
// descriptor is closed.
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
			return nil, errno
		}
		if n != infoSize {
			return nil, unix.EIO
		}
		path, _, ended := bytes.Cut(info[pathOffset:], []byte{0})
		if !ended {
			return nil, unix.ENAMETOOLONG
		}
		if len(path) != 0 {
			paths = append(paths, string(path))
		}
		next := binary.NativeEndian.Uint64(info[addressOffset:]) + binary.NativeEndian.Uint64(info[sizeOffset:])
		if next <= address {
			return nil, unix.EIO
		}
		address = next
	}
}
