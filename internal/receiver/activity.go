package receiver

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

const (
	maxActivityEntries = 200
	maxActivityAnswer  = 16 << 10
	maxActivitySteps   = 30
	activityAge        = 30 * 24 * time.Hour
)

// ActivityEntry tells this Mac's person what a teammate asked for and what was
// answered, or what they asked a teammate. It is private local state and is
// never sent to the relay.
type ActivityEntry struct {
	RequestID        string                   `json:"request_id"`
	Requester        string                   `json:"requester"`
	Title            string                   `json:"title"`
	Status           protocol.RequestStatus   `json:"status"`
	Approval         ApprovalLevel            `json:"approval,omitempty"`
	AnsweredByPerson bool                     `json:"answered_by_person,omitempty"`
	Runtime          string                   `json:"runtime,omitempty"`
	SessionID        string                   `json:"session_id,omitempty"`
	WorkDir          string                   `json:"work_dir,omitempty"`
	Policy           string                   `json:"policy,omitempty"`
	Answer           string                   `json:"answer,omitempty"`
	Error            string                   `json:"error,omitempty"`
	Context          *protocol.RequestContext `json:"context,omitempty"`
	StartedAt        time.Time                `json:"started_at"`
	FinishedAt       *time.Time               `json:"finished_at,omitempty"`
	// Steps are the latest things the agent did. They stay when it did not
	// finish, because there is no answer that says how far it came.
	Steps []ActivityStep `json:"steps,omitempty"`

	// The rest is for a request this device sent.
	Sent           bool   `json:"sent,omitempty"`
	Recipient      string `json:"recipient,omitempty"`
	RequiresPerson bool   `json:"requires_person,omitempty"`
	Unread         bool   `json:"unread,omitempty"`
	Version        int64  `json:"version,omitempty"` // The relay's.
	// Removed marks what the person cleared while the relay still lists it, so
	// that the next read of the outbox does not bring it back.
	Removed bool `json:"removed,omitempty"`
}

// ActivityStep is something the agent said, or a tool it used.
type ActivityStep struct {
	At   time.Time `json:"at"`
	Text string    `json:"text"`
	Said bool      `json:"said,omitempty"`
}

func (e *ActivityEntry) addStep(step ActivityStep) {
	e.Steps = append(e.Steps, step)
	if extra := len(e.Steps) - maxActivitySteps; extra > 0 {
		e.Steps = e.Steps[extra:]
	}
}

type activityLog struct {
	mu   sync.Mutex
	path string
}

func activityPath(stateDir string) string { return filepath.Join(stateDir, "activity.json") }

// ReadActivity returns the newest entry first.
func ReadActivity(stateDir string) ([]ActivityEntry, error) {
	entries, err := readActivityFile(activityPath(stateDir))
	return slices.DeleteFunc(entries, func(entry ActivityEntry) bool { return entry.Removed }), err
}

// readChangingFile reads while the receiver may write. A file replaced meanwhile
// is refused, so read the new one, with the same checks.
func readChangingFile(path string) ([]byte, error) {
	data, err := privatefs.ReadFile(path)
	for try := 0; try < 5 && err != nil && !errors.Is(err, os.ErrNotExist); try++ {
		time.Sleep(5 * time.Millisecond)
		data, err = privatefs.ReadFile(path)
	}
	return data, err
}

func readActivityFile(path string) ([]ActivityEntry, error) {
	entries := []ActivityEntry{}
	data, err := readChangingFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return entries, nil
	}
	if err != nil {
		return nil, err
	}
	return entries, json.Unmarshal(data, &entries)
}

// change rewrites the log. It keeps the newest entries, but never drops one
// that is still open or holds an answer the person has not read.
func (l *activityLog) change(edit func([]ActivityEntry) []ActivityEntry) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	entries, err := readActivityFile(l.path)
	if err != nil {
		return err
	}
	entries = edit(entries)
	slices.SortStableFunc(entries, func(a, b ActivityEntry) int { return b.StartedAt.Compare(a.StartedAt) })
	shown := 0
	entries = slices.DeleteFunc(entries, func(entry ActivityEntry) bool {
		if !entry.Removed {
			shown++
		}
		if entry.FinishedAt == nil || entry.Unread {
			return false
		}
		return time.Since(entry.StartedAt) > activityAge || (!entry.Removed && shown > maxActivityEntries)
	})
	data, err := json.Marshal(entries)
	if err != nil {
		return err
	}
	return privatefs.AtomicWriteFile(l.path, data, 0o600)
}

// interrupt closes runs left open by a receiver that stopped. One whose result
// was already prepared is corrected when that result is submitted again. What
// this device sent goes on without it.
func (l *activityLog) interrupt() error {
	return l.change(func(entries []ActivityEntry) []ActivityEntry {
		for i := range entries {
			if entry := &entries[i]; entry.FinishedAt == nil && !entry.Sent {
				entry.finish(protocol.StatusFailed)
				entry.Error = "The connection stopped before this finished."
			}
		}
		return entries
	})
}

// read marks answers the person has seen.
func (l *activityLog) read(ids []string) error {
	return l.change(func(entries []ActivityEntry) []ActivityEntry {
		for i := range entries {
			if slices.Contains(ids, entries[i].RequestID) {
				entries[i].Unread = false
			}
		}
		return entries
	})
}

// remove forgets finished entries. Open ones stay: they are still happening.
func (l *activityLog) remove(ids []string) error {
	return l.change(func(entries []ActivityEntry) []ActivityEntry {
		kept := entries[:0]
		for _, entry := range entries {
			if entry.FinishedAt != nil && slices.Contains(ids, entry.RequestID) {
				if !entry.Sent {
					continue
				}
				entry = ActivityEntry{RequestID: entry.RequestID, StartedAt: entry.StartedAt, FinishedAt: entry.FinishedAt, Version: entry.Version, Sent: true, Removed: true}
			}
			kept = append(kept, entry)
		}
		return kept
	})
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
	return l.change(func(entries []ActivityEntry) []ActivityEntry {
		index := slices.IndexFunc(entries, func(entry ActivityEntry) bool { return entry.RequestID == requestID })
		if index < 0 {
			if !add {
				return entries
			}
			entries = append([]ActivityEntry{{RequestID: requestID, StartedAt: time.Now().UTC()}}, entries...)
			index = 0
		}
		edit(&entries[index])
		if answer := []rune(entries[index].Answer); len(answer) > maxActivityAnswer {
			entries[index].Answer = string(answer[:maxActivityAnswer]) + "…"
		}
		return entries
	})
}
