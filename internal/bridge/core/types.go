// Package core provides shared daemon locking, decision watching, spec formatting,
// client-view tracking, safe media fetching, and attachment storage for Go bridges.
package core

import "github.com/kazuph/ikesu/internal/api"

// Machine identifies the origin host in decision watch and snapshot events.
type Machine struct {
	ID    string `json:"id"`
	Label string `json:"label"`
}

// DetailField is one monospace or plain key/value row in a dialog spec.
type DetailField struct {
	Label     string `json:"label"`
	Value     string `json:"value"`
	Monospace bool   `json:"monospace,omitempty"`
}

// ApprovalField is a parsed Japanese command-guard justification field.
type ApprovalField struct {
	Label string `json:"label"`
	Value string `json:"value"`
}

// ApprovalRange marks the target_command prefix inside approval_command
// in UTF-16 code units (matching NSString/NSRange in the Mac dialog).
type ApprovalRange struct {
	Start  int `json:"start"`
	Length int `json:"length"`
}

// SpecOption matches mac-dialog-decisions/spec.mjs option objects.
type SpecOption struct {
	ID                 string `json:"id"`
	Label              string `json:"label"`
	Description        string `json:"description"`
	Preview            string `json:"preview"`
	PreviewUnavailable bool   `json:"preview_unavailable"`
	// Group, GroupLabel and ChoiceLabel carry api.DecisionOption's grouping:
	// options sharing a Group are one control, a pulldown of ChoiceLabel plus
	// one button labeled GroupLabel.
	Group       string `json:"group,omitempty"`
	GroupLabel  string `json:"group_label,omitempty"`
	ChoiceLabel string `json:"choice_label,omitempty"`
}

// DialogAttachment identifies an attached image in a dialog draft or result.
type DialogAttachment struct {
	Path string `json:"path"`
	Name string `json:"name"`
}

// DialogDraft preserves pending user selections and text across dialog reopenings.
type DialogDraft struct {
	OptionIDs   []string           `json:"option_ids"`
	Text        string             `json:"text"`
	Attachments []DialogAttachment `json:"attachments,omitempty"`
}

// DialogSpec mirrors the JSON specification produced by buildDialogSpec in spec.mjs.
type DialogSpec struct {
	MediaSources          []string          `json:"media_sources"`
	Kind                  string            `json:"kind"`
	MachineID             string            `json:"machine_id"`
	WindowTitle           string            `json:"window_title"`
	Source                string            `json:"source"`
	Location              string            `json:"location"`
	ApprovalCommand       string            `json:"approval_command"`
	ApprovalUnits         []api.CommandUnit `json:"approval_units"`
	ApprovalUnitsHeading  string            `json:"approval_units_heading"`
	ApprovalVariables     []string          `json:"approval_variables,omitempty"`
	PermissionExplanation string            `json:"permission_explanation"`
	PermissionCommandNote string            `json:"permission_command_note"`
	PermissionWarning     string            `json:"permission_warning"`
	ApprovalTargetRange   *ApprovalRange    `json:"approval_target_range"`
	ApprovalFields        []ApprovalField   `json:"approval_fields"`
	Machine               string            `json:"machine"`
	Title                 string            `json:"title"`
	Body                  string            `json:"body"`
	DisplayBody           string            `json:"display_body,omitempty"`
	QuestionLabel         string            `json:"question_label"`
	Details               []DetailField     `json:"details"`
	Options               []SpecOption      `json:"options"`
	MultiSelect           bool              `json:"multi_select"`
	AllowText             bool              `json:"allow_text"`
	Deadline              string            `json:"deadline"`
	QueueRemaining        int               `json:"queue_remaining"`
	LaterLabel            string            `json:"later_label"`
	DaemonPID             int               `json:"daemon_pid"`
	DecisionID            string            `json:"decision_id"`
	Draft                 *DialogDraft      `json:"draft,omitempty"`
	DraftDirectory        string            `json:"draft_directory,omitempty"`
	PresentInBackground   bool              `json:"present_in_background,omitempty"`
	ResultPath            string            `json:"result_path,omitempty"`
	DaemonOwner           string            `json:"daemon_owner,omitempty"`
	DaemonOwnershipPath   string            `json:"daemon_ownership_path,omitempty"`
}

// RichContent holds discovered HTTP links, image paths/URLs, video paths/URLs, and local HTML pages.
type RichContent struct {
	Links  []string `json:"links"`
	Images []string `json:"images"`
	Videos []string `json:"videos,omitempty"`
	Audios []string `json:"audios,omitempty"`
	Pages  []string `json:"pages,omitempty"`
}
