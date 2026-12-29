//go:build linux

package machinestat

import "testing"

func TestParseProcStat(t *testing.T) {
	c, ok := parseProcStat("cpu  10 20 30 400 50 6 7 8 9 9\ncpu0 1 1 1 1\n")
	if !ok || c.busy != 81 || c.total != 531 {
		t.Fatalf("counters = %+v, %v", c, ok)
	}
	if _, ok := parseProcStat("intr 1 2 3 4 5\n"); ok {
		t.Fatal("a line of another kind was read")
	}
}

func TestParseMeminfo(t *testing.T) {
	if got := value(parseMeminfo("MemTotal: 1000 kB\nMemFree: 100 kB\nMemAvailable: 630 kB\n")); got != 37 {
		t.Fatalf("memory = %d%%, want 37%%", got)
	}
	if got := parseMeminfo("MemTotal: 1000 kB\n"); got != nil {
		t.Fatalf("memory without MemAvailable = %d%%", *got)
	}
}

func TestParseLoadavg(t *testing.T) {
	got := parseLoadavg("9.60 8.40 7.12 2/512 12345\n")
	if got == nil || *got != 9.6 {
		t.Fatalf("load = %v, want 9.6", got)
	}
	for _, bad := range []string{"", "not-a-number 0.1 0.2", "-1.0 0.1 0.2", "NaN 0.1 0.2", "Inf 0.1 0.2"} {
		if got := parseLoadavg(bad); got != nil {
			t.Fatalf("parseLoadavg(%q) = %v, want nil", bad, *got)
		}
	}
}
