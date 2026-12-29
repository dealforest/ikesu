// Package machinestat measures how busy the machine it runs on is: load
// average, CPU and memory use, free disk space, and the use of its NVIDIA GPUs.
package machinestat

import (
	"context"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/childenv"
)

// Report is one measurement. A nil value could not be measured; a reader
// must show it as unknown rather than keep the previous value.
type Report struct {
	// Off means that the machine's own config turned the measurement off.
	Off bool `json:"off,omitempty"`
	// Script holds the lines of the machine's own script, which replace the
	// numbers. SGR colors are kept.
	Script []string `json:"script,omitempty"`
	// Age is how old the measurement was when it was sent.
	Age time.Duration `json:"age,omitempty"`

	Load   *float64 `json:"load,omitempty"`   // 1-minute load average
	CPU    *int     `json:"cpu,omitempty"`    // percent in use
	Memory *int     `json:"memory,omitempty"` // percent in use
	Disk   *Disk    `json:"disk,omitempty"`
	GPUs   []GPU    `json:"gpus,omitempty"`
}

// Disk is the file system that holds the home directory.
type Disk struct {
	Free  uint64 `json:"free"` // bytes this user can still write
	Total uint64 `json:"total"`
}

// GPU is one NVIDIA GPU.
type GPU struct {
	Use    *int `json:"use,omitempty"`    // percent
	Memory *int `json:"memory,omitempty"` // percent of VRAM in use
}

// MaxScriptLines is how many lines of a machine's own script are shown.
const MaxScriptLines = 4

const (
	// cpuPrime is the span of the first CPU measurement, which has no
	// earlier counters to compare with. macOS may answer several queries
	// with the same cached counters, so it goes on, up to cpuPrimeLimit,
	// until they change.
	cpuPrime      = 500 * time.Millisecond
	cpuPrimeLimit = 3 * time.Second
	// cpuMaxSpan is the oldest counters worth comparing with. Older ones
	// would average over a time nobody was looking at.
	cpuMaxSpan  = time.Minute
	diskTimeout = 2 * time.Second
	gpuTimeout  = 5 * time.Second
	gpuCommand  = "nvidia-smi"
)

// cpuCounters are cumulative ticks since the machine started.
type cpuCounters struct{ busy, total uint64 }

// Sampler measures repeatedly. It is not safe for concurrent use.
type Sampler struct {
	prev   cpuCounters
	prevAt time.Time
	disk   Probe[*Disk]
	gpu    Probe[[]GPU]
	gpus   int // GPUs seen by the last successful query
}

// Sample measures once. It returns within the timeouts above even when a file
// system or the GPU driver does not answer.
func (s *Sampler) Sample(ctx context.Context) Report {
	r := Report{Load: loadAverage(), CPU: s.cpu(ctx), Memory: memoryPercent()}
	r.Disk, _ = s.disk.Get(ctx, diskTimeout, homeDisk)
	gpus, ok := s.gpu.Get(ctx, gpuTimeout, func() []GPU { return queryGPUs(ctx) })
	if ok && gpus == nil {
		s.gpus = 0 // this machine has no NVIDIA tools
		return r
	}
	if len(gpus) == 0 {
		// The GPUs are still there; only their numbers are unknown. Before
		// the first answer it is not known whether there are any.
		if ok || s.gpus > 0 {
			r.GPUs = make([]GPU, max(1, s.gpus))
		}
		return r
	}
	s.gpus, r.GPUs = len(gpus), gpus
	return r
}

func (s *Sampler) cpu(ctx context.Context) *int { return s.cpuFrom(ctx, readCPU) }

func (s *Sampler) cpuFrom(ctx context.Context, read func() (cpuCounters, bool)) *int {
	now, ok := read()
	if !ok {
		s.prevAt = time.Time{}
		return nil
	}
	if s.prevAt.IsZero() || time.Since(s.prevAt) > cpuMaxSpan {
		s.prev = now
		for start := time.Now(); now.total == s.prev.total && time.Since(start) < cpuPrimeLimit; {
			select {
			case <-ctx.Done():
				return nil
			case <-time.After(cpuPrime):
			}
			if now, ok = read(); !ok {
				return nil
			}
		}
	}
	use := cpuPercent(s.prev, now)
	s.prev, s.prevAt = now, time.Now()
	return use
}

func cpuPercent(prev, now cpuCounters) *int {
	if now.total <= prev.total || now.busy < prev.busy {
		return nil
	}
	return percent(now.busy-prev.busy, now.total-prev.total)
}

func percent(part, whole uint64) *int {
	if whole == 0 {
		return nil
	}
	p := int(math.Round(float64(part) / float64(whole) * 100))
	p = max(0, min(100, p))
	return &p
}

// Probe runs a measurement that may hang. A run that misses its deadline is
// left alone, no second one is started beside it, and its late answer is
// dropped because it describes the past.
type Probe[T any] struct {
	pending chan T
}

func (p *Probe[T]) Get(ctx context.Context, timeout time.Duration, measure func() T) (T, bool) {
	var none T
	if p.pending != nil {
		select {
		case <-p.pending:
			p.pending = nil
		default:
			return none, false
		}
	}
	done := make(chan T, 1)
	go func() { done <- measure() }()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case v := <-done:
		return v, true
	case <-timer.C:
	case <-ctx.Done():
	}
	p.pending = done
	return none, false
}

func homeDisk() *Disk {
	dir, err := os.UserHomeDir()
	if err != nil {
		dir = string(filepath.Separator)
	}
	return diskAt(dir)
}

// queryGPUs returns nil without NVIDIA tools, and an empty list when they
// fail. Even looking for them can hang on a PATH that does not answer.
func queryGPUs(ctx context.Context) []GPU {
	if _, err := exec.LookPath(gpuCommand); err != nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, gpuTimeout)
	defer cancel()
	cmd := childenv.CommandContext(ctx, gpuCommand,
		"--query-gpu=utilization.gpu,memory.used,memory.total", "--format=csv,noheader,nounits")
	cmd.WaitDelay = time.Second
	out, err := cmd.Output()
	if err != nil {
		return []GPU{}
	}
	return parseGPUs(string(out))
}

// parseGPUs reads one "use, used MiB, total MiB" line per GPU. A field the
// driver does not support is a word such as "[N/A]".
func parseGPUs(out string) []GPU {
	gpus := []GPU{}
	for line := range strings.Lines(out) {
		fields := strings.Split(strings.TrimSpace(line), ",")
		if len(fields) != 3 {
			continue
		}
		number := func(i int) (uint64, bool) {
			n, err := strconv.ParseUint(strings.TrimSpace(fields[i]), 10, 64)
			return n, err == nil
		}
		var g GPU
		if use, ok := number(0); ok {
			g.Use = percent(use, 100)
		}
		used, okUsed := number(1)
		total, okTotal := number(2)
		if okUsed && okTotal {
			g.Memory = percent(used, total)
		}
		gpus = append(gpus, g)
	}
	return gpus
}
