//go:build linux

package platform

import (
	"errors"
	"os"
	"path/filepath"
	"strconv"

	"golang.org/x/sys/unix"
)

// OpenRegularFiles returns paths held by numeric file descriptors only.
func OpenRegularFiles(pid int) ([]string, error) {
	dir := filepath.Join("/proc", strconv.Itoa(pid), "fd")
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	var paths []string
	for _, entry := range entries {
		if _, err := strconv.Atoi(entry.Name()); err != nil {
			continue
		}
		fd := filepath.Join(dir, entry.Name())
		info, err := os.Stat(fd)
		if err != nil {
			return nil, err
		}
		if !info.Mode().IsRegular() {
			continue
		}
		path, err := os.Readlink(fd)
		if err != nil {
			return nil, err
		}
		paths = append(paths, path)
	}
	return paths, nil
}

// OpenJSONLFiles returns the .jsonl files pid has open. ok is false when any of
// them cannot be told; paths then lack those. A process that has ended has none.
func OpenJSONLFiles(pid int) (paths []string, ok bool) {
	first, _ := processIdentity(pid)
	dir := filepath.Join("/proc", strconv.Itoa(pid), "fd")
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, ended(err)
	}
	ok = true
	for _, entry := range entries {
		path, err := os.Readlink(filepath.Join(dir, entry.Name()))
		if ended(err) {
			continue // closed since it was listed
		}
		if err != nil {
			ok = false
			continue
		}
		if filepath.Ext(path) == ".jsonl" {
			paths = append(paths, path)
		}
	}
	// If it ended meanwhile, the links read so far may not be all of them.
	if now, _ := processIdentity(pid); first == "" || now != first {
		return paths, false
	}
	return paths, ok
}

func ended(err error) bool {
	return errors.Is(err, os.ErrNotExist) || errors.Is(err, unix.ESRCH)
}
