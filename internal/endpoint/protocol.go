// Package endpoint defines the display transport independently of the API.
package endpoint

import "fmt"

const OpenLinkMessage = "open_link"
const CopyTextMessage = "copy_text"
const CopySelectionMessage = "copy_selection"
const MaxClipboardBytes = 1 << 20

const ProtocolVersion = 1
const Generation = 5
const InputReceiptGeneration = 5
const NotificationGeneration = 4
const MinGeneration = 1
const MachineGeneration = 2

type Peer struct {
	Protocol      int      `json:"protocol"`
	Generation    int      `json:"generation"`
	MinGeneration int      `json:"min_generation"`
	Methods       []string `json:"methods,omitempty"`
	SurfaceCodecs []string `json:"surface_codecs,omitempty"`
}

func GraphicsPeer() Peer {
	peer := Current()
	peer.SurfaceCodecs = append(peer.SurfaceCodecs, GraphicsPatchCodec)
	peer.Methods = append(peer.Methods, "control")
	return WithGraphicsFiles(peer)
}

func HasGraphicsPatches(peer Peer) bool {
	for _, codec := range peer.SurfaceCodecs {
		if codec == GraphicsPatchCodec {
			return true
		}
	}
	return false
}

// SidebarMenuLeft advertises the menu position used for display input.
const SidebarMenuLeft = "sidebar_menu_left"

// RightSidebarPlugins advertises that the display reserves rows for right plugins.
const RightSidebarPlugins = "right_sidebar_plugins"

// SidebarPanelRules advertises that the display draws a plugin heading
// between two rules, so a click lands on the same row on both ends.
const SidebarPanelRules = "sidebar_panel_rules"

func Current() Peer {
	peer := Peer{Protocol: ProtocolVersion, Generation: Generation, MinGeneration: MinGeneration,
		Methods: []string{"client_view", "input", "paste", "resize", "rendered", "preferences_error", "config_result", "visibility", "workspace_select", "workspace_select_generation", "workspace_menu", "workspace_new", "section_toggle", SidebarMenuLeft, "oyagoi_view", "oyagoi_check", "view_config", "machine_menu", "decision_answer", "sidebar_panel", "sidebar_continuous", RightSidebarPlugins, SidebarPanelRules, "input_receipt", "idle_panes", "idle_delete", PruneScan, PruneExec, PruneScanCancel, OpenLinkMessage, CopyTextMessage, CopySelectionMessage, Runaway}}
	if ExperimentalFlatDiff {
		peer.SurfaceCodecs = []string{FlatDiffCodec}
	}
	return peer
}

// MachinePeer refuses an older server before it can create a visible viewer.
func MachinePeer() Peer {
	peer := Current()
	peer.MinGeneration = MachineGeneration
	return peer
}

func RequiredGeneration(method string) int {
	switch method {
	case "input_receipt":
		return InputReceiptGeneration
	case "decision_answer":
		return DecisionGeneration
	case "visibility", "workspace_select", "workspace_select_generation", "workspace_menu", "workspace_new", "section_toggle", SidebarMenuLeft, "oyagoi_view", "oyagoi_check", "view_config", "machine_menu":
		return MachineGeneration
	default:
		return 1
	}
}

func Negotiate(client, server Peer) (int, error) {
	if client.Protocol != server.Protocol {
		return 0, fmt.Errorf("protocol_unsupported: display protocol %d requires %d", client.Protocol, server.Protocol)
	}
	if client.Generation < 1 || client.MinGeneration < 1 || client.MinGeneration > client.Generation {
		return 0, fmt.Errorf("endpoint_generation_unsupported: upgrade the display client to endpoint generation 1 or later")
	}
	if server.Generation < 1 || server.MinGeneration < 1 || server.MinGeneration > server.Generation {
		return 0, fmt.Errorf("endpoint_generation_unsupported: upgrade the server to endpoint generation 1 or later")
	}
	if client.Generation < server.MinGeneration {
		return 0, fmt.Errorf("endpoint_generation_unsupported: server requires generation %d", server.MinGeneration)
	}
	if server.Generation < client.MinGeneration {
		return 0, fmt.Errorf("endpoint_generation_newer: client requires generation %d", client.MinGeneration)
	}
	return min(client.Generation, server.Generation), nil
}

func Allows(available, required int, methods []string, method string) bool {
	if available < required {
		return false
	}
	for _, name := range methods {
		if name == method {
			return true
		}
	}
	return false
}
