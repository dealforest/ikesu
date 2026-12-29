package machinestat

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"testing/synctest"
	"time"
)

func value(p *int) int {
	if p == nil {
		return -1
	}
	return *p
}

func TestSampleMeasuresThisMachine(t *testing.T) {
	var s Sampler
	r := s.Sample(t.Context())
	if r.Load == nil || *r.Load < 0 {
		t.Errorf("load = %v", r.Load)
	}
	if v := value(r.CPU); v < 0 || v > 100 {
		t.Errorf("CPU = %d", v)
	}
	if v := value(r.Memory); v < 1 || v > 100 {
		t.Errorf("memory = %d", v)
	}
	if r.Disk == nil || r.Disk.Total == 0 || r.Disk.Free > r.Disk.Total {
		t.Errorf("disk = %+v", r.Disk)
	}
	load := -1.0
	if r.Load != nil {
		load = *r.Load
	}
	t.Logf("load %.2f CPU %d%% memory %d%% disk %+v GPUs %d", load, value(r.CPU), value(r.Memory), r.Disk, len(r.GPUs))
}

func TestCPUPercent(t *testing.T) {
	for _, tc := range []struct {
		prev, now cpuCounters
		want      int
	}{
		{cpuCounters{100, 1000}, cpuCounters{138, 1100}, 38},
		{cpuCounters{100, 1000}, cpuCounters{200, 1100}, 100},
		{cpuCounters{100, 1000}, cpuCounters{100, 1100}, 0},
		{cpuCounters{100, 1000}, cpuCounters{100, 1000}, -1}, // no time passed
		{cpuCounters{100, 1000}, cpuCounters{50, 1100}, -1},  // counters went back
	} {
		if got := value(cpuPercent(tc.prev, tc.now)); got != tc.want {
			t.Errorf("cpuPercent(%v, %v) = %d, want %d", tc.prev, tc.now, got, tc.want)
		}
	}
}

// The first measurement waits until the system answers with new counters.
func TestFirstCPUMeasurementWaitsForNewCounters(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		answers := []cpuCounters{{100, 1000}, {100, 1000}, {100, 1000}, {150, 1100}}
		read := func() (cpuCounters, bool) {
			c := answers[0]
			if len(answers) > 1 {
				answers = answers[1:]
			}
			return c, true
		}
		var s Sampler
		if got := value(s.cpuFrom(t.Context(), read)); got != 50 {
			t.Fatalf("CPU = %d%%, want 50%%", got)
		}
		answers = []cpuCounters{{1, 1}}
		start := time.Now()
		if got := new(Sampler).cpuFrom(t.Context(), read); got != nil || time.Since(start) > cpuPrimeLimit+cpuPrime {
			t.Fatalf("counters that never change gave %d%% after %v", value(got), time.Since(start))
		}
	})
}

func TestParseGPUs(t *testing.T) {
	gpus := parseGPUs("21, 18000, 20000\n0, 0, 12288\n[N/A], [N/A], [N/A]\n")
	want := [][2]int{{21, 90}, {0, 0}, {-1, -1}}
	if len(gpus) != len(want) {
		t.Fatalf("got %d GPUs, want %d", len(gpus), len(want))
	}
	for i, g := range gpus {
		if value(g.Use) != want[i][0] || value(g.Memory) != want[i][1] {
			t.Errorf("GPU %d = %d%% %d%%, want %v", i, value(g.Use), value(g.Memory), want[i])
		}
	}
	if gpus := parseGPUs("No devices were found\n"); len(gpus) != 0 {
		t.Errorf("a message was read as %d GPUs", len(gpus))
	}
}

// A driver that stops answering keeps the GPU row, without numbers.
func TestFailingGPUQueryIsUnknown(t *testing.T) {
	dir := t.TempDir()
	tool := filepath.Join(dir, gpuCommand)
	write := func(script string) {
		if err := os.WriteFile(tool, []byte("#!/bin/sh\n"+script+"\n"), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", dir)
	var s Sampler
	write("echo '98, 20000, 25000'; echo '3, 0, 100'")
	if r := s.Sample(t.Context()); len(r.GPUs) != 2 || value(r.GPUs[0].Use) != 98 || value(r.GPUs[0].Memory) != 80 {
		t.Fatalf("GPUs = %+v", r.GPUs)
	}
	write("exit 9")
	r := s.Sample(t.Context())
	if len(r.GPUs) != 2 || r.GPUs[0].Use != nil || r.GPUs[1].Memory != nil {
		t.Fatalf("after a failure GPUs = %+v, want two unknown ones", r.GPUs)
	}
}

// Without the tools there is no GPU row, also after they were removed.
func TestNoGPURowWithoutTools(t *testing.T) {
	t.Setenv("PATH", t.TempDir())
	s := Sampler{gpus: 2}
	for range 2 {
		if r := s.Sample(t.Context()); r.GPUs != nil {
			t.Fatalf("GPUs = %+v without %s", r.GPUs, gpuCommand)
		}
	}
}

// A measurement that hangs costs one timeout, is not started twice, and its
// late answer is never shown.
func TestProbeDropsLateAnswers(t *testing.T) {
	var p Probe[int]
	release := make(chan struct{})
	runs := 0
	hang := func() int { runs++; <-release; return 1 }
	if _, ok := p.Get(t.Context(), time.Millisecond, hang); ok {
		t.Fatal("a hanging measurement answered")
	}
	if _, ok := p.Get(t.Context(), time.Hour, hang); ok {
		t.Fatal("a second measurement ran beside a hanging one")
	}
	pending := p.pending
	close(release)
	for len(pending) == 0 {
		time.Sleep(time.Millisecond)
	}
	if v, ok := p.Get(t.Context(), time.Hour, func() int { return 2 }); !ok || v != 2 {
		t.Fatalf("after the hang got %d, %v; want the new answer 2", v, ok)
	}
	if runs != 1 {
		t.Fatalf("the hanging measurement ran %d times", runs)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, ok := p.Get(ctx, time.Hour, func() int { select {} }); ok {
		t.Fatal("a cancelled measurement answered")
	}
}
