package receiver

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"

	"github.com/mohitbadwal/team-relay/internal/protocol"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

type otherAdapter struct{ *fakeAdapter }

func (otherAdapter) ID() string { return "other" }

func TestConversationAnsweredFromChosenPlace(t *testing.T) {
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	usual := &fakeAdapter{policy: policy, onRun: func() { t.Error("the usual agent ran") }}
	other := &fakeAdapter{policy: policy, result: relayruntime.RunResult{FinalText: "From there", Session: &relayruntime.SessionRef{RuntimeID: "other", OpaqueID: "s1"}}}
	payload := personPayload("req_1")
	relay := &fakeRelayClient{heartbeat: make(chan struct{}, 1), submitted: make(chan protocol.ResultPayload, 1), payload: payload}
	service, stop := startPersonTest(t, relay, usual, t.TempDir()+"/state")
	defer stop()
	built := Place{}
	service.controller.workDir = "/usual"
	service.controller.build = func(place Place) (relayruntime.Adapter, error) {
		if place.RuntimeID != "other" {
			return nil, errors.New("not installed")
		}
		built = place
		return otherAdapter{other}, nil
	}
	receive := func(id string) {
		t.Helper()
		payload.RequestID = id
		relay.payload = payload
		if err := service.handleEvent(peerRequestEvent(t, executionNotice(payload, protocol.StatusAwaitingApproval))); err != nil {
			t.Fatal(err)
		}
	}
	folder := t.TempDir()
	choose := func(level ApprovalLevel, runtime, folder string) error {
		_, err := service.ApproveWith(context.Background(), payload.RequestID, level, Choice{Place{runtime, folder}, NewChat})
		return err
	}
	chosen := func() *Place {
		t.Helper()
		place, err := service.controller.ChosenPlace("conv_1")
		if err != nil {
			t.Fatal(err)
		}
		return place
	}

	receive("req_1")
	// The workspace is unknown, so approval fails after the place was chosen.
	if err := choose(ApprovalLevelAskAlways, "other", folder); err == nil || chosen() != nil {
		t.Fatalf("a failed approval kept its place: %v, %+v", err, chosen())
	}
	payload.RequestedAccess = nil
	receive("req_1")
	if service.Continues("req_1") != nil {
		t.Fatal("a first question continues nothing")
	}
	for name, err := range map[string]error{
		"standing approval": choose(ApprovalLevelAllAlways, "other", folder),
		"missing folder":    choose(ApprovalLevelAskAlways, "other", filepath.Join(folder, "gone")),
		"missing agent":     choose(ApprovalLevelAskAlways, "third", folder),
	} {
		if err == nil || chosen() != nil {
			t.Fatalf("%s: accepted or kept, error %v", name, err)
		}
	}
	if err := choose(ApprovalLevelAskAlways, "other", folder); err != nil {
		t.Fatal(err)
	}
	if result := awaitResult(t, relay); result.Answer != "From there" || built != (Place{"other", folder}) {
		t.Fatalf("result %+v from %+v", result, built)
	}
	waitForMutationRemoval(t, service, "req_1")

	// The next question stays there, but is asked about even with a standing grant.
	authority, err := service.currentApprovalAuthority()
	if err != nil {
		t.Fatal(err)
	}
	payload.RequestID = "req_2"
	candidate, err := approvalCandidateForNotice(executionNotice(payload, protocol.StatusAwaitingApproval))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := service.approvals.Upsert(authority, ApprovalLevelAllAlways, candidate); err != nil {
		t.Fatal(err)
	}
	decisions := relay.decideCalls
	receive("req_2")
	if relay.decideCalls != decisions {
		t.Fatal("a standing grant approved a run in a chosen place")
	}
	if place := service.Continues("req_2"); place == nil || *place != (Place{"other", folder}) {
		t.Fatalf("continues in %+v", place)
	}
	if _, err := service.Approve(context.Background(), "req_2", ApprovalLevelTeammateAlways); err == nil {
		t.Fatal("a standing grant was made in a chosen place")
	}
	if _, err := service.Approve(context.Background(), "req_2", ApprovalLevelAskAlways); err != nil {
		t.Fatal(err)
	}
	awaitResult(t, relay)
	if other.seen.Session == nil || other.seen.Session.OpaqueID != "s1" {
		t.Fatalf("the chat was not continued: %+v", other.seen.Session)
	}
	waitForMutationRemoval(t, service, "req_2")
}

func TestChosenPlaceChecks(t *testing.T) {
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyGuardedWrite)
	path := filepath.Join(t.TempDir(), "state", "sessions.json")
	store, err := NewFileSessionStore(path)
	if err != nil {
		t.Fatal(err)
	}
	capabilities, _ := (&fakeAdapter{}).Probe(context.Background())
	capabilities.Policy.ReadOnly = relayruntime.EnforcementUnsupported // Like Codex.
	controller, err := NewController(&fakeAdapter{policy: policy}, store, 1)
	if err != nil {
		t.Fatal(err)
	}
	folder := t.TempDir()
	controller.workDir = "/usual"
	controller.build = func(Place) (relayruntime.Adapter, error) {
		return otherAdapter{&fakeAdapter{policy: policy, capabilities: &capabilities}}, nil
	}
	choice := Choice{Place{"other", folder}, NewChat}
	if _, err := controller.Choose(context.Background(), "conv_1", choice, true); err == nil {
		t.Fatal("a request that may only read went to an agent that cannot promise it")
	}
	if _, err := controller.Choose(context.Background(), "conv_1", choice, false); err != nil {
		t.Fatal(err)
	}
	if reopened, err := NewFileSessionStore(path); err != nil {
		t.Fatal(err)
	} else if place, _ := reopened.Place("conv_1"); place == nil || *place != choice.Place {
		t.Fatalf("place after a restart = %+v", place)
	}
	gone := filepath.Join(folder, "gone")
	if err := store.Bind("conv_2", nil, &Place{"other", gone}); err != nil {
		t.Fatal(err)
	}
	if _, err := controller.adapterFor("conv_2"); err == nil || strings.Contains(err.Error(), gone) {
		t.Fatalf("folder is gone: %v", err)
	}
	// The usual place, named in full, is no longer a choice.
	if _, err := controller.Choose(context.Background(), "conv_1", Choice{Place{"fake", "/usual/"}, NewChat}, true); err != nil {
		t.Fatal(err)
	}
	if place, _ := controller.ChosenPlace("conv_1"); place != nil {
		t.Fatalf("usual place was stored: %+v", place)
	}
}
