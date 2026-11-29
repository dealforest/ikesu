package cli

import (
	"context"
	"encoding/json"
	"fmt"
	"github.com/kazuph/ikesu/internal/childenv"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/kazuph/ikesu/internal/machine"
)

const machineHelp = `Usage:
  ikesu machine list [--json]
  ikesu machine add <ssh-target> --label <label> [--remote-session <name>]
  ikesu machine rename <label-or-id> --label <label>
  ikesu machine remove <label-or-id>
  ikesu machine connect <label-or-id>
  ikesu machine disconnect <label-or-id>
  ikesu machine enable <label-or-id>
  ikesu machine disable <label-or-id>

Saved machines contain only a label, SSH target, explicit ikesu session, and enabled state.
SSH credentials and key material remain owned by OpenSSH.
Adding probes SSH reachability first; unreachable machines are not saved.
Enable and disable are aliases for connect and disconnect.
Removing or disconnecting a machine leaves its remote sessions running.
`

func (r *runner) remoteMachineBinary() string {
	if bin := r.o.getenv("IKESU_MACHINE_REMOTE_BINARY"); bin != "" {
		return bin
	}
	return "ikesu"
}

func (r *runner) catalog() machine.Catalog {
	return machine.Catalog{Path: filepath.Join(filepath.Dir(r.socketPath()), "machines.json")}
}

func (r *runner) machineCLI(args []string) int {
	if len(args) == 0 {
		fmt.Fprint(r.errOut(), machineHelp)
		return 2
	}
	for i, arg := range args {
		if (i == 0 && arg == "help") || arg == "--help" || arg == "-h" {
			fmt.Fprint(r.out(), machineHelp)
			return 0
		}
	}
	c := r.catalog()
	if args[0] == "list" {
		profiles := c.Load()
		if len(args) == 2 && args[1] == "--json" {
			b, _ := json.MarshalIndent(profiles, "", "  ")
			fmt.Fprintln(r.out(), string(b))
			return 0
		}
		if len(args) != 1 {
			fmt.Fprintln(r.errOut(), "unknown machine list option")
			return 2
		}
		if len(profiles) == 0 {
			fmt.Fprintln(r.out(), "No saved SSH machines.")
		}
		for _, p := range profiles {
			state := "disconnected"
			if p.Enabled {
				state = "enabled"
			}
			fmt.Fprintf(r.out(), "%s\t%s\t%s\t%s\t%s\n", p.ID, p.Label, p.Target, p.Session, state)
		}
		return 0
	}
	if len(args) < 2 {
		fmt.Fprint(r.errOut(), machineHelp)
		return 2
	}
	action, ref := args[0], args[1]
	switch action {
	case "connect":
		action = "enable"
	case "disconnect":
		action = "disable"
	case "add", "rename", "remove", "enable", "disable":
	default:
		fmt.Fprint(r.errOut(), machineHelp)
		return 2
	}
	label, session := "", "default"
	for i := 2; i < len(args); {
		flag := args[i]
		if flag != "--label" && (flag != "--remote-session" || action != "add") {
			fmt.Fprintf(r.errOut(), "unknown machine %s option: %s\n", action, flag)
			return 2
		}
		v, ok := flagValue(args, &i)
		if !ok {
			fmt.Fprintf(r.errOut(), "missing value for %s\n", flag)
			return 2
		}
		if flag == "--label" {
			label = v
		} else {
			session = v
		}
	}
	var p machine.Profile
	var err error
	if action == "add" {
		if err = machine.ValidateAdd(c.Load(), ref, label, session); err != nil {
			fmt.Fprintln(r.errOut(), "error:", err)
			return 2
		}
		p, err = c.Add(context.Background(), ref, label, session)
	} else {
		if action == "rename" && label == "" {
			fmt.Fprintln(r.errOut(), "error: --label is required")
			return 2
		}
		if action != "rename" && len(args) != 2 {
			fmt.Fprintln(r.errOut(), "unexpected machine option")
			return 2
		}
		p, err = c.Change(ref, action, label, nil)
	}
	if err != nil {
		fmt.Fprintln(r.errOut(), "error:", err)
		return 1
	}
	verbs := map[string]string{"add": "Saved", "rename": "Renamed", "remove": "Removed", "enable": "Enabled", "disable": "Disabled"}
	fmt.Fprintf(r.out(), "%s SSH machine %s.\n", verbs[action], p.ID)
	return 0
}

// ForwardMachine finishes a global machine invocation before any local API dispatch.
func ForwardMachine(ref string, args []string, o Options) int {
	r := &runner{o: o}
	for _, arg := range args {
		if arg == "--help" || arg == "-h" {
			return r.helpCLI()
		}
	}
	if len(args) == 0 {
		MachineUsageError(r.errOut(), "--machine requires a subcommand")
		return 2
	}
	for _, arg := range args {
		if arg == "--remote" || strings.HasPrefix(arg, "--remote=") {
			MachineUsageError(r.errOut(), "--remote can only be used with the default launch command")
			return 2
		}
	}
	switch args[0] {
	case "agent", "pane", "workspace", "worktree":
	default:
		MachineUsageError(r.errOut(), "--machine can only route agent, pane, workspace, or worktree")
		return 2
	}
	p, err := resolveForwardMachine(r.catalog().Load(), ref)
	if err != nil {
		fmt.Fprintln(r.errOut(), "error:", err)
		return 1
	}
	cmd := childenv.Command("ssh", machine.ForwardArgs(p, r.remoteMachineBinary(), args)...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, r.out(), r.errOut()
	if err := cmd.Run(); err != nil {
		if e, ok := err.(*exec.ExitError); ok {
			if e.ExitCode() == 255 {
				fmt.Fprintln(r.errOut(), "SSH connection failed; no local command was executed")
				return 1
			}
			return e.ExitCode()
		}
		fmt.Fprintln(r.errOut(), "SSH forwarding failed:", err)
		return 1
	}
	return 0
}

func MachineRemoteConflict(args []string) bool {
	remote, saved := false, false
	for _, arg := range args {
		if arg == "--" {
			break
		}
		if arg == "--remote" || strings.HasPrefix(arg, "--remote=") {
			remote = true
		}
		if arg == "--machine" || strings.HasPrefix(arg, "--machine=") {
			saved = true
		}
	}
	return remote && saved
}
