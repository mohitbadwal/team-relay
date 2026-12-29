package receiver

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/mohitbadwal/team-relay/internal/protocol"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

// sentLoop copies what this device asked, and its answers, into local activity.
// The relay's events make it prompt; the timer covers an event that was lost.
func (s *Service) sentLoop(ctx context.Context) {
	ticker := time.NewTicker(s.interval)
	defer ticker.Stop()
	warned := ""
	for {
		message := ""
		if err := s.syncSent(ctx); err != nil && ctx.Err() == nil {
			message = relayruntime.SafeSummary(err.Error())
			if relayResourceNotFound(err) {
				message = "this relay is too old to list what you asked; update it"
			}
		}
		if message != "" && message != warned {
			s.logger.Warn("read sent requests failed", "error", message)
		}
		warned = message
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		case <-s.sentChanged:
		}
	}
}

func (s *Service) syncSent(ctx context.Context) error {
	outbox, err := s.client.Outbox(ctx)
	if err != nil {
		return err
	}
	entries, err := readActivityFile(s.activity.path)
	if err != nil {
		return err
	}
	known := make(map[string]int64, len(entries))
	for _, entry := range entries {
		known[entry.RequestID] = entry.Version
	}
	var failures []error
	for _, request := range outbox.Requests {
		// A screen-share invitation carries a key and is not a question.
		if strings.HasPrefix(request.PromptPreview, protocol.ScreenInvitePrefix) {
			continue
		}
		if version, ok := known[request.RequestID]; ok && version >= request.Version {
			continue
		}
		if request.Status == protocol.StatusCompleted {
			full, err := s.client.GetRequest(ctx, request.RequestID)
			if err != nil {
				failures = append(failures, err)
				continue
			}
			request = *full
		}
		s.recordActivity(request.RequestID, true, func(entry *ActivityEntry) { entry.sent(request) })
	}
	return errors.Join(failures...)
}

func (e *ActivityEntry) sent(request protocol.Request) {
	if e.Removed {
		return
	}
	e.Sent, e.Recipient, e.Title, e.Context = true, request.TargetDisplayName, request.Title, request.Context
	e.RequiresPerson, e.AnsweredByPerson = request.RequiresPerson, request.AnsweredByPerson
	e.Status, e.Version, e.StartedAt = request.Status, request.Version, request.CreatedAt
	e.Answer, e.Error = request.Answer, request.Error
	if request.Status.Terminal() {
		finished := request.UpdatedAt
		e.FinishedAt = &finished
		e.Unread = request.Status != protocol.StatusCancelled // Cancelled here, so not news.
	}
}

// ReadActivityEntries marks answers as read by the person at this Mac.
func (s *Service) ReadActivityEntries(ids []string) error { return s.activity.read(ids) }

// RemoveActivityEntries clears finished entries from this Mac only.
func (s *Service) RemoveActivityEntries(ids []string) error { return s.activity.remove(ids) }

var errStopped = errors.New("Stopped before it finished.")

// Stop ends a run this person allowed and tells the requester. What the runtime
// already did is not undone.
func (s *Service) Stop(requestID string) error {
	s.runMu.Lock()
	defer s.runMu.Unlock()
	cancel := s.active[requestID]
	if cancel == nil {
		return errors.New("this request is not running")
	}
	s.stopped[requestID] = struct{}{}
	cancel()
	return nil
}

func (s *Service) wasStopped(requestID string) bool {
	s.runMu.RLock()
	defer s.runMu.RUnlock()
	_, ok := s.stopped[requestID]
	return ok
}
