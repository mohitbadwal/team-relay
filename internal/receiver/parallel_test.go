package receiver

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/protocol"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

// parallelReceiver runs a receiver that lets two requests run at once. Each run
// waits until the test ends it.
type parallelReceiver struct {
	*testing.T
	service *Service
	pending *PendingStore
	relay   *fakeRelayClient
	started chan relayruntime.RunRequest
	finish  map[string]chan struct{}
}

func newParallelReceiver(t *testing.T, mode relayruntime.PolicyMode, requests ...protocol.ExecutionPayload) *parallelReceiver {
	t.Helper()
	policy, _ := relayruntime.DefaultPolicy(mode)
	r := &parallelReceiver{T: t, started: make(chan relayruntime.RunRequest, len(requests)), finish: map[string]chan struct{}{}}
	r.relay = &fakeRelayClient{
		heartbeat: make(chan struct{}, 1), heartbeatCard: protocol.AgentCard{AgentID: "agent_recipient"},
		submitted: make(chan protocol.ResultPayload, len(requests)), payloads: map[string]protocol.ExecutionPayload{},
	}
	for _, request := range requests {
		r.relay.payloads[request.RequestID], r.finish[request.RequestID] = request, make(chan struct{})
	}
	streaming, over := make(chan struct{}), make(chan struct{})
	r.relay.stream = func(ctx context.Context, _ func(client.Event) error) error {
		close(streaming)
		<-ctx.Done()
		return ctx.Err()
	}
	controller, err := NewController(&fakeAdapter{policy: policy, result: relayruntime.RunResult{FinalText: "done"}, onRequest: func(request relayruntime.RunRequest) {
		r.started <- request
		select {
		case <-r.finish[request.RequestID]:
		case <-over: // A failed test must not wait for its runs.
		}
	}}, mustSessionStore(t), 2)
	if err != nil {
		t.Fatal(err)
	}
	if r.pending, err = NewPendingStore(filepath.Join(t.TempDir(), "state", "pending_requests.json")); err != nil {
		t.Fatal(err)
	}
	r.service, err = NewService(ServiceConfig{
		Client: r.relay, Controller: controller, Pending: r.pending, ApprovalAuthorityFingerprint: "authority-test",
		DisplayName: "Recipient", DeviceName: "Laptop", HeartbeatInterval: time.Hour, AcceptingRequests: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- r.service.Run(ctx) }()
	t.Cleanup(func() {
		close(over)
		cancel()
		if err := <-done; err != nil {
			t.Error(err)
		}
	})
	select {
	case <-streaming:
	case <-time.After(5 * time.Second):
		t.Fatal("receiver did not start")
	}
	return r
}

func (r *parallelReceiver) arrive(requestID string) {
	r.Helper()
	if err := r.service.handleEvent(peerRequestEvent(r.T, executionNotice(r.relay.payloads[requestID], protocol.StatusAwaitingApproval))); err != nil {
		r.Fatal(err)
	}
}

func (r *parallelReceiver) mustStart(requestID string) relayruntime.RunRequest {
	r.Helper()
	select {
	case request := <-r.started:
		if request.RequestID != requestID {
			r.Fatalf("%s started, want %s", request.RequestID, requestID)
		}
		return request
	case <-time.After(5 * time.Second):
		r.Fatalf("%s did not start", requestID)
	}
	return relayruntime.RunRequest{}
}

// mustWait relies on a saved approval being applied before handleEvent returns.
func (r *parallelReceiver) mustWait(requestID, why string) {
	r.Helper()
	record, ok := r.pending.Get(requestID)
	if !ok || record.Notice.Status != protocol.StatusAwaitingApproval || r.service.hasActiveRequest(requestID) {
		r.Fatalf("%s did not wait, although %s", requestID, why)
	}
}

func (r *parallelReceiver) end(requestID string) {
	r.Helper()
	close(r.finish[requestID])
	select {
	case <-r.relay.submitted:
	case <-time.After(5 * time.Second):
		r.Fatalf("%s sent no answer", requestID)
	}
	for deadline := time.Now().Add(5 * time.Second); r.service.hasActiveRequest(requestID); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			r.Fatalf("%s did not end", requestID)
		}
	}
}

func parallelRequest(requestID, conversationID, member string) protocol.ExecutionPayload {
	return protocol.ExecutionPayload{
		RequestID: requestID, ConversationID: conversationID, RequesterAgentID: "agent_" + member,
		RequesterMemberID: "member_" + member, RequesterDisplayName: member, Prompt: requestID,
	}
}

func TestSavedApprovalLetsASecondRequestRunBesideTheFirst(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyGuardedWrite,
		parallelRequest("first", "conv_1", "alice"), parallelRequest("same_conversation", "conv_1", "alice"),
		parallelRequest("second", "conv_2", "alice"), parallelRequest("third", "conv_3", "alice"),
		parallelRequest("second_followup", "conv_2", "alice"))
	r.arrive("first")
	if _, err := r.service.Approve(context.Background(), "first", ApprovalLevelTeammateAlways); err != nil {
		t.Fatal(err)
	}
	if request := r.mustStart("first"); request.WorktreeRoot != "" {
		t.Fatalf("a request that runs alone was sent to %q", request.WorktreeRoot)
	}

	r.arrive("same_conversation")
	r.mustWait("same_conversation", "its conversation is still running")
	r.arrive("second")
	own := r.mustStart("second").WorktreeRoot
	if info, err := os.Stat(own); err != nil || !info.IsDir() {
		t.Fatalf("the second request has no folder of its own: %q, %v", own, err)
	}
	r.arrive("third")
	r.mustWait("third", "two requests are running")
	if record, _ := r.pending.Get("third"); record.Saved != SavedApprovalQueued {
		t.Fatalf("the person is not told that it starts by itself: %+v", record)
	}

	r.end("first")
	r.end("second")
	r.arrive("second_followup")
	if request := r.mustStart("second_followup"); request.WorktreeRoot != own {
		t.Fatalf("a later turn works in %q, not where its work is: %q", request.WorktreeRoot, own)
	}
	r.arrive("third")
	if request := r.mustStart("third"); request.WorktreeRoot == "" || request.WorktreeRoot == own {
		t.Fatalf("two requests share the folder %q", request.WorktreeRoot)
	}
	r.end("second_followup")
	r.end("third")
}

