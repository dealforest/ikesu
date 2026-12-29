package client

import (
	"slices"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/machinestat"
)

func resourcesEndpoint(methods ...string) *managedEndpoint {
	return &managedEndpoint{status: "online", attempt: 1,
		connection: &endpointConnection{writer: &writer{available: endpoint.Generation, methods: methods}}}
}

// Numbers are shown only while they describe the machine now.
func TestMachineResourcesAreNeverOld(t *testing.T) {
	cpu := 38
	report := &machinestat.Report{CPU: &cpu}
	m := &machineClient{settings: &localSettings{config: &config.Config{}}}
	e := resourcesEndpoint(endpoint.MachineResources)
	now := time.Now().Add(-5 * time.Second)

	if got := m.resourcesShown(e, now); got == nil || !got.Stale {
		t.Fatalf("before the first measurement: %+v, want unknown values", got)
	}
	if !m.resourcesDeadline(e).IsZero() {
		t.Fatal("unknown values wait for a repaint")
	}
	if !m.updateResources(e, report, now) {
		t.Fatal("the first measurement does not repaint")
	}
	if m.updateResources(e, report, now.Add(time.Second)) {
		t.Fatal("an equal measurement repaints")
	}
	last := now.Add(time.Second)
	if got := m.resourcesShown(e, last.Add(resourcesTTL-time.Second)); got == nil || got.Stale || *got.CPU != 38 {
		t.Fatalf("a current measurement: %+v", got)
	}
	if got := m.resourcesShown(e, last.Add(resourcesTTL)); got == nil || !got.Stale {
		t.Fatalf("after %v without a measurement: %+v, want unknown values", resourcesTTL, got)
	}
	if at := m.resourcesDeadline(e); at.Before(last.Add(resourcesTTL-time.Second)) || at.After(last.Add(resourcesTTL+time.Second)) {
		t.Fatalf("repaint at %v, want about %v", at, last.Add(resourcesTTL))
	}

	aged := *report
	aged.Age = resourcesTTL - 2*time.Second
	m.updateResources(e, &aged, last)
	if got := m.resourcesShown(e, last.Add(time.Second)); got == nil || got.Stale {
		t.Fatalf("a measurement that was sent late: %+v", got)
	}
	if got := m.resourcesShown(e, last.Add(2*time.Second)); got == nil || !got.Stale {
		t.Fatalf("a measurement that was sent late lives longer than others: %+v", got)
	}
	m.updateResources(e, report, last)

	e.attempt++ // connected again
	if got := m.resourcesShown(e, last); got == nil || !got.Stale {
		t.Fatalf("after a reconnect: %+v, want unknown values", got)
	}
	e.attempt--
	e.status = "reconnecting"
	if got := m.resourcesShown(e, last); got != nil {
		t.Fatalf("a machine that is not connected shows %+v", got)
	}
	if old := resourcesEndpoint("input"); m.resourcesShown(old, now) != nil {
		t.Fatal("a server that cannot measure has a row")
	}
	e.status = "online"
	off := false
	m.settings.config.UI.MachineResources = &off
	if got := m.resourcesShown(e, last); got != nil {
		t.Fatalf("turned off in the config, but shows %+v", got)
	}
}

// Real servers measure and the sidebar shows both machines.
func TestMachineResourcesFromRealServers(t *testing.T) {
	t.Parallel()
	h := newRightMachineHarness(t)
	h.until("the numbers of both machines", func() bool {
		return !slices.ContainsFunc(h.m.order, func(id string) bool {
			got := h.m.resourcesShown(h.m.endpoints[id], time.Now())
			return got == nil || got.Stale || got.Load == nil || got.CPU == nil || got.Memory == nil || got.Disk == nil
		})
	})
}

// One machine alone has no rows, so its server is not asked to measure.
func TestMachineResourcesAreMeasuredOnlyWhileDrawn(t *testing.T) {
	t.Parallel()
	h := newRightMachineHarness(t)
	m := h.m
	wanted := func() (n int) {
		for _, e := range m.endpoints {
			if e.connection.wantResources {
				n++
			}
		}
		return n
	}
	paint := func(want int, when string) {
		t.Helper()
		m.outputFence.Accept([]byte("\x1b[0n"))
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
		if got := wanted(); got != want {
			t.Fatalf("%s: %d machines are measured, want %d", when, got, want)
		}
	}
	paint(2, "two machines")
	off := false
	m.settings.config.UI.MachineResources = &off
	paint(0, "turned off")
	m.settings.config.UI.MachineResources = nil
	paint(2, "turned on again")
	state := m.endpoints["local"].snapshot.State
	cols := state.SidebarSize
	state.SidebarMin, state.SidebarSize = 1, 2
	paint(0, "two columns")
	state.SidebarSize = cols
	paint(2, "wide again")
	m.order = []string{"local"}
	paint(0, "Local alone")
}
