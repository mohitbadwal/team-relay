package receiver

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/mohitbadwal/team-relay/internal/protocol"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

func (r *parallelReceiver) mustAdvertise(accepting bool) {
	r.Helper()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		r.relay.mu.Lock()
		last := r.relay.beats[len(r.relay.beats)-1].AcceptingRequests
		r.relay.mu.Unlock()
		if last == accepting {
			return
		}
		if time.Now().After(deadline) {
			r.Fatalf("the relay was not told that requests are accepted: %v", accepting)
		}
	}
}

func TestPauseTakesNoRequestsUntilItEnds(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyGuardedWrite, parallelRequest("first", "conv_1", "alice"), parallelRequest("late", "conv_2", "alice"))
	r.mustAdvertise(true)
	r.arrive("first")
	if _, err := r.service.Approve(context.Background(), "first", ApprovalLevelTeammateAlways); err != nil {
		t.Fatal(err)
	}
	r.mustStart("first")

	if _, err := r.service.Pause(context.Background(), time.Hour); err != nil {
		t.Fatal(err)
	}
	r.mustAdvertise(false)
	if !r.service.hasActiveRequest("first") {
		t.Fatal("a pause ended the work that was running")
	}
	r.end("first")
	// Sent just before the relay heard of the pause.
	r.relay.mu.Lock()
	r.relay.inbox.Requests = []protocol.RequestNotice{executionNotice(r.relay.payloads["late"], protocol.StatusAwaitingApproval)}
	r.relay.mu.Unlock()
	r.arrive("late")
	r.mustWait("late", "requests are paused")
	if pause, err := ReadPause(r.service.stateDir()); err != nil || pause == nil || time.Until(*pause.Until) < 59*time.Minute {
		t.Fatalf("pause = %+v, %v", pause, err)
	}

	if err := r.service.Resume(); err != nil {
		t.Fatal(err)
	}
	r.mustAdvertise(true)
	r.mustStart("late")
	r.end("late")
}

func TestPauseEndsByItselfAndStaysWhenItCannotBeRead(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyReadOnly)
	if _, err := r.service.Pause(context.Background(), 2*time.Second); err != nil {
		t.Fatal(err)
	}
	if !r.service.paused() {
		t.Fatal("not paused")
	}
	time.Sleep(2100 * time.Millisecond) // Saving alone can take longer than 50 ms on Windows.
	if !r.service.currentHeartbeat().AcceptingRequests {
		t.Fatal("still paused after its end")
	}
	if pause, err := r.service.Pause(context.Background(), 0); err != nil || pause.Until != nil || !r.service.paused() {
		t.Fatalf("pause without an end = %+v, %v", pause, err)
	}
	if err := os.WriteFile(pausePath(r.service.stateDir()), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if r.service.currentHeartbeat().AcceptingRequests {
		t.Fatal("a pause that cannot be read was dropped")
	}
	if err := r.service.Resume(); err != nil || r.service.paused() {
		t.Fatalf("cannot resume: %v", err)
	}
	if _, err := r.service.Pause(context.Background(), maxPause+time.Minute); err == nil {
		t.Fatal("a pause of more than a week was accepted")
	}
}

// The decision is written down before the relay hears it, so a dropped connection
// leaves one that is sent again later.
func TestPauseHoldsBackASavedApprovalThatIsSentAgain(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyGuardedWrite, parallelRequest("first", "conv_1", "alice"), parallelRequest("late", "conv_2", "alice"))
	r.arrive("first")
	if _, err := r.service.Approve(context.Background(), "first", ApprovalLevelTeammateAlways); err != nil {
		t.Fatal(err)
	}
	r.mustStart("first")
	r.end("first")

	r.relay.mu.Lock()
	r.relay.inbox.Requests = []protocol.RequestNotice{executionNotice(r.relay.payloads["late"], protocol.StatusAwaitingApproval)}
	r.relay.mu.Unlock()
	r.relay.decide = func(string, protocol.DecisionPayload) (*protocol.MutationResponse, error) {
		return nil, errors.New("connection dropped")
	}
	r.arrive("late")
	if _, ok := r.service.mutations.Get("late"); !ok {
		t.Fatal("no decision was left to send again")
	}
	r.relay.decide = nil
	if _, err := r.service.Pause(context.Background(), time.Hour); err != nil {
		t.Fatal(err)
	}
	if err := r.service.recoverOperation(context.Background(), "late", "conv_2", protocol.StatusAwaitingApproval); err != nil {
		t.Fatal(err)
	}
	r.mustWait("late", "requests are paused")
	if _, ok := r.service.mutations.Get("late"); !ok {
		t.Fatal("a recent decision was dropped")
	}
	if err := r.service.Resume(); err != nil {
		t.Fatal(err)
	}
	r.mustStart("late")
	r.end("late")
}

