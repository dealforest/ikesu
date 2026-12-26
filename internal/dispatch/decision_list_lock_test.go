package dispatch

import (
	"errors"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

// The app loop takes the store's lock to start a job. A list of every decision
// takes seconds, so it is read in batches and decoded with the lock free.
func TestDecisionListIsDecodedUnlocked(t *testing.T) {
	const count = 2*decisionBatch + 1
	for _, status := range []string{"", "pending"} {
		t.Run("status "+status, func(t *testing.T) {
			s, err := Open(filepath.Join(t.TempDir(), "ledger.db"))
			if err != nil {
				t.Fatal(err)
			}
			defer s.Close()
			var want []string
			for n := range count {
				d, err := s.CreateDecision(decisionParams(), time.UnixMilli(int64(n)))
				if err != nil {
					t.Fatal(err)
				}
				want = append(want, d.DecisionID)
			}
			first, last := want[0], want[count-1]
			decoded := 0
			decodeDecision = func(row decisionRow) (api.Decision, error) {
				if !s.mu.TryLock() {
					return api.Decision{}, errors.New("a decision is decoded with the store locked")
				}
				s.mu.Unlock()
				if decoded++; decoded == 1 { // the first batch is read already, the last one is not
					for _, id := range []string{first, last} {
						if _, err := s.resolveDecision(id, "cancelled", nil, time.Now()); err != nil {
							return api.Decision{}, err
						}
					}
				}
				return row.decode()
			}
			defer func() { decodeDecision = decisionRow.decode }()
			list, err := s.Decisions(status)
			if err != nil {
				t.Fatal(err)
			}
			if status != "" { // it is not pending any more
				want = want[:count-1]
			}
			var got []string
			for _, d := range list {
				got = append(got, d.DecisionID)
				if wantStatus := map[bool]string{false: "pending", true: "cancelled"}[d.DecisionID == last]; d.Status != wantStatus {
					t.Errorf("%s is %s, want %s", d.DecisionID, d.Status, wantStatus)
				}
			}
			if decoded != len(want) {
				t.Errorf("looked at the lock for %d of %d decisions", decoded, len(want))
			}
			if !slices.Equal(got, want) {
				t.Fatalf("listed %d decisions, want %d in the order they were made", len(got), len(want))
			}
		})
	}
}
