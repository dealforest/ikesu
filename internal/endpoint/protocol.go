// Package endpoint defines the display transport independently of the API.
package endpoint

import (
	"fmt"
	"time"
)

const OpenLinkMessage = "open_link"
const CopyTextMessage = "copy_text"
const CopySelectionMessage = "copy_selection"

// ViewActionMessage advertises that an "input" key may name the action
// (view_action, action_index) the display client's own config gives it:
// zoom_focus_cycle, the sidebar toggles, focus history, space switching.
// The key keeps its order with every other key; the server runs the action
// where its own binding would run (tui.Viewer.InputAction).
const ViewActionMessage = "view_action"
const MaxClipboardBytes = 1 << 20

// InputOrderMethod advertises client-wide input sequence numbers: the
// display client keeps numbering its keys across reconnects (hello carries
// its identity and last number), and the server drops a key older than one
// it already processed for that client.
const InputOrderMethod = "input_order"

// InputHeldMessage answers "input_hold" after everything typed earlier. Later
// keys wait for "restart" or "input_resume", which says if it came in time.
const InputHeldMessage = "input_held"

// HeldInputLost is shown without what was typed: it may be a password.
const HeldInputLost = "サーバーの入れ替え中に打った文字に、届いていない分があるかもしれません。画面を確かめてください"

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

// CommandHints starts or ends the ⌘ hints of a display whose sidebar the
// server draws (Ikesu.app told the client ⌘ alone is held).
const CommandHints = "command_hints"

// SidebarPanelToggle folds or opens a plugin section by its key (⌘J/⌘K
// rests on its heading and Enter is pressed on the display).
const SidebarPanelToggle = "sidebar_panel_toggle"

// SidebarPanelRules advertises that the display draws a plugin heading
// between two rules, so a click lands on the same row on both ends.
const SidebarPanelRules = "sidebar_panel_rules"

// MachineResources advertises the CPU, memory, disk and GPU use a server
// measures on its own machine. A display asks for it with a message of this
// type while it draws the rows, and takes the request back when it stops. The
// server answers with a message of this type for every measurement.
const MachineResources = "machine_resources"

// MachineResourcesInterval is the time between two measurements.
const MachineResourcesInterval = 10 * time.Second

// WorkspaceMenuClick advertises that clicking inside an open menu clears
// justOpened on press, so a client opening a menu via workspace_menu may
// suppress the triggering release without swallowing the first item click.
const WorkspaceMenuClick = "workspace_menu_click"

func Current() Peer {
	peer := Peer{Protocol: ProtocolVersion, Generation: Generation, MinGeneration: MinGeneration,
		Methods: []string{"client_view", "input", "paste", "resize", "rendered", "preferences_error", "config_result", "visibility", "workspace_select", "workspace_select_generation", "workspace_menu", WorkspaceMenuClick, "workspace_new", "section_toggle", SidebarMenuLeft, "oyagoi_view", "oyagoi_check", "view_config", "machine_menu", "decision_answer", "sidebar_panel", "sidebar_continuous", RightSidebarPlugins, SidebarPanelRules, SidebarPanelToggle, CommandHints, "input_receipt", InputOrderMethod, InputHeldMessage, "idle_panes", "idle_delete", PruneScan, PruneExec, PruneScanCancel, OpenLinkMessage, CopyTextMessage, CopySelectionMessage, Runaway, ViewActionMessage, MachineResources}}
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
	case "input_receipt", InputOrderMethod:
		return InputReceiptGeneration
	case "decision_answer":
		return DecisionGeneration
	case "visibility", "workspace_select", "workspace_select_generation", "workspace_menu", WorkspaceMenuClick, "workspace_new", "section_toggle", SidebarMenuLeft, "oyagoi_view", "oyagoi_check", "view_config", "machine_menu":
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
