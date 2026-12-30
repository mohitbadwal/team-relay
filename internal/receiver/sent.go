package receiver

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/mohitbadwal/team-relay/internal/client"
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
	listed := make(map[string]struct{}, len(outbox.Requests))
	for _, request := range outbox.Requests {
		listed[request.RequestID] = struct{}{}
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
	for _, entry := range entries {
		if _, ok := listed[entry.RequestID]; ok || !entry.Sent || entry.FinishedAt != nil {
			continue
		}
		// The relay lists only the newest requests, and forgets one after a week.
		request, err := s.client.GetRequest(ctx, entry.RequestID)
		if err != nil && !relayForgot(err) {
			failures = append(failures, err)
			continue
		}
		s.recordActivity(entry.RequestID, false, func(entry *ActivityEntry) {
			if err == nil {
				entry.sent(*request)
				return
			}
			if entry.Status == protocol.StatusAwaitingApproval {
				entry.finish(protocol.StatusExpired)
			} else {
				entry.finish(protocol.StatusFailed)
				entry.Error = "The relay no longer has this request."
			}
			entry.Unread = true
		})
	}
	return errors.Join(failures...)
}

// relayForgot reports that this device can no longer read a request: the relay
// dropped it, or this device has enrolled again as somebody else.
func relayForgot(err error) bool {
	var relayErr *client.Error
	return errors.As(err, &relayErr) && (relayErr.StatusCode == http.StatusNotFound || relayErr.StatusCode == http.StatusForbidden)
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

var errNotRunning = errors.New("this request is not running")

// Stop ends a run this person allowed and tells the requester. What the runtime
// already did is not undone.
func (s *Service) Stop(requestID string) error {
	s.runMu.RLock()
	cancel := s.active[requestID]
	s.runMu.RUnlock()
	if _, ok := s.mutations.Get(requestID); !ok {
		return errNotRunning
	}
	run, err := s.mutations.Update(requestID, func(run *mutationRecord) error {
		switch {
		case run.Reply != "":
			return errNotRunning
		case run.Phase == mutationClaimPrepared, run.Phase == mutationRuntimeStarted && cancel != nil:
			run.Stopped = true
			return nil
		}
		return errNotRunning
	})
	if err != nil {
		if cancel != nil && !errors.Is(err, errNotRunning) {
			cancel() // It could not be saved, but the work must still end.
		}
		return err
	}
	// Before the runtime starts there is nothing to end but the wait for room, and
	// the relay must still hear that the run began before it accepts that it was
	// stopped.
	if run.Phase == mutationRuntimeStarted {
		cancel()
		return nil
	}
	s.runMu.RLock()
	defer s.runMu.RUnlock()
	if stopWaiting := s.waiting[requestID]; stopWaiting != nil {
		stopWaiting()
	}
	return nil
}

func (s *Service) wasStopped(requestID string) bool {
	run, _ := s.mutations.Get(requestID)
	return run.Stopped
}
