package server

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/model"
)

// The app loop owns this state after startup. Keep the decision ID so that an
// impact change can revoke this approval without touching another decision.
type storedSpaceGrant struct {
	api.GuardSpaceGrant
	WorkspaceID         string    `json:"workspace_id"`
	WorkspaceGeneration string    `json:"workspace_generation"`
	DecisionID          string    `json:"decision_id"`
	Created             time.Time `json:"created,omitempty"`
}

type storedGuardGrants struct {
	Grants      []storedSpaceGrant   `json:"grants"`
	PaneEntered map[string]time.Time `json:"pane_entered,omitempty"`
}

func (s *Server) guardGrantsPath() string {
	return filepath.Join(s.dir, api.GuardGrantsFilename)
}

func (s *Server) liveSpaceGrant(g storedSpaceGrant, now time.Time) bool {
	if g.WorkspaceGeneration == "" || !g.Expires.After(now) || !api.GuardGrantClass(g.Class) {
		return false
	}
	index := s.findWorkspace(g.WorkspaceID)
	return index >= 0 && s.app.State().Workspaces[index].Generation == g.WorkspaceGeneration
}

func (s *Server) loadGuardGrants() error {
	path := s.guardGrantsPath()
	info, err := os.Lstat(path)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm() != 0600 {
		return fmt.Errorf("unexpected permissions or type on %s", path)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	var file storedGuardGrants
	if err := json.Unmarshal(data, &file); err != nil {
		// The first release wrote the grants as a bare array.
		if legacyErr := json.Unmarshal(data, &file.Grants); legacyErr != nil {
			return err
		}
	}
	// A live handoff brings the newest entry times; a failed save may have left
	// the file older, so keep the later of the two.
	entered := file.PaneEntered
	for generation, at := range s.guardPaneEntered {
		if entered == nil {
			entered = map[string]time.Time{}
		}
		if at.After(entered[generation]) {
			entered[generation] = at
		}
	}
	s.guardPaneEntered = entered
	stored := file.Grants
	var active []storedSpaceGrant
	if len(stored) > 0 {
		store, err := s.db()
		if err != nil {
			return err
		}
		now := time.Now()
		for _, g := range stored {
			if !s.liveSpaceGrant(g, now) {
				continue
			}
			d, err := store.Decision(g.DecisionID)
			if err != nil || !d.IsApproval() || d.GuardSpace == nil || d.GuardSpace.Revoked {
				continue
			}
			meta := d.GuardSpace
			duration := api.GuardSpaceDuration(*d.Answer.OptionID)
			if api.GuardSpaceDurationAllowed(meta.Classes, duration) && meta.WorkspaceID == g.WorkspaceID && meta.WorkspaceGeneration == g.WorkspaceGeneration &&
				slices.Contains(meta.Classes, g.Class) && g.Expires.Equal(time.UnixMilli(d.Answer.AnsweredUnixMS).Add(duration)) {
				g.Created = time.UnixMilli(d.Answer.AnsweredUnixMS).UTC()
				active = append(active, g)
			}
		}
	}
	s.spaceGrants = active
	if len(active) != len(stored) {
		return s.saveGuardGrants(active)
	}
	return nil
}

func (s *Server) saveGuardGrants(grants []storedSpaceGrant) error {
	if err := os.MkdirAll(s.dir, 0700); err != nil {
		return err
	}
	f, err := os.CreateTemp(s.dir, "."+api.GuardGrantsFilename+"-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	defer f.Close()
	if err := json.NewEncoder(f).Encode(storedGuardGrants{Grants: grants, PaneEntered: s.guardPaneEntered}); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(f.Name(), s.guardGrantsPath()); err != nil {
		return err
	}
	s.spaceGrants = grants
	return nil
}

func (s *Server) dropGuardGrants(match func(storedSpaceGrant) bool) (int, error) {
	// The prune runs every second; copy only when something goes.
	if !slices.ContainsFunc(s.spaceGrants, match) {
		return 0, nil
	}
	var kept []storedSpaceGrant
	for _, g := range s.spaceGrants {
		if !match(g) {
			kept = append(kept, g)
		}
	}
	removed := len(s.spaceGrants) - len(kept)
	if removed == 0 {
		return 0, nil
	}
	return removed, s.saveGuardGrants(kept)
}

func (s *Server) pruneGuardGrants() {
	now := time.Now()
	if _, err := s.dropGuardGrants(func(g storedSpaceGrant) bool { return !s.liveSpaceGrant(g, now) }); err != nil {
		fmt.Fprintln(os.Stderr, "ikesu guard grants prune:", err)
	}
}

func (s *Server) workspaceGrants(id, generation string, now, entered time.Time) []api.GuardSpaceGrant {
	latest := map[string]time.Time{}
	for _, g := range s.spaceGrants {
		if g.WorkspaceID == id && g.WorkspaceGeneration == generation && g.Expires.After(now) && !g.Created.Before(entered) && g.Expires.After(latest[g.Class]) {
			latest[g.Class] = g.Expires
		}
	}
	var result []api.GuardSpaceGrant
	for class, expiry := range latest {
		result = append(result, api.GuardSpaceGrant{Class: class, Expires: expiry})
	}
	slices.SortFunc(result, func(a, b api.GuardSpaceGrant) int { return strings.Compare(a.Class, b.Class) })
	return result
}

// guardGrantsForPeer refuses callers in a pane or a job, then does the request.
func (s *Server) guardGrantsForPeer(req *api.Request) api.Response {
	if !s.guardBridgeMatchesPeer(req.PeerPID, req.PeerStart) && s.guardInsidePanePeer(req.PeerPID, req.PeerStart) {
		// The AI must not learn that the person delegated (2026-12-25), and
		// what a revocation removed would tell it too.
		return api.Failure(req.ID, "permission_denied", "guard grants are shown and revoked only outside panes and jobs")
	}
	return s.guardGrantsRequest(req)
}

func (s *Server) guardGrantsRequest(req *api.Request) api.Response {
	var p api.GuardGrantsParams
	if err := req.DecodeParams(&p); err != nil {
		return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
	}
	if p.RevokeAll && p.Workspace != "" || p.Class != "" && (p.Workspace == "" || !api.GuardGrantClass(p.Class)) {
		return api.Failure(req.ID, api.ErrInvalidRequest, "invalid guard grants scope")
	}
	out := api.GuardGrantsResult{Grants: []api.GuardGrantInfo{}}
	if p.Workspace != "" || p.RevokeAll {
		ref := p.Workspace
		if idx := s.findWorkspace(ref); ref != "" && idx >= 0 {
			// s3, w3 and 3 name the same space; grants store the canonical ID.
			ref = fmtWorkspaceID(s.app.State().Workspaces[idx].ID)
		} else if ref != "" {
			for _, ws := range s.app.State().Workspaces {
				if ws.Name != p.Workspace {
					continue
				}
				if ref != p.Workspace {
					return api.Failure(req.ID, api.ErrInvalidRequest, "ambiguous workspace label; use its ID")
				}
				ref = fmtWorkspaceID(ws.ID)
			}
			if ref == p.Workspace {
				return s.wsNotFound(req.ID, ref)
			}
		}
		var err error
		out.Revoked, err = s.dropGuardGrants(func(g storedSpaceGrant) bool {
			return p.RevokeAll || g.WorkspaceID == ref && (p.Class == "" || g.Class == p.Class)
		})
		if err != nil {
			return api.Failure(req.ID, "guard_grants_store", err.Error())
		}
	}
	now := time.Now()
	for _, ws := range s.app.State().Workspaces {
		id := fmtWorkspaceID(ws.ID)
		for _, grant := range s.workspaceGrants(id, ws.Generation, now, time.Time{}) {
			out.Grants = append(out.Grants, api.GuardGrantInfo{GuardSpaceGrant: grant, WorkspaceID: id, WorkspaceLabel: ws.Name})
		}
	}
	return api.Success(req.ID, out)
}

func guardSpaceMetadata(p api.DecisionCreateParams, binding guardExecutionBinding, identity api.GuardIdentityResult) *api.GuardSpaceDecision {
	classes := p.GuardGrantClasses
	if !identity.Match || identity.WorkspaceID == "" || identity.WorkspaceGeneration == "" ||
		binding.Owner <= 1 || binding.ProcessStart == "" || p.MultiSelect || len(classes) == 0 || len(classes) > 16 {
		return nil
	}
	classes = slices.Clone(classes)
	slices.Sort(classes)
	classes = slices.Compact(classes)
	for _, class := range classes {
		if !api.GuardGrantClass(class) {
			return nil
		}
	}
	return &api.GuardSpaceDecision{
		WorkspaceID: identity.WorkspaceID, WorkspaceGeneration: identity.WorkspaceGeneration,
		Classes: classes, Owner: binding.Owner, ProcessStart: binding.ProcessStart,
	}
}

func (s *Server) guardAnswerSpace(d api.Decision, answer api.DecisionAnswer, duration time.Duration) error {
	if d.GuardSpace == nil || d.Origin == nil {
		return &api.Error{Code: api.ErrInvalidRequest, Message: "space grant requires an authenticated guard decision"}
	}
	_, index, _, ok := s.findPane(d.Origin.PaneID)
	if !ok {
		return &api.Error{Code: api.ErrDecisionStale, Message: "guard pane has closed"}
	}
	ws := s.app.State().Workspaces[index]
	meta := d.GuardSpace
	if fmtWorkspaceID(ws.ID) != meta.WorkspaceID || ws.Generation != meta.WorkspaceGeneration {
		return &api.Error{Code: api.ErrDecisionStale, Message: "guard workspace has changed"}
	}
	out := slices.Clone(s.spaceGrants)
	for _, class := range meta.Classes {
		out = append(out, storedSpaceGrant{
			GuardSpaceGrant: api.GuardSpaceGrant{Class: class, Expires: time.UnixMilli(answer.AnsweredUnixMS).Add(duration).UTC()},
			WorkspaceID:     meta.WorkspaceID, WorkspaceGeneration: meta.WorkspaceGeneration, DecisionID: d.DecisionID,
			Created: time.UnixMilli(answer.AnsweredUnixMS).UTC(),
		})
	}
	return s.saveGuardGrants(out)
}

func (s *Server) answerGuardDecision(store *dispatch.Store, before api.Decision, p api.DecisionAnswerParams, now time.Time) (api.Decision, error) {
	if before.Status != "pending" {
		return store.AnswerDecision(p, now)
	}
	if before.ExpiresUnixMS != nil && *before.ExpiresUnixMS <= now.UnixMilli() {
		return api.Decision{}, &api.Error{Code: api.ErrDecisionResolved, Message: "guard decision has expired"}
	}
	answer, err := dispatch.ValidateDecisionAnswer(before, p)
	if err != nil {
		return api.Decision{}, err
	}
	var duration time.Duration
	if answer.OptionID != nil {
		duration = api.GuardSpaceDuration(*answer.OptionID)
	}
	if duration == 0 {
		return store.AnswerDecision(p, now)
	}
	answer.AnsweredUnixMS = now.UnixMilli()
	projected := before
	projected.Status, projected.Answer = "answered", &answer
	if !projected.IsApproval() || len(answer.OptionIDs) > 1 {
		return api.Decision{}, &api.Error{Code: api.ErrInvalidRequest, Message: "space grant requires an approval option"}
	}
	if before.GuardSpace != nil && !api.GuardSpaceDurationAllowed(before.GuardSpace.Classes, duration) {
		return api.Decision{}, &api.Error{Code: api.ErrInvalidRequest, Message: "this command cannot be granted for that long"}
	}
	if err := s.guardAnswerSpace(before, answer, duration); err != nil {
		return api.Decision{}, err
	}
	d, err := store.AnswerDecision(p, now)
	if err != nil {
		// loadGuardGrants also verifies the committed answer before using a grant.
		if _, rollbackErr := s.dropGuardGrants(func(g storedSpaceGrant) bool { return g.DecisionID == before.DecisionID }); rollbackErr != nil {
			s.spaceGrants = slices.DeleteFunc(s.spaceGrants, func(g storedSpaceGrant) bool { return g.DecisionID == before.DecisionID })
			fmt.Fprintln(os.Stderr, "ikesu guard grants rollback:", rollbackErr)
		}
		return api.Decision{}, err
	}
	if record, ok := guard.DecisionAsk(d); ok {
		root := s.guardRoot()
		if n, ok := parsePaneID(d.Origin.PaneID); ok {
			if pane := s.sup.Get(n); pane != nil && pane.GuardRoot() != "" {
				root = pane.GuardRoot()
			}
		}
		if err := guard.AppendAsk(root, record); err != nil {
			fmt.Fprintln(os.Stderr, "ikesu guard grants audit:", err)
		}
	}
	return d, nil
}

func (s *Server) spaceWorkspace(paneID string) *model.Workspace {
	_, ws, _, ok := s.findPane(paneID)
	if !ok {
		return nil
	}
	return s.app.State().Workspaces[ws]
}

// guardPanesMoved records when panes entered their current space. The record
// stays in memory and travels with a live handoff even if saving it fails, so
// a failed save never lets an older grant cover a moved pane.
func (s *Server) guardPanesMoved(panes []int) {
	now := time.Now().UTC()
	for _, pane := range panes {
		generation := s.app.State().PaneGeneration(pane)
		if generation == "" {
			continue
		}
		if s.guardPaneEntered == nil {
			s.guardPaneEntered = map[string]time.Time{}
		}
		s.guardPaneEntered[generation] = now
	}
	if err := s.saveGuardGrants(s.spaceGrants); err != nil {
		fmt.Fprintln(os.Stderr, "ikesu guard pane move:", err)
	}
}
