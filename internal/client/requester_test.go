package client

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

type seenRequest struct{ method, path, token, target string }

// requesterRelay is a relay below a path prefix that records what reaches it.
func requesterRelay(t *testing.T) (*httptest.Server, func() seenRequest) {
	t.Helper()
	var mu sync.Mutex
	var last seenRequest
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body protocol.CreateRequest
		_ = json.NewDecoder(r.Body).Decode(&body)
		mu.Lock()
		last = seenRequest{r.Method, r.URL.Path, r.Header.Get("Authorization"), body.TargetAgentID}
		mu.Unlock()
		_, _ = w.Write([]byte(`{"request_id":"req_1","requests":[]}`))
	}))
	t.Cleanup(server.Close)
	return server, func() seenRequest { mu.Lock(); defer mu.Unlock(); return last }
}

// serveRequester runs a receiver's socket and returns once it answers.
func serveRequester(t *testing.T, url, token, stateDir string, busy func() bool) (stop func()) {
	t.Helper()
	receiver, err := New(url, token, nil)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- receiver.ServeRequester(ctx, stateDir, busy) }()
	path := receiver.requesterSocket(stateDir)
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		if _, err := os.Stat(path); err == nil {
			break
		}
		select {
		case err := <-done:
			t.Fatalf("requester socket: %v", err)
		default:
		}
		if time.Now().After(deadline) {
			t.Fatal("requester socket did not start")
		}
	}
	var once sync.Once
	stop = func() {
		once.Do(func() {
			cancel()
			if err := <-done; err != nil {
				t.Errorf("requester socket ended with %v", err)
			}
		})
	}
	t.Cleanup(stop)
	return stop
}

// Unix socket paths are short, so t.TempDir is too deep.
func shortStateDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "tr")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

func TestRequesterGoesThroughItsOwnReceiver(t *testing.T) {
	relay, last := requesterRelay(t)
	url, stateDir, ctx := relay.URL+"/base", shortStateDir(t), context.Background()
	var busy atomic.Bool
	stop := serveRequester(t, url, "device-token", stateDir, busy.Load)
	requester, err := NewRequester(url, "device-token", stateDir)
	if err != nil {
		t.Fatal(err)
	}
	// Only the receiver can answer, so what arrives came through it.
	path := requester.http.Transport.(*receiverFirst)
	direct := path.relay
	path.relay = roundTripperFunc(func(*http.Request) (*http.Response, error) { return nil, errors.New("asked the relay directly") })

	if _, err := requester.CreateRequest(ctx, protocol.CreateRequest{TargetAgentID: "agent_2"}); err != nil {
		t.Fatal(err)
	}
	if got, want := last(), (seenRequest{"POST", "/base/v1/peer-requests", "Bearer device-token", "agent_2"}); got != want {
		t.Fatalf("relay received %+v, want %+v", got, want)
	}
	if _, err := requester.Inbox(ctx); err != nil {
		t.Fatal(err)
	}

	busy.Store(true)
	var refused *Error
	if _, err := requester.Inbox(ctx); !errors.As(err, &refused) || refused.StatusCode != http.StatusLocked {
		t.Fatalf("inbox during a teammate's run = %v", err)
	}
	if _, err := requester.InspectProposal(ctx, "req_1"); !errors.As(err, &refused) || refused.StatusCode != http.StatusLocked {
		t.Fatalf("message during a teammate's run = %v", err)
	}
	if _, err := requester.GetRequest(ctx, "req_1"); err != nil {
		t.Fatalf("own request during a teammate's run: %v", err)
	}
	// Approving is not something a sender does.
	if _, err := requester.Decide(ctx, "req_1", protocol.DecisionPayload{}); !errors.As(err, &refused) || refused.StatusCode != http.StatusNotFound {
		t.Fatalf("decision over the requester socket = %v", err)
	}

	stop()
	path.relay = direct
	if _, err := requester.CreateRequest(ctx, protocol.CreateRequest{TargetAgentID: "agent_3"}); err != nil {
		t.Fatalf("without a receiver: %v", err)
	}
	if got := last(); got.target != "agent_3" || got.token != "Bearer device-token" {
		t.Fatalf("relay received %+v", got)
	}
}

func TestRequesterNeverUsesAnotherEnrollment(t *testing.T) {
	relay, last := requesterRelay(t)
	stateDir := shortStateDir(t)
	serveRequester(t, relay.URL, "someone-else", stateDir, func() bool { return false })
	requester, err := NewRequester(relay.URL, "device-token", stateDir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := requester.GetRequest(context.Background(), "req_1"); err != nil {
		t.Fatal(err)
	}
	if got := last().token; got != "Bearer device-token" {
		t.Fatalf("sent as %q", got)
	}
}

func TestRequesterSaysNothingWasSentAndSurvivesACrash(t *testing.T) {
	relay, _ := requesterRelay(t)
	stateDir := shortStateDir(t)
	requester, err := NewRequester(relay.URL, "device-token", stateDir)
	if err != nil {
		t.Fatal(err)
	}
	// A receiver that was killed leaves its socket file behind.
	path := requester.requesterSocket(stateDir)
	if err := privatefs.EnsureDirectory(filepath.Dir(path)); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := requester.GetRequest(context.Background(), "req_1"); err != nil {
		t.Fatalf("with a leftover socket: %v", err)
	}
	receiver, _ := New(relay.URL, "device-token", nil)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		err := receiver.ServeRequester(ctx, stateDir, func() bool { return false })
		if err != nil {
			t.Errorf("requester socket: %v", err)
		}
		done <- err
	}()
	defer func() { cancel(); <-done }()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		if info, err := os.Stat(path); err == nil && !info.Mode().IsRegular() {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the leftover socket was not replaced")
		}
	}
	if err := receiver.ServeRequester(ctx, stateDir, func() bool { return false }); err == nil {
		t.Fatal("a second receiver took over the socket")
	}

	relay.Close()
	requester.http.Transport.(*receiverFirst).relay = roundTripperFunc(func(*http.Request) (*http.Response, error) { return nil, errors.New("asked the relay directly") })
	_, err = requester.CreateRequest(context.Background(), protocol.CreateRequest{})
	var refused *Error
	if !errors.As(err, &refused) || refused.Code != "relay_unreachable" || !strings.Contains(err.Error(), "nothing was sent") {
		t.Fatalf("with the relay down: %v", err)
	}
}
