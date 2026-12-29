//go:build darwin

package machinestat

import (
	"encoding/binary"
	"sync"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

// The CPU and memory counters come from the Mach host calls that top and
// vm_stat use. Released binaries are built without cgo, so libSystem is
// called the way golang.org/x/sys/unix calls it, through stat_darwin.s.

// SAFETY: the dynamic linker resolves these libSystem symbols at load time (as
// golang.org/x/sys/unix does); they are called only through the trampolines in
// stat_darwin.s with the signatures in <mach/mach_host.h>, and keep no Go pointer.
//go:cgo_import_dynamic ikesu_machinestat_mach_host_self mach_host_self "/usr/lib/libSystem.B.dylib"
//go:cgo_import_dynamic ikesu_machinestat_host_statistics64 host_statistics64 "/usr/lib/libSystem.B.dylib"

// Set by stat_darwin.s.
var machHostSelfAddr, hostStatistics64Addr uintptr

// SAFETY: syscall.syscall6 is the runtime's libc call that x/sys/unix also
// links to. It has no Go body, so a uintptr(unsafe.Pointer(..)) argument stays
// alive during the call.
//
//go:linkname syscall_syscall6 syscall.syscall6
func syscall_syscall6(fn, a1, a2, a3, a4, a5, a6 uintptr) (r1, r2 uintptr, err syscall.Errno)

// Flavors and struct layouts from <mach/host_info.h> and <mach/vm_statistics.h>,
// counted in 32-bit integers.
const (
	hostCPULoadInfo      = 3
	hostCPULoadInfoCount = 4 // user, system, idle, nice
	hostVMInfo64         = 4
	hostVMInfo64Count    = 38
	vmActive             = 1
	vmWired              = 3
	vmCompressor         = 32
)

// hostPort is taken once: every mach_host_self call adds a port reference.
var hostPort = sync.OnceValue(func() uintptr {
	port, _, _ := syscall_syscall6(machHostSelfAddr, 0, 0, 0, 0, 0, 0)
	return port
})

func hostStatistics(flavor uintptr, words []uint32) bool {
	count := uint32(len(words))
	status, _, _ := syscall_syscall6(hostStatistics64Addr, hostPort(), flavor,
		uintptr(unsafe.Pointer(&words[0])), // SAFETY: a non-empty array whose length in 32-bit words is passed as count.
		uintptr(unsafe.Pointer(&count)),    // SAFETY: a live uint32 the synchronous call reads and updates.
		0, 0)
	return uint32(status) == 0 && count == uint32(len(words))
}

// cpuTicks widens the kernel's 32-bit counters, which wrap after some months
// of one busy core, so that a wrap does not lose a measurement. A counter
// that steps back a little counts as unchanged.
var cpuTicks struct {
	sync.Mutex
	last [hostCPULoadInfoCount]uint32
	sum  [hostCPULoadInfoCount]uint64
}

func readCPU() (cpuCounters, bool) {
	var now [hostCPULoadInfoCount]uint32
	if !hostStatistics(hostCPULoadInfo, now[:]) {
		return cpuCounters{}, false
	}
	cpuTicks.Lock()
	defer cpuTicks.Unlock()
	var c cpuCounters
	for i, n := range now {
		if step := n - cpuTicks.last[i]; step < 1<<31 {
			cpuTicks.sum[i] += uint64(step)
		}
		cpuTicks.last[i] = n
		c.total += cpuTicks.sum[i]
		if i != 2 { // idle
			c.busy += cpuTicks.sum[i]
		}
	}
	return c, true
}

// memoryPercent counts what the "マシン" sidebar plugin counts: active, wired
// and compressed pages. Caches the system can drop are free.
func memoryPercent() *int {
	total, err := unix.SysctlUint64("hw.memsize")
	if err != nil {
		return nil
	}
	var vm [hostVMInfo64Count]uint32
	if !hostStatistics(hostVMInfo64, vm[:]) {
		return nil
	}
	// The kernel counts its own pages. An amd64 process on Apple silicon is
	// told a smaller size by os.Getpagesize and hw.pagesize.
	size, err := unix.SysctlUint32("vm.pagesize")
	if err != nil {
		return nil
	}
	pages := uint64(vm[vmActive]) + uint64(vm[vmWired]) + uint64(vm[vmCompressor])
	return percent(pages*uint64(size), total)
}

func loadAverage() *float64 {
	raw, err := unix.SysctlRaw("vm.loadavg")
	if err != nil {
		return nil
	}
	return parseLoadavg(raw)
}

// parseLoadavg reads the 1-minute load average from macOS's 64-bit struct
// loadavg: fixpt_t ldavg[3], 4 bytes of padding, and long fscale.
func parseLoadavg(raw []byte) *float64 {
	if len(raw) < 24 {
		return nil
	}
	scale := int64(binary.NativeEndian.Uint64(raw[16:24]))
	if scale <= 0 {
		return nil
	}
	v := float64(binary.NativeEndian.Uint32(raw[:4])) / float64(scale)
	return &v
}
