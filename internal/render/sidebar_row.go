package render

import (
	"strconv"
	"strings"

	"github.com/kazuph/ikesu/internal/model"
)

type sidebarSpaceNumber struct {
	value, width int
}

func (n sidebarSpaceNumber) parts() (padding, digits string) {
	digits = strconv.Itoa(n.value)
	return strings.Repeat(" ", max(0, n.width-len(digits))), digits
}

func (in Input) numberedSpaceWidth(x, w, numberWidth int) int {
	if numberWidth > 1 && in.leftSidebarCrop > 0 {
		// The one-cell strip copies the status glyph from the second cell.
		return min(w, max(2, in.leftSidebarCrop-1)-x)
	}
	return w
}

// Configured rows use the rank in the endpoint's visible order. The default
// card uses the workspace ID, so it needs no rank lookup.
type sidebarSpaceRanks []int

func spaceRanks(in Input) sidebarSpaceRanks {
	rows := in.SidebarConfig.UI.Sidebar.Spaces.Rows
	if len(rows) == 0 {
		return nil
	}
	ranks := make(sidebarSpaceRanks, len(in.State.Workspaces))
	if in.State.WorkspaceDensity == "oneline" {
		rows = rows[:1]
	}
	for line, row := range rows {
		for _, token := range row {
			if token.Token != "workspace" {
				continue
			}
			for rank, wi := range in.State.VisibleWorkspaceOrder() {
				ws := in.State.Workspaces[wi]
				if line == 0 || ws.Worktree == nil || !ws.Worktree.IsLinkedWorktree {
					ranks[wi] = rank + 1
				}
			}
			return ranks
		}
	}
	return ranks
}

func (ranks sidebarSpaceRanks) number(s *model.AppState, row SidebarRow) int {
	if !row.isWorkspaceCard() {
		return 0
	}
	if ranks != nil {
		return ranks[row.Ws]
	}
	return s.Workspaces[row.Ws].ID
}

func drawSidebarRow(f *Frame, s *model.AppState, in Input, r SidebarRow, x, y, w int, scrollbar bool, number sidebarSpaceNumber) {
	if scrollbar && r.Kind != RowSep {
		w--
	}
	drawSidebarRowContent(f, s, in, r, x, y, w, false, number)
}