// The agent of a running request has the same macOS user as the receiver, so
// whatever can be approved now could be approved by that agent.
func TestNothingNewCanBeApprovedWhileAnyRequestRuns(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyGuardedWrite,
		parallelRequest("first", "conv_1", "alice"), parallelRequest("second", "conv_2", "alice"), parallelRequest("stranger", "conv_3", "bob"))
	r.arrive("first")
	if _, err := r.service.Approve(context.Background(), "first", ApprovalLevelTeammateAlways); err != nil {
		t.Fatal(err)
	}
	r.mustStart("first")
	refused := func(when string) {
		t.Helper()
		r.mustWait("stranger", "nobody approved it")
		if !r.service.ControlBusy() {
			t.Fatalf("the control API is open %s", when)
		}
		for _, level := range []ApprovalLevel{ApprovalLevelAskAlways, ApprovalLevelConversation30m, ApprovalLevelTeammateAlways, ApprovalLevelAllAlways} {
			if _, err := r.service.Approve(context.Background(), "stranger", level); !errors.Is(err, errReceiverBusy) {
				t.Fatalf("approving with %s %s = %v, want a refusal", level, when, err)
			}
		}
		if grants, err := r.service.ApprovalGrants(); err != nil || len(grants) != 1 {
			t.Fatalf("saved approvals %s = %v, %v; want only the first", when, grants, err)
		}
	}
	r.arrive("stranger")
	refused("while one request runs")
	r.arrive("second")
	r.mustStart("second")
	refused("while two requests run")
	r.end("first")
	refused("after only one of two ended")
	r.end("second")
	if _, err := r.service.Approve(context.Background(), "stranger", ApprovalLevelAskAlways); err != nil {
		t.Fatalf("after both ended: %v", err)
	}
	r.mustStart("stranger")
	r.end("stranger")
}

func TestSavedApprovalDoesNotStartAnOldRequest(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyGuardedWrite, parallelRequest("first", "conv_1", "alice"), parallelRequest("old", "conv_2", "alice"))
	r.arrive("first")
	if _, err := r.service.Approve(context.Background(), "first", ApprovalLevelTeammateAlways); err != nil {
		t.Fatal(err)
	}
	r.mustStart("first")
	r.end("first")
	notice := executionNotice(r.relay.payloads["old"], protocol.StatusAwaitingApproval)
	notice.CreatedAt = time.Now().Add(-maxUnattendedAge - time.Second)
	if err := r.service.handleEvent(peerRequestEvent(t, notice)); err != nil {
		t.Fatal(err)
	}
	r.mustWait("old", "it is too old to start unattended")
	if waiting, err := ReadPending(filepath.Dir(r.pending.path)); err != nil || len(waiting) != 1 || waiting[0].Saved != SavedApprovalTooOld {
		t.Fatalf("waiting requests = %+v, %v", waiting, err)
	}
	if _, err := r.service.Approve(context.Background(), "old", ApprovalLevelAskAlways); err != nil {
		t.Fatalf("the person cannot allow it: %v", err)
	}
	r.mustStart("old")
	r.end("old")
}

func TestSavedApprovalStillStartsWhatWaitedForRoom(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyGuardedWrite, parallelRequest("first", "conv_1", "alice"), parallelRequest("next", "conv_1", "alice"))
	r.arrive("first")
	if _, err := r.service.Approve(context.Background(), "first", ApprovalLevelTeammateAlways); err != nil {
		t.Fatal(err)
	}
	r.mustStart("first")
	r.arrive("next")
	r.mustWait("next", "the same conversation still runs")
	// The run took longer than a new request may be old.
	record, _ := r.pending.Get("next")
	if record.Saved != SavedApprovalQueued {
		t.Fatalf("not queued: %+v", record)
	}
	record.Notice.CreatedAt = time.Now().Add(-2 * maxUnattendedAge)
	if err := r.pending.Upsert(record.Notice); err != nil {
		t.Fatal(err)
	}
	r.end("first")
	r.service.maybeAutoApprove(context.Background(), record.Notice)
	r.mustStart("next")
	r.end("next")
}

func TestReadOnlyRunBesideAnotherNeedsNoFolder(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyReadOnly, parallelRequest("first", "conv_1", "alice"), parallelRequest("second", "conv_2", "alice"))
	r.arrive("first")
	if _, err := r.service.Approve(context.Background(), "first", ApprovalLevelTeammateAlways); err != nil {
		t.Fatal(err)
	}
	r.mustStart("first")
	r.arrive("second")
	if request := r.mustStart("second"); request.WorktreeRoot != "" {
		t.Fatalf("a run that only reads got %q", request.WorktreeRoot)
	}
	r.end("first")
	r.end("second")
}
