package tui

import (
	"fmt"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/status"
	"time"
)

type ReportTransfer struct {
	Agent, State string
	Unseen       bool
	Source       string
	At           time.Time
}
type HandoffState struct {
	State               *model.AppState
	Counters            model.HandoffCounters
	Sessions            map[int]AgentRecord
	Reported            map[int]ReportTransfer
	BlockerObservations map[int]blockerObservation
	Scroll              map[int]int
	Trackers            map[int]status.Transfer
	Fossils             map[int]FossilTransfer
	VisibleIdle         map[int]time.Time
	AgentStates         map[int]string
	AgentSequences      map[int]uint64
	AgentCounter        uint64
	SizeBases           map[int]sizeBasisTransfer
	WorkspaceLabels     map[int]workspaceLabelTransfer
	WorkspaceNames      map[int]string
	UpgradeToast        *UpgradeToastTransfer
}

type UpgradeToastTransfer struct {
	Title, Body, Kind string
	Until             time.Time
}

type workspaceLabelTransfer struct {
	Cwd, Name string
}

// Only the private live-handoff stream carries these display snapshots.
// Session JSON and the public model retain their existing shape.
type sizeBasisTransfer struct {
	Display      model.AppState
	CellW, CellH int
}

type FossilTransfer struct {
	Fingerprint string
	Since       time.Time
}

func (a *App) HandoffState() HandoffState {
	t := HandoffState{State: a.st, Counters: a.st.HandoffCounters(), Sessions: a.SessionRecords(), Reported: map[int]ReportTransfer{}, Scroll: a.scroll, BlockerObservations: a.blockerObservations}
	if a.toast != nil && a.toast.upgrade && time.Now().Before(a.toast.until) {
		t.UpgradeToast = &UpgradeToastTransfer{a.toast.title, a.toast.body, a.toast.kind, a.toast.until}
	}
	t.WorkspaceLabels = map[int]workspaceLabelTransfer{}
	for id, label := range a.workspaceLabels {
		t.WorkspaceLabels[id] = workspaceLabelTransfer{label.cwd, label.name}
	}
	t.WorkspaceNames = map[int]string{}
	for index, name := range a.workspaceNames {
		t.WorkspaceNames[index] = name
	}
	t.Trackers, t.Fossils = map[int]status.Transfer{}, map[int]FossilTransfer{}
	for id, tr := range a.trackers {
		t.Trackers[id] = tr.Transfer()
	}
	for id, f := range a.fossils {
		t.Fossils[id] = FossilTransfer{f.fp, f.since}
	}
	t.VisibleIdle, t.AgentStates, t.AgentSequences, t.AgentCounter = a.visibleIdle, a.agentStates, a.agentStateSeq, a.agentStateCounter
	for id, r := range a.reported {
		t.Reported[id] = ReportTransfer{Agent: r.agent, State: r.state, Unseen: r.unseen, Source: r.source, At: r.at}
	}
	t.SizeBases = map[int]sizeBasisTransfer{}
	for tab, basis := range a.sizeOwners {
		view := model.AppState{Cols: basis.cols, Rows: basis.rows}
		basis.display.apply(&view)
		t.SizeBases[tab.ID] = sizeBasisTransfer{view, basis.cellW, basis.cellH}
	}
	return t
}
func (a *App) RestoreHandoff(t HandoffState) {
	a.st = t.State
	if toast := t.UpgradeToast; toast != nil && time.Now().Before(toast.Until) {
		a.ShowUpgradeToast(toast.Title, toast.Body, toast.Kind)
		a.toast.until = toast.Until
	}
	a.workspaceLabels = map[int]workspaceDirectoryLabel{}
	for id, label := range t.WorkspaceLabels {
		a.workspaceLabels[id] = workspaceDirectoryLabel{label.Cwd, label.Name}
	}
	a.workspaceNames = t.WorkspaceNames
	a.st.RestoreHandoffCounters(t.Counters)
	a.st.EnsureWorkspaceGenerations()
	a.sizeViewer, a.sizeViewers = nil, nil
	a.sizeOwners = map[*model.Tab]ptySizeBasis{}
	for _, ws := range a.st.Workspaces {
		for _, tab := range ws.Tabs {
			if view, ok := t.SizeBases[tab.ID]; ok {
				a.sizeOwners[tab] = ptySizeBasis{cols: view.Display.Cols, rows: view.Display.Rows, cellW: view.CellW, cellH: view.CellH, display: captureDisplay(&view.Display)}
			}
		}
	}
	a.sessions = map[int]*AgentRecord{}
	for id, r := range t.Sessions {
		rec := r
		a.sessions[id] = &rec
	}
	a.reported = map[int]reportedPane{}
	for id, r := range t.Reported {
		a.reported[id] = reportedPane{agent: r.Agent, state: r.State, unseen: r.Unseen, source: r.Source, at: r.At}
	}
	a.scroll = t.Scroll
	a.blockerObservations = t.BlockerObservations
	a.activity = nil
	a.trackers, a.fossils = map[int]*status.Tracker{}, map[int]*fossilWatch{}
	for id, tr := range t.Trackers {
		a.trackers[id] = status.Restore(tr)
	}
	for id, f := range t.Fossils {
		a.fossils[id] = &fossilWatch{f.Fingerprint, f.Since}
	}
	a.visibleIdle, a.agentStates, a.agentStateSeq, a.agentStateCounter = t.VisibleIdle, t.AgentStates, t.AgentSequences, t.AgentCounter
	a.dirty = true
}

// RetireHandoff exits the loop without invoking the normal quit effects.
func (a *App) RetireHandoff() { a.quit = true; a.quitHook = nil }

// BeginHandoff and EndHandoff run on the app loop.
func (a *App) BeginHandoff() error {
	if a.worktreeMutations != 0 {
		return fmt.Errorf("worktree operation in progress")
	}
	a.handoffStarting = true
	return nil
}

func (a *App) EndHandoff() { a.handoffStarting = false }
