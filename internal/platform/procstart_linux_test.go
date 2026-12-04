//go:build linux

package platform

import (
	"os"
	"os/exec"
	"strconv"
	"strings"
	"testing"
	"time"
)

// /proc で読んだ開始時刻は、呼ぶたびに同じ値で、ps の lstart（秒単位）と1秒以内で合う。
func TestProcStartStableAndMatchesPS(t *testing.T) {
	pid := os.Getpid()
	first, ok := ProcStart(pid)
	if !ok {
		t.Fatal("ProcStart failed for this process")
	}
	time.Sleep(20 * time.Millisecond)
	second, ok := ProcStart(pid)
	if !ok || !first.Equal(second) {
		t.Fatalf("ProcStart changed between calls: %v then %v", first, second)
	}
	cmd := exec.Command("ps", "-o", "lstart=", "-p", strconv.Itoa(pid))
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	out, err := cmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	want, err := time.ParseInLocation("Mon Jan _2 15:04:05 2006", strings.TrimSpace(string(out)), time.Local)
	if err != nil {
		t.Fatal(err)
	}
	if d := first.Sub(want); d < -time.Second || d > time.Second {
		t.Fatalf("ProcStart = %v, ps = %v", first, want)
	}
	if _, ok := ProcStart(1 << 30); ok {
		t.Fatal("missing pid reported a start time")
	}
}
