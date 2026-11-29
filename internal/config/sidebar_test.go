package config

import (
	"github.com/BurntSushi/toml"
	"github.com/kazuph/ikesu/internal/teststate"
	"os"
	"path/filepath"
	"testing"
)

func TestSidebarDefaultsBoundsAndDensity(t *testing.T) {
	var c Config
	lo, hi, n, e := c.SidebarBounds()
	if lo != 18 || hi != 72 || n != 26 || e != nil || c.WorkspaceDensity() != "full" || c.AgentScope() != "all" {
		t.Fatal(lo, hi, n, e)
	}
	a, b := 80, 10
	c.UI.SidebarMinWidth = &a
	c.UI.SidebarMaxWidth = &b
	lo, hi, _, e = c.SidebarBounds()
	if e == nil || lo != 18 || hi != 72 {
		t.Fatal("invalid bounds")
	}
	c.UI.AgentPanelScope = "current"
	if c.AgentScope() != "all" {
		t.Fatal("legacy current")
	}
}
func TestSidebarSavePreservesConfigAndFailure(t *testing.T) {
	teststate.Lock(t)
	p := filepath.Join(t.TempDir(), "config.toml")
	teststate.Setenv(t, EnvVar, p)
	if err := os.WriteFile(p, []byte("[agent]\nshell = '/bin/sh'\n[ui]\nsidebar_max_width = 72\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := SaveSidebarSetting("workspace_panel_density", "slim"); err != nil {
		t.Fatal(err)
	}
	c, e := Load()
	if e != nil || c.AgentShell() != "/bin/sh" || c.WorkspaceDensity() != "slim" || *c.UI.SidebarMaxWidth != 72 {
		t.Fatal(c, e)
	}
	if err := os.WriteFile(p, []byte("invalid ["), 0600); err != nil {
		t.Fatal(err)
	}
	if SaveSidebarSetting("agent_panel_scope", "sort") == nil {
		t.Fatal("corrupt config overwritten")
	}
}

func TestG2GeneratedDefaultConfig(t *testing.T) {
	var c Config
	if _, err := toml.Decode(DefaultExample, &c); err != nil {
		t.Fatal(err)
	}
	lo, hi, n, err := c.SidebarBounds()
	if err != nil || lo != 18 || hi != 72 || n != 26 || c.WorkspaceDensity() != "full" || c.AgentScope() != "all" {
		t.Fatal(c)
	}
}

func TestMachineSidebarStyleConfig(t *testing.T) {
	for _, tc := range []struct {
		body, raw, effective string
		warns                bool
	}{
		{"", "", MachineSidebarRules, false},
		{"[ui]\nmachine_sidebar_style=''", "", MachineSidebarRules, false},
		{"[ui]\nmachine_sidebar_style='rules'", MachineSidebarRules, MachineSidebarRules, false},
		{"[ui]\nmachine_sidebar_style='bands'", MachineSidebarBands, MachineSidebarBands, false},
		{"[ui]\nmachine_sidebar_style='unknown'", "", MachineSidebarRules, true},
	} {
		c, err := Decode([]byte(tc.body))
		if err != nil {
			t.Fatal(err)
		}
		if c.UI.MachineSidebarStyle != tc.raw || c.MachineSidebarStyle() != tc.effective || (c.Warning() != "") != tc.warns {
			t.Fatalf("%q: raw=%q effective=%q warning=%q", tc.body, c.UI.MachineSidebarStyle, c.MachineSidebarStyle(), c.Warning())
		}
	}
}
