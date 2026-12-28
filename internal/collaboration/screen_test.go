package collaboration

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/mohitbadwal/team-relay/internal/auth"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

func TestScreenShareLimits(t *testing.T) {
	shares := newScreenShares()
	for i := range maxScreenSharesPerAgent {
		if _, err := shares.join(strconv.Itoa(i), "one", 0); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := shares.join("extra", "one", 0); err == nil {
		t.Fatal("one device opened too many shares")
	}
	for i := len(shares.active); i < maxScreenShares; i++ {
		if _, err := shares.join(strconv.Itoa(i), strconv.Itoa(i), 0); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := shares.join("extra", "new", 0); err == nil {
		t.Fatal("relay opened too many shares")
	}
	shares.end("0", shares.active["0"])
	if _, err := shares.join("extra", "new", 0); err != nil {
		t.Fatalf("an ended share still counts: %v", err)
	}
}

func TestScreenShareStopsAtItsDataLimit(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	store, requester, target, _ := artifactTestStore(t)
	if _, err := store.Heartbeat(ctx, target, protocol.AgentHeartbeat{DisplayName: "Target", Availability: protocol.AvailabilityAvailable, AcceptingRequests: true,
		Runtime: protocol.RuntimeDescriptor{ID: "claude-code", DisplayName: "Claude"}, PermissionMode: protocol.PermissionReadOnly, Capabilities: []string{protocol.CapabilityPersonReply}}); err != nil {
		t.Fatal(err)
	}
	request, _, _, err := store.CreateRequest(ctx, requester, protocol.CreateRequest{TargetAgentID: target.AgentID, Title: "Screen share", Prompt: protocol.ScreenInvitePrefix + "x", RequiresPerson: true, ExpiresInSeconds: 600, IdempotencyKey: "limit"})
	if err != nil {
		t.Fatal(err)
	}
	handler := NewHandler(store, func(r *http.Request) (auth.Principal, error) {
		if r.Header.Get("Side") == "target" {
			return target, nil
		}
		return requester, nil
	}, nil, nil)
	handler.screens.maxBytes = 100
	mux := http.NewServeMux()
	handler.RegisterRoutes(mux)
	relay := httptest.NewServer(mux)
	defer relay.Close()
	dial := func(side string) *websocket.Conn {
		conn, _, err := websocket.Dial(ctx, relay.URL+"/v1/peer-requests/"+request.RequestID+"/screen", &websocket.DialOptions{HTTPHeader: http.Header{"Side": {side}}})
		if err != nil {
			t.Fatal(err)
		}
		return conn
	}
	from, to := websocket.NetConn(ctx, dial("requester"), websocket.MessageBinary), websocket.NetConn(ctx, dial("target"), websocket.MessageBinary)
	for i := range 2 {
		if _, err := from.Write([]byte(strings.Repeat("a", 40))); err != nil {
			t.Fatal(err)
		}
		if _, err := io.ReadFull(to, make([]byte, 40)); err != nil {
			t.Fatalf("message %d under the limit: %v", i, err)
		}
	}
	_, _ = from.Write([]byte(strings.Repeat("a", 40)))
	if got, _ := io.ReadAll(to); len(got) != 0 {
		t.Fatalf("relayed %d bytes past the limit", len(got))
	}
}
