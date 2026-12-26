package client

import (
	"slices"
	"sort"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/endpoint"
)

const approvalTypingWindow = 10 * time.Second

// approvalReturnPause is how long a view that comes back with its draft takes
// no keys: they were typed for what the person saw before it (the keys held
// during a switch, a second Enter in a closing dialog) and must not answer.
const approvalReturnPause = 500 * time.Millisecond

// approvalState belongs to a display connection, never to the server decision.
type approvalState struct {
	boot      string
	revision  uint64
	pending   []api.Decision
	seen      map[string]bool
	dismissed map[string]bool
	pane      string
	open      string
	selected  string
	checked   map[string]bool
	textMode  bool
	reason    string
	scroll    int
	maxScroll int // from the last painted frame
	follow    bool
	waiting   bool
	painted   string
	drafts    map[string]approvalDraft // by decision, of views left unanswered
	press     approvalPress            // where the held mouse button went down
	returned  bool                     // the view came back with a draft
	pause     time.Time                // it takes no keys until then
}

type approvalPress uint8

const (
	pressNone approvalPress = iota
	pressInside
	pressOutside
)

// approvalDraft is what the person had chosen and typed in a view.
type approvalDraft struct {
	selected, reason  string
	checked           map[string]bool
	textMode, waiting bool
	scroll            int
}

// leave closes the open view and keeps its draft for show.
func (s *approvalState) leave() {
	if s.open != "" {
		if s.drafts == nil {
			s.drafts = make(map[string]approvalDraft)
		}
		s.drafts[s.open] = approvalDraft{s.selected, s.reason, s.checked, s.textMode, s.waiting, s.scroll}
	}
	s.clear()
}

// failed lets the person answer again after the server refused an answer.
func (s *approvalState) failed() {
	s.waiting = false
	for id, draft := range s.drafts {
		draft.waiting = false
		s.drafts[id] = draft
	}
}

func (s *approvalState) clear() {
	s.show("")
}

// show opens the view of a decision as the person left it; "" closes it.
func (s *approvalState) show(id string) {
	draft, returned := s.drafts[id]
	delete(s.drafts, id)
	s.press, s.returned, s.pause = pressNone, returned, time.Time{}
	s.follow, s.painted = false, ""
	s.open, s.selected, s.reason, s.scroll, s.waiting = id, draft.selected, draft.reason, draft.scroll, draft.waiting
	s.checked, s.textMode = draft.checked, draft.textMode
}

// drawn records that the open view is on screen since now.
func (s *approvalState) drawn(now time.Time) {
	s.painted = s.open
	if s.returned {
		s.returned, s.pause = false, now.Add(approvalReturnPause)
	}
}

// scrollBy moves the shown lines, kept between the top and the last full page.
func (s *approvalState) scrollBy(n int) {
	s.scroll, s.follow = max(0, min(s.scroll+n, s.maxScroll)), false
}

func (s *approvalState) update(p *endpoint.DecisionProjection, focused string, now, lastInput time.Time) {
	if p == nil || (s.boot == p.BootID && p.Revision < s.revision) {
		return
	}
	if s.seen == nil {
		s.seen = make(map[string]bool)
		s.dismissed = make(map[string]bool)
	}
	s.boot, s.revision = p.BootID, p.Revision
	s.pending = nil
	for _, d := range p.Pending {
		if (d.Kind != "command_guard" && !(d.Kind == "agent_prompt" && d.LateAnswer) && !(d.Kind == "tool_permission" && d.Origin != nil && d.Origin.Tool != "" && d.Origin.Agent == "claude")) || d.Status != "pending" || d.Origin == nil || d.Origin.OutsidePane || (d.Origin.Machine != "" && d.Origin.Machine != "local") {
			continue
		}
		if _, ok := approvalPaneID(d.Origin.PaneID); ok {
			s.pending = append(s.pending, d)
		}
	}
	sort.SliceStable(s.pending, func(i, j int) bool { return s.pending[i].CreatedUnixMS < s.pending[j].CreatedUnixMS })
	oldOpen := s.open
	exists := false
	for _, d := range s.pending {
		if d.DecisionID == oldOpen {
			exists = true
			break
		}
	}
	if oldOpen != "" && !exists {
		s.clear()
	}
	for id := range s.drafts {
		if !slices.ContainsFunc(s.pending, func(d api.Decision) bool { return d.DecisionID == id }) {
			delete(s.drafts, id)
		}
	}
	for _, d := range s.pending {
		if !s.seen[d.DecisionID] || oldOpen != "" && !exists {
			s.seen[d.DecisionID] = true
			if d.Kind == "command_guard" && s.open == "" && d.Origin.PaneID == focused && (lastInput.IsZero() || now.Sub(lastInput) >= approvalTypingWindow) && !s.dismissed[d.DecisionID] {
				s.show(d.DecisionID)
			}
		}
	}
	s.pane = focused
}

