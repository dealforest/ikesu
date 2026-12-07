//go:build linux

package tui

import (
	"os"
	"syscall"
)

func sameGitFileState(a, b os.FileInfo) bool {
	x, xok := a.Sys().(*syscall.Stat_t)
	y, yok := b.Sys().(*syscall.Stat_t)
	// ctime retains writes even when a caller restores mtime and file size.
	// Compare it rather than the whole stat: reading a file (Git reads refs
	// and the index on every status) moves its atime under relatime.
	return xok && yok && x.Ctim == y.Ctim && a.Size() == b.Size() && a.ModTime().Equal(b.ModTime())
}
