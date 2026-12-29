package receiver

import (
	"context"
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
