package receiver

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

func waitActivity(t *testing.T, dir, what string, ok func([]ActivityEntry) bool) []ActivityEntry {
	t.Helper()
	var entries []ActivityEntry
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		if entries, _ = ReadActivity(dir); ok(entries) {
			return entries
		}
	}
	t.Fatalf("%s: activity = %+v", what, entries)
	return nil
}

func TestSentRequestsAppearFinishAndStayCleared(t *testing.T) {
	dir := t.TempDir() + "/state"
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	now := time.Now().UTC()
	asked := protocol.Request{RequestID: "req_1", Title: "Fixed?", TargetDisplayName: "Bob", Status: protocol.StatusAwaitingApproval, Version: 1, CreatedAt: now, UpdatedAt: now,
		Context: &protocol.RequestContext{Branch: "main"}}
	screen := protocol.Request{RequestID: "req_screen", PromptPreview: protocol.ScreenInvitePrefix + "key", Status: protocol.StatusAwaitingApproval, Version: 1, CreatedAt: now}
	relay := &fakeRelayClient{heartbeat: make(chan struct{}, 1), outbox: []protocol.Request{asked, screen}}
	relay.getRequest = func(string) (*protocol.Request, error) {
		full := asked
		full.Status, full.Version, full.Answer = protocol.StatusCompleted, 4, "Yes"
		return &full, nil
	}
	service, stop := startPersonTest(t, relay, &fakeAdapter{policy: policy}, dir)
	defer stop()
	entries := waitActivity(t, dir, "sent", func(e []ActivityEntry) bool { return len(e) == 1 })
	if got := entries[0]; !got.Sent || got.Recipient != "Bob" || got.Unread || got.FinishedAt != nil || got.Context == nil || got.Context.Branch != "main" {
		t.Fatalf("sent entry = %+v", got)
	}
	// It is still open, so clearing leaves it alone.
	if err := service.RemoveActivityEntries([]string{"req_1"}); err != nil {
		t.Fatal(err)
	}
	relay.mu.Lock()
	relay.outbox[0].Status, relay.outbox[0].Version = protocol.StatusCompleted, 4
	relay.mu.Unlock()
	if err := service.handleEvent(client.Event{Type: "peer_update"}); err != nil {
		t.Fatal(err)
	}
	entries = waitActivity(t, dir, "answer", func(e []ActivityEntry) bool { return len(e) == 1 && e[0].FinishedAt != nil })
	if entries[0].Answer != "Yes" || !entries[0].Unread {
		t.Fatalf("answered entry = %+v", entries[0])
	}
	if err := service.ReadActivityEntries([]string{"req_1"}); err != nil {
		t.Fatal(err)
	}
	if entries, _ = ReadActivity(dir); entries[0].Unread {
		t.Fatal("still unread")
	}
	if err := service.RemoveActivityEntries([]string{"req_1"}); err != nil {
		t.Fatal(err)
	}
	if err := service.syncSent(context.Background()); err != nil {
		t.Fatal(err)
	}
	if entries, _ = ReadActivity(dir); len(entries) != 0 {
		t.Fatalf("a cleared request came back: %+v", entries)
	}
	if kept, _ := readActivityFile(activityPath(dir)); len(kept) != 1 || kept[0].Answer != "" || kept[0].Title != "" {
		t.Fatalf("clearing kept its text: %+v", kept)
	}
}

func TestActivityKeepsUnreadAndOpenEntriesPastItsLimits(t *testing.T) {
	dir := t.TempDir() + "/state"
	if err := privatefs.EnsureDirectory(dir); err != nil {
		t.Fatal(err)
	}
	log := activityLog{path: activityPath(dir)}
	old, finished := time.Now().Add(-2*activityAge), time.Now()
	if err := log.change(func([]ActivityEntry) []ActivityEntry {
		return []ActivityEntry{
			{RequestID: "read", StartedAt: old, FinishedAt: &finished},
			{RequestID: "unread", StartedAt: old, FinishedAt: &finished, Unread: true},
			{RequestID: "open", StartedAt: old},
			{RequestID: "new", StartedAt: finished, FinishedAt: &finished},
		}
	}); err != nil {
		t.Fatal(err)
	}
	// The receiver restarting must not call a teammate's work interrupted.
	if err := log.update("open", false, func(entry *ActivityEntry) { entry.Sent = true }); err != nil {
		t.Fatal(err)
	}
	if err := log.interrupt(); err != nil {
		t.Fatal(err)
	}
	entries, err := readActivityFile(log.path)
	if err != nil || len(entries) != 3 || entries[0].RequestID != "new" || entries[1].RequestID != "unread" || entries[2].FinishedAt != nil {
		t.Fatalf("entries = %+v, error %v", entries, err)
	}
}

