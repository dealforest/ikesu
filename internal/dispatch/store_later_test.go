package dispatch

import (
	"errors"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	sqlite3 "github.com/ncruces/go-sqlite3"
)

func accept(*Store) error { return nil }

// quickReopen makes the waits of EnsureOpen short enough to test.
func quickReopen(t *testing.T, pause time.Duration) {
	t.Helper()
	oldOpen, oldReopen, oldPause := openWait, reopenWait, reopenPause
	openWait, reopenWait, reopenPause = 50*time.Millisecond, 20*time.Millisecond, pause
	t.Cleanup(func() { openWait, reopenWait, reopenPause = oldOpen, oldReopen, oldPause })
}

// The lock that made the first attempt fail is released: the next use works.
func TestStoreOpensOnTheNextUseAfterALock(t *testing.T) {
	quickReopen(t, 0)
	path := filepath.Join(t.TempDir(), "ikesu.db")
	other, err := sqlite3.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	if err := other.Exec("CREATE TABLE other(x); BEGIN EXCLUSIVE"); err != nil {
		t.Fatal(err)
	}
	s := Later(path, accept)
	defer s.Close()
	for range 2 {
		if err := s.EnsureOpen(); !errors.Is(err, sqlite3.BUSY) || s.Opened() {
			t.Fatalf("opened a locked database: %v", err)
		}
		if _, err := s.MaxJobSeq(); err == nil {
			t.Fatal("a store that is not open answers")
		}
	}
	if err := other.Exec("ROLLBACK"); err != nil {
		t.Fatal(err)
	}
	if err := s.EnsureOpen(); err != nil || !s.Opened() {
		t.Fatalf("still closed: %v", err)
	}
	if err := s.InsertCommand("j0001", "label", "true", "/", "p1", "p1", "none", ""); err != nil {
		t.Fatal(err)
	}
}

// Many uses at once open it once, and all of them get it.
func TestStoreIsOpenedByOneOfManyCallers(t *testing.T) {
	quickReopen(t, 0)
	path := filepath.Join(t.TempDir(), "ikesu.db")
	if err := os.Mkdir(path, 0o755); err != nil { // cannot be opened as a file
		t.Fatal(err)
	}
	s := Later(path, accept)
	defer s.Close()
	if err := s.EnsureOpen(); err == nil {
		t.Fatal("opened a folder")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	conns := make([]*sqlite3.Conn, 50)
	for i := range conns {
		wg.Go(func() {
			if err := s.EnsureOpen(); err != nil {
				t.Error(err)
			}
			s.mu.Lock()
			conns[i] = s.db
			s.mu.Unlock()
		})
	}
	wg.Wait()
	for _, conn := range conns {
		if conn == nil || conn != conns[0] {
			t.Fatal("opened more than once")
		}
	}
}

// While it does not open, a use costs nothing: the app loop asks often.
func TestStoreDoesNotRetryAtOnceNorAfterClose(t *testing.T) {
	quickReopen(t, time.Hour)
	path := filepath.Join(t.TempDir(), "ikesu.db")
	if err := os.Mkdir(path, 0o755); err != nil {
		t.Fatal(err)
	}
	s := Later(path, accept)
	first := s.EnsureOpen()
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := s.EnsureOpen(); first == nil || !errors.Is(err, first) {
		t.Fatalf("got %v, then %v", first, err)
	}
	s.mu.Lock()
	s.failedAt = time.Now().Add(-2 * time.Hour)
	s.mu.Unlock()
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	if err := s.EnsureOpen(); !errors.Is(err, errStoreClosed) {
		t.Fatalf("a closed store opens again: %v", err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("the database is created after the server closed it")
	}
}

// A check that refuses only for a moment is asked again by the very next use.
func TestStoreAsksAgainAtOnceAfterNotYet(t *testing.T) {
	quickReopen(t, time.Hour)
	asked := 0
	s := Later(filepath.Join(t.TempDir(), "ikesu.db"), func(*Store) error {
		if asked++; asked == 1 {
			return ErrNotYet
		}
		return nil
	})
	defer s.Close()
	if err := s.EnsureOpen(); !errors.Is(err, ErrNotYet) || s.Opened() {
		t.Fatalf("opened too early: %v", err)
	}
	if err := s.EnsureOpen(); err != nil || asked != 2 {
		t.Fatalf("asked %d times: %v", asked, err)
	}
}

// Such a recipient is not a pane, and does not keep the others from being listed.
func TestNumbersThatNoPaneCanHaveAreNotReserved(t *testing.T) {
	s, err := Open(filepath.Join(t.TempDir(), "ikesu.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	for _, id := range []int{2, 1 << 40, 1<<63 - 1} {
		if err := s.PutPaneSession(PaneSession{Session: "test", PaneID: id, SessionID: "x"}); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.InsertCommand("j0001", "label", "true", "/", "p9223372036854775808", "p1", "none", ""); err != nil {
		t.Fatal(err)
	}
	used, err := s.ReservedPaneIDs("test")
	if err != nil || len(used) != 1 || !used[2] {
		t.Fatalf("reserved %v, %v", used, err)
	}
}
