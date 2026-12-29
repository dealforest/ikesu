//go:build linux

package machinestat

import (
	"math"
	"os"
	"strconv"
	"strings"
)

func readCPU() (cpuCounters, bool) {
	data, err := os.ReadFile("/proc/stat")
	if err != nil {
		return cpuCounters{}, false
	}
	return parseProcStat(string(data))
}

func memoryPercent() *int {
	data, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return nil
	}
	return parseMeminfo(string(data))
}

// parseProcStat reads the "cpu" line: user nice system idle iowait irq
// softirq steal. The later guest fields are already part of user and nice.
func parseProcStat(data string) (cpuCounters, bool) {
	line, _, _ := strings.Cut(data, "\n")
	fields := strings.Fields(line)
	if len(fields) < 5 || fields[0] != "cpu" {
		return cpuCounters{}, false
	}
	var c cpuCounters
	for i, field := range fields[1:min(len(fields), 9)] {
		n, err := strconv.ParseUint(field, 10, 64)
		if err != nil {
			return cpuCounters{}, false
		}
		c.total += n
		if i != 3 && i != 4 { // idle and iowait
			c.busy += n
		}
	}
	return c, true
}

func parseMeminfo(data string) *int {
	var total, available uint64
	var haveAvailable bool
	for line := range strings.Lines(data) {
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		n, err := strconv.ParseUint(fields[1], 10, 64)
		if err != nil {
			continue
		}
		switch fields[0] {
		case "MemTotal:":
			total = n
		case "MemAvailable:":
			available, haveAvailable = n, true
		}
	}
	if !haveAvailable || available > total {
		return nil
	}
	return percent(total-available, total)
}

func loadAverage() *float64 {
	data, err := os.ReadFile("/proc/loadavg")
	if err != nil {
		return nil
	}
	return parseLoadavg(string(data))
}

func parseLoadavg(data string) *float64 {
	fields := strings.Fields(data)
	if len(fields) == 0 {
		return nil
	}
	v, err := strconv.ParseFloat(fields[0], 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) || v < 0 {
		return nil
	}
	return &v
}