func TestStopEndsTheRunAndTellsTheRequester(t *testing.T) {
	dir := t.TempDir() + "/state"
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	payload := personPayload("req_1")
	payload.RequestedAccess = nil
	relay := &fakeRelayClient{heartbeat: make(chan struct{}, 1), submitted: make(chan protocol.ResultPayload, 1), payload: payload}
	service, stop := startPersonTest(t, relay, &fakeAdapter{policy: policy, runGate: make(chan struct{})}, dir)
	defer stop()
	if err := service.Stop("req_1"); err == nil {
		t.Fatal("stopped a request that is not running")
	}
	if err := service.handleEvent(peerRequestEvent(t, executionNotice(payload, protocol.StatusAwaitingApproval))); err != nil {
		t.Fatal(err)
	}
	if err := service.AllowOnce(context.Background(), "req_1"); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		if operation, _ := service.mutations.Get("req_1"); operation.Phase == mutationRuntimeStarted {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("agent did not start")
		}
	}
	if err := service.Stop("req_1"); err != nil {
		t.Fatal(err)
	}
	if result := awaitResult(t, relay); result.State != protocol.StatusFailed || result.Error != errStopped.Error() {
		t.Fatalf("result = %+v", result)
	}
	waitForMutationRemoval(t, service, "req_1")
}

func TestStepsShowWhileTheAgentWorksAndStayOnlyWithoutAnAnswer(t *testing.T) {
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	events := []relayruntime.Event{{Type: relayruntime.EventStarting, Summary: "Starting"}}
	for range maxActivitySteps {
		events = append(events, relayruntime.Event{Type: relayruntime.EventToolStarted, Detail: "Read a.go"})
	}
	events = append(events,
		relayruntime.Event{Type: relayruntime.EventProgress, Detail: "Now the tests.\nThey are slow."},
		relayruntime.Event{Type: relayruntime.EventToolStarted, Detail: "Run TOKEN=private-value go test"})
	for name, finish := range map[string]func(*Service, chan struct{}) error{
		"stopped":  func(service *Service, _ chan struct{}) error { return service.Stop("req_1") },
		"answered": func(_ *Service, gate chan struct{}) error { close(gate); return nil },
	} {
		t.Run(name, func(t *testing.T) {
			dir, gate := t.TempDir()+"/state", make(chan struct{})
			payload := personPayload("req_1")
			payload.RequestedAccess = nil
			relay := &fakeRelayClient{heartbeat: make(chan struct{}, 1), submitted: make(chan protocol.ResultPayload, 1), payload: payload}
			adapter := &fakeAdapter{policy: policy, runGate: gate, events: events, eventsSent: make(chan struct{}), result: relayruntime.RunResult{FinalText: "Done"}}
			service, stop := startPersonTest(t, relay, adapter, dir)
			defer stop()
			if err := service.handleEvent(peerRequestEvent(t, executionNotice(payload, protocol.StatusAwaitingApproval))); err != nil {
				t.Fatal(err)
			}
			if err := service.AllowOnce(context.Background(), "req_1"); err != nil {
				t.Fatal(err)
			}
			steps := func() []ActivityStep {
				entries, err := ReadActivity(dir)
				if err != nil {
					t.Fatal(err)
				}
				if len(entries) == 0 {
					return nil
				}
				return entries[0].Steps
			}
			check := func(when string) {
				t.Helper()
				got := steps()
				if len(got) != maxActivitySteps || got[len(got)-2].Text != "Now the tests. They are slow." || !got[len(got)-2].Said {
					t.Fatalf("%s: %d steps: %+v", when, len(got), got)
				}
				if last := got[len(got)-1]; last.Said || last.At.IsZero() || !strings.Contains(last.Text, "go test") || strings.Contains(last.Text, "private-value") {
					t.Fatalf("%s: last step = %+v", when, last)
				}
			}
			select {
			case <-adapter.eventsSent:
			case <-time.After(10 * time.Second):
				t.Fatal("the agent did not start")
			}
			check("working")
			if err := finish(service, gate); err != nil {
				t.Fatal(err)
			}
			result := awaitResult(t, relay)
			waitForMutationRemoval(t, service, "req_1")
			if name == "stopped" {
				check("stopped")
			} else if left := steps(); len(left) != 0 {
				t.Fatalf("steps stay beside the answer: %+v", left)
			}
			if sent, _ := json.Marshal(result); strings.Contains(string(sent), "go test") || strings.Contains(string(sent), "Now the tests") {
				t.Fatalf("a step was sent to the relay: %s", sent)
			}
		})
	}
}