// dismiss closes the open view at the user's request (Esc, a key typed for the
// pane): it stays closed until the user opens it again (Answer, the key).
func (s *approvalState) dismiss() {
	if s.open != "" {
		s.dismissed[s.open] = true
	}
	s.clear()
}

// hide closes the open view without the user asking (the terminal lost focus,
// a menu or dialog is up). autoOpen opens it again, as it was, once that is over.
func (s *approvalState) hide() {
	s.leave()
}

// autoOpen opens the view of the focused pane's oldest command approval the
// user has not dismissed, unless a view is already open or the user typed in
// the last approvalTypingWindow (the keys would land in the view). It runs on
// every paint, so an approval that arrived while the user was typing, away
// from the terminal, or in a menu opens as soon as that is over (2026-12-16:
// aws approvals stayed behind the Answer badge).
func (s *approvalState) autoOpen(focused string, now, lastInput time.Time) {
	if s.open != "" || focused == "" {
		return
	}
	if s.reopen(focused) || !lastInput.IsZero() && now.Sub(lastInput) < approvalTypingWindow {
		return
	}
	for _, d := range s.pending {
		if d.Kind == "command_guard" && d.Origin.PaneID == focused && !s.dismissed[d.DecisionID] {
			s.show(d.DecisionID)
			return
		}
	}
}

// reopen shows the pane's view that the person left open, of any kind and
// without the typing window: the keys since then went to what covered it.
func (s *approvalState) reopen(pane string) bool {
	for _, d := range s.pending {
		if _, left := s.drafts[d.DecisionID]; left && d.Origin.PaneID == pane {
			s.show(d.DecisionID)
			return true
		}
	}
	return false
}

// takesKeys reports whether the open view is on screen and keys go to it,
// not to the pane. Keys that answer an approval are not typing in the pane,
// so they must not hold back the next approval (2026-12-17: the approval right
// after an answered one stayed behind the Answer badge).
func (s *approvalState) takesKeys() bool {
	return s.open != "" && s.painted == s.open && s.current() != nil
}

// openDeadline is when autoOpen may open the focused pane's approval that the
// typing window holds back now, or zero when nothing waits for it. The client
// paints at that time so the view opens even if nothing else redraws.
func (s *approvalState) openDeadline(focused string, lastInput time.Time) time.Time {
	if s.open != "" || focused == "" || lastInput.IsZero() {
		return time.Time{}
	}
	for _, d := range s.pending {
		if d.Kind == "command_guard" && d.Origin.PaneID == focused && !s.dismissed[d.DecisionID] {
			return lastInput.Add(approvalTypingWindow)
		}
	}
	return time.Time{}
}

// openPane opens the pane's view at the person's request, so the keys after it
// are meant for the view and it takes them at once.
func (s *approvalState) openPane(pane string) {
	for _, d := range s.pending {
		if d.Origin.PaneID == pane {
			s.leave()
			s.show(d.DecisionID)
			s.returned = false
			return
		}
	}
}
func (s *approvalState) focus(pane string) {
	if s.pane == pane {
		return
	}
	s.leave()
	s.pane = pane
	if s.reopen(pane) {
		return
	}
	for _, d := range s.pending {
		if d.Kind == "command_guard" && d.Origin.PaneID == pane && !s.dismissed[d.DecisionID] {
			s.show(d.DecisionID)
			return
		}
	}
}

