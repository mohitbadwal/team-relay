package receiver

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

func TestPendingStorePersistsPrivately(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state", "pending.json")
	store, err := NewPendingStore(path)
	if err != nil {
		t.Fatal(err)
	}
	notice := protocol.RequestNotice{
		RequestID: "req_private",
		Status:    protocol.StatusAwaitingApproval,
		CreatedAt: time.Now().UTC(),
	}
	if err := store.Upsert(notice); err != nil {
		t.Fatal(err)
	}
	if err := privatefs.ValidateRegularFile(path); err != nil {
		t.Fatalf("pending store is not private: %v", err)
	}
	if err := privatefs.ValidateDirectory(filepath.Dir(path)); err != nil {
		t.Fatalf("pending store directory is not private: %v", err)
	}
	reloaded, err := NewPendingStore(path)
	if err != nil {
		t.Fatal(err)
	}
	record, ok := reloaded.Get(notice.RequestID)
	if !ok || record.Notice.RequestID != notice.RequestID {
		t.Fatalf("reloaded record = %#v, present = %v", record, ok)
	}
}

func TestPendingStoreWritesOnlyChanges(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state", "pending_requests.json")
	store, err := NewPendingStore(path)
	if err != nil {
		t.Fatal(err)
	}
	notices := []protocol.RequestNotice{{RequestID: "req_a", Status: protocol.StatusAwaitingApproval, ExpiresAt: time.Now().Add(time.Hour).UTC()}}
	replace := func() os.FileInfo {
		t.Helper()
		if err := store.Replace(notices); err != nil {
			t.Fatal(err)
		}
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		return info
	}
	first := replace()
	if !os.SameFile(first, replace()) {
		t.Fatal("the file was written although nothing changed")
	}
	notices[0].Title = "changed"
	changed := replace()
	if os.SameFile(first, changed) {
		t.Fatal("a change was not written")
	}
	notices = nil
	if os.SameFile(changed, replace()) {
		t.Fatal("a request that is gone was not written")
	}
	if waiting, err := ReadPending(filepath.Dir(path)); err != nil || len(waiting) != 0 {
		t.Fatalf("waiting = %+v, %v", waiting, err)
	}
}
