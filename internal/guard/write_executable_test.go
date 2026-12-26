package guard

import (
	"os"
	"syscall"
)

// WriteExecutableForTest is os.WriteFile for a program that a test runs. A
// process started by a parallel test holds a copy of every open file until it
// executes, and Linux refuses to run a file open for writing ("text file
// busy"), so no process may start while the file is open.
func WriteExecutableForTest(name string, data []byte, perm os.FileMode) error {
	syscall.ForkLock.RLock()
	defer syscall.ForkLock.RUnlock()
	return os.WriteFile(name, data, perm)
}