// startStopTest allows req_1 with a relay whose first "running" call fails and
// calls during, as when the network drops.
func startStopTest(t *testing.T, adapter *fakeAdapter, during func(*Service)) (*Service, *fakeRelayClient, func()) {
	t.Helper()
	payload := personPayload("req_1")
	payload.RequestedAccess = nil
	relay := &fakeRelayClient{heartbeat: make(chan struct{}, 1), submitted: make(chan protocol.ResultPayload, 1), payload: payload}
	service, stop := startPersonTest(t, relay, adapter, t.TempDir()+"/state")
	failed := make(chan struct{})
	var once sync.Once
	relay.markRunning = func(id, _ string) (*protocol.MutationResponse, error) {
		err := error(nil)
		once.Do(func() {
			during(service)
			err = errors.New("network down")
			close(failed)
		})
		return &protocol.MutationResponse{RequestID: id, Status: protocol.StatusRunning}, err
	}
	if err := service.handleEvent(peerRequestEvent(t, executionNotice(payload, protocol.StatusAwaitingApproval))); err != nil {
		t.Fatal(err)
	}
	if err := service.AllowOnce(context.Background(), "req_1"); err != nil {
		t.Fatal(err)
	}
	<-failed
	for deadline := time.Now().Add(5 * time.Second); service.hasActiveRequest("req_1"); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the first try did not end")
		}
	}
	relay.mu.Lock()
	relay.inbox.Requests = []protocol.RequestNotice{executionNotice(payload, protocol.StatusAccepted)}
	relay.mu.Unlock()
	return service, relay, stop
}

func TestStopBeforeTheAgentStartsIsKeptForTheRetry(t *testing.T) {
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	var ran atomic.Int32
	service, relay, stop := startStopTest(t, &fakeAdapter{policy: policy, onRun: func() { ran.Add(1) }}, func(service *Service) {
		if err := service.Stop("req_1"); err != nil {
			t.Errorf("stop: %v", err)
		}
	})
	defer stop()
	if err := service.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	if result := awaitResult(t, relay); result.State != protocol.StatusFailed || result.Error != errStopped.Error() {
		t.Fatalf("result = %+v", result)
	}
	waitForMutationRemoval(t, service, "req_1")
	if ran.Load() != 0 {
		t.Fatal("the agent ran after it was stopped")
	}
}

