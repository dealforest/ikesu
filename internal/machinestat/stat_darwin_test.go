//go:build darwin

package machinestat

import (
	"encoding/binary"
	"math"
	"testing"
)

func TestLoadAverageDarwin(t *testing.T) {
	var raw [24]byte
	binary.NativeEndian.PutUint32(raw[0:4], 19661) // 19661 / 2048 ≈ 9.6001
	binary.NativeEndian.PutUint64(raw[16:24], 2048)
	got := parseLoadavg(raw[:])
	if got == nil || math.Abs(*got-9.6) > 0.01 {
		t.Fatalf("parseLoadavg = %v, want ~9.6", got)
	}
	if parseLoadavg(raw[:20]) != nil {
		t.Fatal("short buffer was accepted")
	}
	binary.NativeEndian.PutUint64(raw[16:24], 0)
	if parseLoadavg(raw[:]) != nil {
		t.Fatal("zero fscale was accepted")
	}
	live := loadAverage()
	if live == nil || *live < 0 || math.IsNaN(*live) || math.IsInf(*live, 0) {
		t.Fatalf("loadAverage() = %v", live)
	}
}