func TestASavedApprovalThatWasCutOffAsksAfterALongPause(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyGuardedWrite, parallelRequest("first", "conv_1", "alice"), parallelRequest("late", "conv_2", "alice"))
	r.arrive("first")
	if _, err := r.service.Approve(context.Background(), "first", ApprovalLevelTeammateAlways); err != nil {
		t.Fatal(err)
	}
	r.mustStart("first")
	r.end("first")

	notice := executionNotice(r.relay.payloads["late"], protocol.StatusAwaitingApproval)
	notice.CreatedAt = time.Now().Add(300*time.Millisecond - maxUnattendedAge) // Old in a moment.
	r.relay.mu.Lock()
	r.relay.inbox.Requests = []protocol.RequestNotice{notice}
	r.relay.mu.Unlock()
	r.relay.decide = func(string, protocol.DecisionPayload) (*protocol.MutationResponse, error) {
		return nil, errors.New("connection dropped")
	}
	if err := r.service.handleEvent(peerRequestEvent(t, notice)); err != nil {
		t.Fatal(err)
	}
	if _, ok := r.service.mutations.Get("late"); !ok {
		t.Fatal("no decision was left to send again")
	}
	r.relay.decide = nil
	if _, err := r.service.Pause(context.Background(), time.Hour); err != nil {
		t.Fatal(err)
	}
	time.Sleep(350 * time.Millisecond)
	for range 2 { // During the pause, and after it.
		if err := r.service.recoverOperation(context.Background(), "late", "conv_2", protocol.StatusAwaitingApproval); err != nil {
			t.Fatal(err)
		}
		if err := r.service.Resume(); err != nil {
			t.Fatal(err)
		}
	}
	r.service.maybeAutoApprove(context.Background(), notice)
	r.mustWait("late", "it is old by now")
}

func TestPauseCannotBeShortenedDuringARun(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyGuardedWrite, parallelRequest("first", "conv_1", "alice"))
	r.arrive("first")
	if _, err := r.service.Approve(context.Background(), "first", ApprovalLevelAskAlways); err != nil {
		t.Fatal(err)
	}
	r.mustStart("first")
	pause := func(duration time.Duration, want error) {
		t.Helper()
		if _, err := r.service.Pause(context.Background(), duration); !errors.Is(err, want) {
			t.Fatalf("pause for %s = %v, want %v", duration, err, want)
		}
	}
	pause(time.Hour, nil)
	pause(time.Minute, errPauseShortened)
	pause(2*time.Hour, nil)
	pause(0, nil)
	pause(time.Hour, errPauseShortened)
	if err := os.WriteFile(pausePath(r.service.stateDir()), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	pause(time.Hour, errPauseShortened)
	pause(0, nil)
	if _, err := r.service.Pause(context.WithValue(context.Background(), personKey{}, true), time.Minute); err != nil {
		t.Fatalf("the person cannot shorten their pause: %v", err)
	}
	pause(time.Hour, nil)
	r.end("first")
	pause(time.Minute, nil)
}

func TestARequestThatWaitedForRoomAsksAfterALongPause(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyGuardedWrite, parallelRequest("first", "conv_1", "alice"), parallelRequest("next", "conv_1", "alice"))
	r.arrive("first")
	if _, err := r.service.Approve(context.Background(), "first", ApprovalLevelTeammateAlways); err != nil {
		t.Fatal(err)
	}
	r.mustStart("first")
	r.arrive("next")
	record, _ := r.pending.Get("next")
	if record.Saved != SavedApprovalQueued {
		t.Fatalf("not queued: %+v", record)
	}
	record.Notice.CreatedAt = time.Now().Add(-2 * maxUnattendedAge)
	if err := r.pending.Upsert(record.Notice); err != nil {
		t.Fatal(err)
	}
	r.relay.mu.Lock()
	r.relay.inbox.Requests = []protocol.RequestNotice{record.Notice}
	r.relay.mu.Unlock()
	if _, err := r.service.Pause(context.Background(), 0); err != nil {
		t.Fatal(err)
	}
	r.service.maybeAutoApprove(context.Background(), record.Notice)
	r.end("first")
	if err := r.service.Resume(); err != nil {
		t.Fatal(err)
	}
	r.service.maybeAutoApprove(context.Background(), record.Notice)
	r.mustWait("next", "it is old by now")
	if record, _ := r.pending.Get("next"); record.Saved != SavedApprovalTooOld {
		t.Fatalf("the person is not told why it asks: %+v", record)
	}
}

func TestWhatThePersonAllowedStillRunsDuringAPause(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyGuardedWrite, parallelRequest("first", "conv_1", "alice"), parallelRequest("next", "conv_1", "alice"))
	person := context.WithValue(context.Background(), personKey{}, true)
	r.arrive("first")
	if _, err := r.service.Approve(person, "first", ApprovalLevelAskAlways); err != nil {
		t.Fatal(err)
	}
	r.mustStart("first")
	r.arrive("next")
	if _, err := r.service.Approve(person, "next", ApprovalLevelAskAlways); err != nil {
		t.Fatal(err)
	}
	if _, err := r.service.Pause(person, 0); err != nil {
		t.Fatal(err)
	}
	r.end("first")
	r.mustStart("next")
	r.end("next")
}