func (s *approvalState) current() *api.Decision {
	for i := range s.pending {
		if s.pending[i].DecisionID == s.open {
			return &s.pending[i]
		}
	}
	return nil
}

// optionSlot is the index in api.DecisionOptionSlots of the option with id, or -1.
// Options sharing a Group are one slot: one row with a choice of hours.
func optionSlot(slots [][]int, options []api.DecisionOption, id string) int {
	for n, slot := range slots {
		for _, i := range slot {
			if options[i].ID == id {
				return n
			}
		}
	}
	return -1
}

// selectOption selects the slot with that number. A grouped slot selects its
// first (default) choice unless one of its choices is already selected.
func (s *approvalState) selectOption(number int) {
	d := s.current()
	if d == nil {
		return
	}
	slots := api.DecisionOptionSlots(d.Options)
	if number > 0 && number <= len(slots) && optionSlot(slots, d.Options, s.selected) != number-1 {
		s.selected = d.Options[slots[number-1][0]].ID
	}
}

// moveSelection selects the slot above (-1) or below (+1) the current one;
// with nothing selected, down picks the first slot and up the last.
func (s *approvalState) moveSelection(step int) {
	d := s.current()
	if d == nil || len(d.Options) == 0 {
		return
	}
	slots := api.DecisionOptionSlots(d.Options)
	at := optionSlot(slots, d.Options, s.selected)
	var next int
	switch {
	case at < 0 && step > 0:
		next = 0
	case at < 0:
		next = len(slots) - 1
	default:
		next = min(len(slots)-1, max(0, at+step))
	}
	if next != at {
		s.selected = d.Options[slots[next][0]].ID
	}
	s.follow = true
}

// moveChoice picks the previous (-1) or next (+1) choice of the selected
// grouped slot (the hours of 任せる); other slots ignore it.
func (s *approvalState) moveChoice(step int) bool {
	d := s.current()
	if d == nil {
		return false
	}
	slots := api.DecisionOptionSlots(d.Options)
	at := optionSlot(slots, d.Options, s.selected)
	if at < 0 || len(slots[at]) < 2 {
		return false
	}
	slot := slots[at]
	for k, i := range slot {
		if d.Options[i].ID == s.selected {
			s.selected = d.Options[slot[min(len(slot)-1, max(0, k+step))]].ID
			break
		}
	}
	s.follow = true
	return true
}

func (s *approvalState) selectedReject() bool {
	d := s.current()
	if d == nil {
		return false
	}
	for _, option := range d.Options {
		if option.ID == s.selected {
			return option.Role == "reject"
		}
	}
	return false
}

func (s *approvalState) answer() *api.DecisionAnswerParams {
	d := s.current()
	if d == nil || s.waiting {
		return nil
	}
	if d.LateAnswer {
		answer := &api.DecisionAnswerParams{DecisionID: d.DecisionID}
		for _, option := range d.Options {
			if d.MultiSelect && s.checked[option.ID] || !d.MultiSelect && s.selected == option.ID {
				answer.OptionIDs = append(answer.OptionIDs, option.ID)
			}
		}
		if d.AllowText && s.reason != "" {
			text := s.reason
			answer.Text = &text
		}
		if len(answer.OptionIDs) == 0 && answer.Text == nil {
			return nil
		}
		return answer
	}
	if s.selected == "" {
		return nil
	}
	for _, option := range d.Options {
		if option.ID == s.selected {
			id := s.selected
			answer := &api.DecisionAnswerParams{DecisionID: d.DecisionID, OptionID: &id}
			if d.AllowText && s.reason != "" {
				text := s.reason
				answer.Text = &text
			}
			return answer
		}
	}
	return nil
}
