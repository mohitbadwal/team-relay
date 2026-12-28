package collaboration

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mohitbadwal/team-relay/internal/auth"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

func TestOutboxListsOnlyTheCallersRequestsWithoutAnswers(t *testing.T) {
	t.Parallel()
	ctx := context.Background()
	store, requester, target, now := artifactTestStore(t)
	input := protocol.CreateRequest{
		TargetAgentID: target.AgentID, Title: "Fixed?", Prompt: "Is it fixed?", ExpiresInSeconds: 600, IdempotencyKey: "first",
		Context: &protocol.RequestContext{Project: "github.com/acme/app", Branch: "main"},
	}
	first, notice, _, err := store.CreateRequest(ctx, requester, input)
	if err != nil || notice.Context == nil || *notice.Context != *input.Context {
		t.Fatalf("notice = %+v, error %v", notice, err)
	}
	// The same request retried from another branch must not conflict.
	input.Context = &protocol.RequestContext{Branch: "other"}
	if again, _, created, err := store.CreateRequest(ctx, requester, input); err != nil || created || again.RequestID != first.RequestID {
		t.Fatalf("retry = %+v, created %v, error %v", again, created, err)
	}
	if _, err := store.Decide(ctx, target, first.RequestID, decisionPayload(protocol.DecisionDeny)); err != nil {
		t.Fatal(err)
	}
	*now = now.Add(time.Minute)
	second, _, _, err := store.CreateRequest(ctx, requester, protocol.CreateRequest{TargetAgentID: target.AgentID, Title: "Two", Prompt: "Two", ExpiresInSeconds: 60, IdempotencyKey: "second"})
	if err != nil {
		t.Fatal(err)
	}
	*now = now.Add(2 * time.Minute) // The second one expires while its target is away.
	sent, err := store.Outbox(ctx, requester)
	if err != nil || len(sent) != 2 || sent[0].RequestID != second.RequestID || sent[0].Status != protocol.StatusExpired || sent[1].Status != protocol.StatusRejected {
		t.Fatalf("outbox = %+v, error %v", sent, err)
	}
	if sent[1].TargetDisplayName != "Target" || sent[1].Prompt != "" || sent[1].Answer != "" {
		t.Fatalf("sent request = %+v", sent[1])
	}
	if other, err := store.Outbox(ctx, target); err != nil || len(other) != 0 {
		t.Fatalf("the recipient sees another device's outbox: %+v, %v", other, err)
	}
}

func TestCreateRejectsUnsafeContext(t *testing.T) {
	t.Parallel()
	for _, value := range []string{"line\nbreak", strings.Repeat("a", protocol.MaxContextBytes+1), " "} {
		input := protocol.CreateRequest{TargetAgentID: "agent_2", Title: "T", Prompt: "P", ExpiresInSeconds: 600, IdempotencyKey: "k", Context: &protocol.RequestContext{Branch: value}}
		if err := validateCreate(input); err == nil {
			t.Fatalf("accepted %q", value)
		}
	}
}

func TestRequesterIsToldWhenItsRequestMoves(t *testing.T) {
	t.Parallel()
	store, requester, target, _ := artifactTestStore(t)
	hub := NewHub()
	events, unsubscribe := hub.Subscribe(requester.OrganizationID, requester.AgentID)
	defer unsubscribe()
	caller := requester
	mux := http.NewServeMux()
	NewHandler(store, func(*http.Request) (auth.Principal, error) { return caller, nil }, hub, nil).RegisterRoutes(mux)
	call := func(path string, body any) protocol.MutationResponse {
		t.Helper()
		payload, _ := json.Marshal(body)
		response := httptest.NewRecorder()
		mux.ServeHTTP(response, httptest.NewRequest(http.MethodPost, path, strings.NewReader(string(payload))))
		var result protocol.MutationResponse
		if response.Code >= 300 || json.Unmarshal(response.Body.Bytes(), &result) != nil {
			t.Fatalf("%s = %d %s", path, response.Code, response.Body)
		}
		select {
		case value := <-events:
			if value.Type != "peer_update" {
				t.Fatalf("%s sent %+v", path, value)
			}
		default:
			t.Fatalf("%s did not tell the requester", path)
		}
		return result
	}
	id := call("/v1/peer-requests", protocol.CreateRequest{TargetAgentID: target.AgentID, Title: "T", Prompt: "P", ExpiresInSeconds: 600, IdempotencyKey: "k"}).RequestID
	caller = target
	claim := "claim_" + strings.Repeat("1", 64)
	call("/v1/peer-requests/"+id+"/decision", decisionPayload(protocol.DecisionAllowOnce))
	call("/v1/peer-requests/"+id+"/running", protocol.ExecutionClaimPayload{ExecutionClaimID: claim})
	call("/v1/peer-requests/"+id+"/result", protocol.ResultPayload{ExecutionClaimID: claim, State: protocol.StatusCompleted, Answer: "Yes"})
}
