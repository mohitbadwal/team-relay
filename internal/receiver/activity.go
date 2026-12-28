package receiver

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

const (
	maxActivityEntries = 50
	maxActivityAnswer  = 16 << 10
)

// ActivityEntry tells this Mac's person what a teammate asked for and what was
// answered. It is private recipient-local state and is never sent to the relay.
type ActivityEntry struct {
	RequestID        string                 `json:"request_id"`
	Requester        string                 `json:"requester"`
	Title            string                 `json:"title"`
	Status           protocol.RequestStatus `json:"status"`
	Approval         ApprovalLevel          `json:"approval,omitempty"`
	AnsweredByPerson bool                   `json:"answered_by_person,omitempty"`
	Runtime          string                 `json:"runtime,omitempty"`
	SessionID        string                 `json:"session_id,omitempty"`
	WorkDir          string                 `json:"work_dir,omitempty"`
	Policy           string                 `json:"policy,omitempty"`
	Answer           string                 `json:"answer,omitempty"`
	Error            string                 `json:"error,omitempty"`
	StartedAt        time.Time              `json:"started_at"`
	FinishedAt       *time.Time             `json:"finished_at,omitempty"`
}

type activityLog struct {
	mu   sync.Mutex
	path string
}

func activityPath(stateDir string) string { return filepath.Join(stateDir, "activity.json") }

// ReadActivity returns the newest entry first.
func ReadActivity(stateDir string) ([]ActivityEntry, error) {
	entries := []ActivityEntry{}
	data, err := privatefs.ReadFile(activityPath(stateDir))
	if errors.Is(err, os.ErrNotExist) {
		return entries, nil
	}
	if err != nil {
		return nil, err
	}
	return entries, json.Unmarshal(data, &entries)
}

// interrupt closes runs left open by a receiver that stopped. One whose result
// was already prepared is corrected when that result is submitted again.
func (l *activityLog) interrupt() error {
	entries, err := ReadActivity(filepath.Dir(l.path))
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if entry.FinishedAt == nil {
			if err := l.update(entry.RequestID, false, func(entry *ActivityEntry) {
				entry.finish(protocol.StatusFailed)
				entry.Error = "The connection stopped before this finished."
			}); err != nil {
				return err
			}
		}
	}
	return nil
}

// finish keeps the first finish time: a retry is not a later finish.
func (e *ActivityEntry) finish(status protocol.RequestStatus) {
	if e.FinishedAt == nil {
		now := time.Now().UTC()
		e.FinishedAt = &now
	}
	e.Status = status
}

// update edits the entry for requestID. A new one is added only on request.
func (l *activityLog) update(requestID string, add bool, edit func(*ActivityEntry)) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	entries, err := ReadActivity(filepath.Dir(l.path))
	if err != nil {
		return err
	}
	index := -1
	for i := range entries {
		if entries[i].RequestID == requestID {
			index = i
		}
	}
	if index < 0 && !add {
		return nil
	}
	if index < 0 {
		entries = append([]ActivityEntry{{RequestID: requestID, StartedAt: time.Now().UTC()}}, entries...)
		index = 0
	}
	edit(&entries[index])
	if answer := []rune(entries[index].Answer); len(answer) > maxActivityAnswer {
		entries[index].Answer = string(answer[:maxActivityAnswer]) + "…"
	}
	if len(entries) > maxActivityEntries {
		entries = entries[:maxActivityEntries]
	}
	data, err := json.Marshal(entries)
	if err != nil {
		return err
	}
	return privatefs.AtomicWriteFile(l.path, data, 0o600)
}
