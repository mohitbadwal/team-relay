package mcpserver

import (
	"context"
	"testing"

	"github.com/mark3labs/mcp-go/mcp"
	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

type fakeRelay struct {
	created protocol.CreateRequest
	inbox   []protocol.RequestNotice
}

func (f *fakeRelay) ListAgents(context.Context, client.AgentQuery) (*protocol.AgentDirectoryResponse, error) {
	return &protocol.AgentDirectoryResponse{}, nil
}
func (f *fakeRelay) CreateRequest(_ context.Context, request protocol.CreateRequest) (*protocol.MutationResponse, error) {
	f.created = request
	return &protocol.MutationResponse{RequestID: "req_1", ConversationID: "conv_1", Status: protocol.StatusAwaitingApproval}, nil
}
func (f *fakeRelay) GetRequest(context.Context, string) (*protocol.Request, error) {
	return &protocol.Request{}, nil
}
func (f *fakeRelay) CancelRequest(context.Context, string) (*protocol.MutationResponse, error) {
	return &protocol.MutationResponse{}, nil
}
func (f *fakeRelay) FetchArtifact(context.Context, string) (*protocol.ArtifactContent, error) {
	return &protocol.ArtifactContent{}, nil
}

func (f *fakeRelay) Inbox(context.Context) (*protocol.InboxResponse, error) {
	return &protocol.InboxResponse{Requests: f.inbox}, nil
}
func (f *fakeRelay) InspectProposal(_ context.Context, id string) (*protocol.ProposalPayload, error) {
	return &protocol.ProposalPayload{RequestID: id, Prompt: "full text"}, nil
}

func TestReadMessagesNeverExposesOrdinaryRequests(t *testing.T) {
	t.Parallel()

	service := &Service{relay: &fakeRelay{inbox: []protocol.RequestNotice{
		{RequestID: "ordinary", Status: protocol.StatusAwaitingApproval},
		{RequestID: "handoff", Status: protocol.StatusAwaitingApproval, RequiresPerson: true},
		{RequestID: "taken", Status: protocol.StatusRunning, RequiresPerson: true},
		{RequestID: "screen", Status: protocol.StatusAwaitingApproval, RequiresPerson: true, PromptPreview: protocol.ScreenInvitePrefix + "0:0"},
	}}}
	read := func(id string) (MessagesOutput, error) {
		return service.readMessages(context.Background(), mcp.CallToolRequest{}, ReadMessagesInput{RequestID: id})
	}
	listed, err := read("")
	if err != nil || len(listed.Messages) != 1 || listed.Messages[0].RequestID != "handoff" || listed.Full != nil {
		t.Fatalf("listed messages = %#v, %v", listed, err)
	}
	if full, err := read("handoff"); err != nil || full.Full == nil || full.Full.Prompt != "full text" {
		t.Fatalf("full message = %#v, %v", full, err)
	}
	for _, id := range []string{"ordinary", "taken", "screen", "missing"} {
		if leaked, err := read(id); err == nil {
			t.Fatalf("%s was readable: %#v", id, leaked)
		}
	}
}

func TestBuildRequestRejectsCustomRemotePermission(t *testing.T) {
	t.Parallel()

	service := &Service{relay: &fakeRelay{}, attachments: &attachmentStore{roots: map[string]*attachmentWorkspace{}}}
	_, err := service.buildRequest("title", "prompt", []protocol.RequestedAccess{{WorkspaceAlias: "repo", Mode: protocol.PermissionCustom}}, nil, 60, "idem_1", false)
	if err == nil {
		t.Fatal("requester must not be able to request recipient custom policy")
	}
}