func TestStopAsTheAgentFinishesKeepsItsAnswer(t *testing.T) {
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	service, relay, stop := startStopTest(t, &fakeAdapter{policy: policy}, func(*Service) {})
	defer stop()
	// The person's stop is saved after the agent's last word, before its result.
	if _, err := service.mutations.Update("req_1", func(run *mutationRecord) error {
		run.Phase, run.Stopped = mutationRuntimeStarted, true
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	run, _ := service.mutations.Get("req_1")
	result := protocol.ResultPayload{ExecutionClaimID: run.ExecutionClaimID, State: protocol.StatusCompleted, Answer: "Yes"}
	if err := service.prepareAndSubmitResult(context.Background(), run, result); !errors.Is(err, errStopped) {
		t.Fatalf("a stopped run's answer was accepted: %v", err)
	}
	service.submitFailure(context.Background(), "req_1", run.ExecutionClaimID, errStopped)
	if sent := awaitResult(t, relay); sent.State != protocol.StatusFailed || sent.Answer != "" {
		t.Fatalf("result = %+v", sent)
	}
	if err := service.Stop("req_1"); !errors.Is(err, errNotRunning) {
		t.Fatalf("stopped a finished run: %v", err)
	}
}

func TestASentRequestTheRelayForgotIsClosed(t *testing.T) {
	dir := t.TempDir() + "/state"
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	created := time.Now().Add(-8 * 24 * time.Hour)
	relay := &fakeRelayClient{heartbeat: make(chan struct{}, 1)}
	for id, status := range map[string]protocol.RequestStatus{"waiting": protocol.StatusAwaitingApproval, "working": protocol.StatusRunning, "old": protocol.StatusRunning, "unknown": protocol.StatusRunning} {
		relay.outbox = append(relay.outbox, protocol.Request{RequestID: id, Status: status, Version: 1, CreatedAt: created})
	}
	relay.getRequest = func(id string) (*protocol.Request, error) {
		switch id {
		case "old": // Past the newest hundred, but still kept.
			return &protocol.Request{RequestID: id, Status: protocol.StatusCompleted, Version: 2, Answer: "Yes", CreatedAt: created, UpdatedAt: created}, nil
		case "unknown":
			return nil, errors.New("network down")
		}
		return nil, &client.Error{StatusCode: 404}
	}
	service, stop := startPersonTest(t, relay, &fakeAdapter{policy: policy}, dir)
	defer stop()
	waitActivity(t, dir, "sent", func(e []ActivityEntry) bool { return len(e) == 4 })
	relay.mu.Lock()
	relay.outbox = nil
	relay.mu.Unlock()
	if err := service.syncSent(context.Background()); err == nil {
		t.Fatal("a failed read was not reported")
	}
	entries, _ := ReadActivity(dir)
	got := map[string]ActivityEntry{}
	for _, entry := range entries {
		got[entry.RequestID] = entry
	}
	if got["waiting"].Status != protocol.StatusExpired || got["working"].Status != protocol.StatusFailed || got["working"].Error == "" || got["old"].Answer != "Yes" {
		t.Fatalf("entries = %+v", entries)
	}
	if got["unknown"].FinishedAt != nil {
		t.Fatal("a failed read closed a request that may still be running")
	}
	if err := service.RemoveActivityEntries([]string{"waiting", "working"}); err != nil {
		t.Fatal(err)
	}
	if entries, _ = ReadActivity(dir); len(entries) != 2 {
		t.Fatalf("they cannot be cleared: %+v", entries)
	}
}

func TestDeclinedAndMissedRequestsStayInActivity(t *testing.T) {
	dir := t.TempDir() + "/state"
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	relay := &fakeRelayClient{heartbeat: make(chan struct{}, 1)}
	relay.decide = func(id string, _ protocol.DecisionPayload) (*protocol.MutationResponse, error) {
		return &protocol.MutationResponse{RequestID: id, Status: protocol.StatusRejected}, nil
	}
	service, stop := startPersonTest(t, relay, &fakeAdapter{policy: policy}, dir)
	defer stop()
	for _, id := range []string{"req_declined", "req_missed", "req_screen"} {
		notice := executionNotice(personPayload(id), protocol.StatusAwaitingApproval)
		notice.ExpiresAt = time.Now().Add(-time.Minute)
		if id == "req_screen" {
			notice.PromptPreview = protocol.ScreenInvitePrefix + "key"
		}
		if err := service.handleEvent(peerRequestEvent(t, notice)); err != nil {
			t.Fatal(err)
		}
	}
	if err := service.Deny(context.Background(), "req_declined"); err != nil {
		t.Fatal(err)
	}
	if err := service.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	entries, err := ReadActivity(dir)
	got := map[string]protocol.RequestStatus{}
	for _, entry := range entries {
		got[entry.RequestID] = entry.Status
	}
	if err != nil || len(got) != 2 || got["req_declined"] != protocol.StatusRejected || got["req_missed"] != protocol.StatusExpired {
		t.Fatalf("activity = %+v, error %v", entries, err)
	}
}
