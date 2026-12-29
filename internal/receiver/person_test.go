package receiver

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/protocol"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

type attachingAdapter struct{ *fakeAdapter }

func (a attachingAdapter) AttachSession(id string) (relayruntime.SessionRef, error) {
	if id == "missing" {
		return relayruntime.SessionRef{}, errors.New("no such session")
	}
	return relayruntime.SessionRef{RuntimeID: "fake", OpaqueID: id, Fork: true}, nil
}

// startPersonTest runs a receiver over stateDir until the returned stop is called.
func startPersonTest(t *testing.T, relay *fakeRelayClient, adapter relayruntime.Adapter, stateDir string) (*Service, func()) {
	t.Helper()
	controller, err := NewController(adapter, mustSessionStore(t), 1)
	if err != nil {
		t.Fatal(err)
	}
	pending, err := NewPendingStore(filepath.Join(stateDir, "pending.json"))
	if err != nil {
		t.Fatal(err)
	}
	service, err := NewService(ServiceConfig{
		Client: relay, Controller: controller, Pending: pending,
		DisplayName: "Recipient", DeviceName: "Laptop", AcceptingRequests: true, HeartbeatInterval: time.Hour,
	})
	if err != nil {
		t.Fatal(err)
	}
	ready := make(chan struct{})
	relay.stream = func(ctx context.Context, _ func(client.Event) error) error {
		close(ready)
		<-ctx.Done()
		return ctx.Err()
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- service.Run(ctx) }()
	select {
	case <-ready:
	case <-time.After(2 * time.Second):
		t.Fatal("service did not start")
	}
	return service, func() {
		cancel()
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
}

func personPayload(id string) protocol.ExecutionPayload {
	return protocol.ExecutionPayload{
		RequestID: id, ConversationID: "conv_1", RequesterAgentID: "agent_a", RequesterMemberID: "member_a",
		RequesterDisplayName: "Alice", Title: "Handoff", Prompt: "Do not merge before the test run",
		// Not configured here: a reply must still work because nothing is opened.
		RequestedAccess: []protocol.RequestedAccess{{WorkspaceAlias: "unknown", Mode: protocol.PermissionReadOnly}},
	}
}

func awaitResult(t *testing.T, relay *fakeRelayClient) protocol.ResultPayload {
	t.Helper()
	select {
	case result := <-relay.submitted:
		return result
	case <-time.After(2 * time.Second):
		t.Fatal("no result was submitted")
		return protocol.ResultPayload{}
	}
}

func TestRequiresPersonIgnoresStandingGrantAndReplyNeverRunsAgent(t *testing.T) {
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	relay := &fakeRelayClient{heartbeat: make(chan struct{}, 1), submitted: make(chan protocol.ResultPayload, 1), payload: personPayload("req_1")}
	service, stop := startPersonTest(t, relay, &fakeAdapter{policy: policy, onRun: func() { t.Error("agent ran") }}, t.TempDir()+"/state")
	defer stop()
	notice := executionNotice(relay.payload, protocol.StatusAwaitingApproval)
	notice.RequiresPerson = true
	candidate, err := approvalCandidateForNotice(notice)
	if err != nil {
		t.Fatal(err)
	}
	authority, err := service.currentApprovalAuthority()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := service.approvals.Upsert(authority, ApprovalLevelAllAlways, candidate); err != nil {
		t.Fatal(err)
	}
	if err := service.handleEvent(peerRequestEvent(t, notice)); err != nil {
		t.Fatal(err)
	}
	if relay.decideCalls != 0 {
		t.Fatal("a standing grant decided a request meant for a person")
	}
	if err := service.Reply(context.Background(), "req_1", "  "); err == nil {
		t.Fatal("blank reply was accepted")
	}
	if err := service.Reply(context.Background(), "req_1", "Understood"); err != nil {
		t.Fatal(err)
	}
	if result := awaitResult(t, relay); result.Answer != "Understood" || !result.AnsweredByPerson || result.State != protocol.StatusCompleted {
		t.Fatalf("unexpected reply: %#v", result)
	}
	waitForMutationRemoval(t, service, "req_1")
}

func TestReplySurvivesRestartWithoutRunningAgent(t *testing.T) {
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	stateDir := filepath.Join(t.TempDir(), "state")
	adapter := func() *fakeAdapter {
		return &fakeAdapter{policy: policy, onRun: func() { t.Error("agent ran on a request its owner answered") }}
	}
	payload := personPayload("req_1")
	first := &fakeRelayClient{heartbeat: make(chan struct{}, 1), submitted: make(chan protocol.ResultPayload, 1), payload: payload}
	first.decide = func(string, protocol.DecisionPayload) (*protocol.MutationResponse, error) {
		return nil, errors.New("response lost")
	}
	service, stop := startPersonTest(t, first, adapter(), stateDir)
	if err := service.handleEvent(peerRequestEvent(t, executionNotice(payload, protocol.StatusAwaitingApproval))); err != nil {
		t.Fatal(err)
	}
	if err := service.Reply(context.Background(), "req_1", "Understood"); err == nil {
		t.Fatal("lost decision was reported as success")
	}
	if _, err := service.Approve(context.Background(), "req_1", ApprovalLevelAskAlways); err == nil {
		t.Fatal("an agent run replaced a journaled reply")
	}
	stop()

	second := &fakeRelayClient{
		heartbeat: make(chan struct{}, 1), submitted: make(chan protocol.ResultPayload, 1), payload: payload,
		inbox: protocol.InboxResponse{Requests: []protocol.RequestNotice{executionNotice(payload, protocol.StatusAccepted)}},
	}
	service, stop = startPersonTest(t, second, adapter(), stateDir)
	defer stop()
	if result := awaitResult(t, second); result.Answer != "Understood" || !result.AnsweredByPerson {
		t.Fatalf("unexpected recovered reply: %#v", result)
	}
	waitForMutationRemoval(t, service, "req_1")
}

func TestApproveWithSessionContinuesAttachedSessionAndUndoesOnFailure(t *testing.T) {
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	payload := personPayload("req_1")
	fake := &fakeAdapter{policy: policy, result: relayruntime.RunResult{FinalText: "From the review", Session: &relayruntime.SessionRef{RuntimeID: "fake", OpaqueID: "copy"}}}
	relay := &fakeRelayClient{heartbeat: make(chan struct{}, 1), submitted: make(chan protocol.ResultPayload, 1)}
	stateDir := t.TempDir() + "/state"
	service, stop := startPersonTest(t, relay, attachingAdapter{fake}, stateDir)
	defer stop()
	approve := func(session string) error {
		_, err := service.ApproveWith(context.Background(), "req_1", ApprovalLevelAskAlways, Choice{SessionID: session})
		return err
	}
	receive := func() {
		relay.payload = payload
		if err := service.handleEvent(peerRequestEvent(t, executionNotice(payload, protocol.StatusAwaitingApproval))); err != nil {
			t.Fatal(err)
		}
	}
	receive()
	// The unknown workspace makes approval fail after the session was attached.
	if err := approve("review"); err == nil {
		t.Fatal("unknown workspace was approved")
	}
	if attached, _ := service.controller.ResumesConversation("conv_1"); attached {
		t.Fatal("session stayed attached after approval failed")
	}
	payload.RequestedAccess = nil
	receive()
	if err := approve("missing"); err == nil {
		t.Fatal("missing session was accepted")
	}
	if err := approve("review"); err != nil {
		t.Fatal(err)
	}
	if result := awaitResult(t, relay); result.Answer != "From the review" || result.AnsweredByPerson {
		t.Fatalf("unexpected result: %#v", result)
	}
	if entries, err := ReadActivity(stateDir); err != nil || len(entries) != 1 || entries[0].SessionID != "copy" || entries[0].Answer != "From the review" || entries[0].Runtime == "" {
		t.Fatalf("activity = %+v, error %v", entries, err)
	}
	if fake.seen.Session == nil || fake.seen.Session.OpaqueID != "review" || !fake.seen.Session.Fork {
		t.Fatalf("runtime did not continue the attached session: %#v", fake.seen.Session)
	}
	waitForMutationRemoval(t, service, "req_1")
	if next, _ := service.controller.store.Get("conv_1"); next == nil || next.OpaqueID != "copy" || next.Fork {
		t.Fatalf("next turn would not continue the copy: %#v", next)
	}
}
