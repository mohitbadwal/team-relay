package desktop

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"strings"
	"sync"
	"testing"

	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/config"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

// credentials remembers every credential a server was sent.
type credentials struct {
	mu   sync.Mutex
	seen []string
}

func (c *credentials) wrap(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c.mu.Lock()
		c.seen = append(c.seen, r.Header.Get("Authorization"))
		c.mu.Unlock()
		next.ServeHTTP(w, r)
	})
}

func (c *credentials) mustNotInclude(t *testing.T, token string) {
	t.Helper()
	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.seen) == 0 || strings.Contains(strings.Join(c.seen, " "), token) {
		t.Fatalf("the other server was sent this computer's present credential, or was never asked (%d calls)", len(c.seen))
	}
}

func unchanged(next http.Handler) http.Handler { return next }

func startServerTest(t *testing.T) (permissionTest, config.Config, string) {
	t.Helper()
	p := startPermissionTest(t, "claude-code", "guarded_write", unchanged)
	payload, err := os.ReadFile(p.path)
	if err != nil {
		t.Fatal(err)
	}
	text := "# my note\n" + string(payload) + "receiver:\n    display_name: Alice\n    device_name: Laptop\n"
	if err := os.WriteFile(p.path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := config.Load(p.path)
	if err != nil {
		t.Fatal(err)
	}
	token, err := cfg.DeviceToken()
	if err != nil {
		t.Fatal(err)
	}
	return p, cfg, token
}

// connects proves that the saved address and credential work together.
func connects(t *testing.T, p permissionTest, url string) config.Config {
	t.Helper()
	cfg, err := config.Load(p.path)
	if err != nil || cfg.Relay.URL != url {
		t.Fatalf("server = %q, %v; want %q", cfg.Relay.URL, err, url)
	}
	token, err := cfg.DeviceToken()
	if err != nil {
		t.Fatal(err)
	}
	relay, err := client.New(cfg.Relay.URL, token, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := relay.Heartbeat(context.Background(), protocol.AgentHeartbeat{DisplayName: "Alice", Availability: protocol.AvailabilityAvailable, AcceptingRequests: true, Runtime: protocol.RuntimeDescriptor{ID: "claude-code", DisplayName: "Agent"}, PermissionMode: protocol.PermissionGuardedWrite}); err != nil {
		t.Fatalf("cannot connect to the saved server: %v", err)
	}
	if text, _ := os.ReadFile(p.path); !strings.HasPrefix(string(text), "# my note\n") {
		t.Fatal("the rest of the config was not kept")
	}
	return cfg
}

func TestServerThatMovedKeepsItsCredential(t *testing.T) {
	p, before, _ := startServerTest(t)
	target, _ := url.Parse(before.Relay.URL)
	moved := httptest.NewServer(httputil.NewSingleHostReverseProxy(target))
	defer moved.Close()
	if err := p.app.saveServer(context.Background(), serverInput{Server: " " + moved.URL + "/ "}); err != nil {
		t.Fatal(err)
	}
	if after := connects(t, p, moved.URL); after.Relay.TokenFile != before.Relay.TokenFile {
		t.Fatalf("credential file changed to %s", after.Relay.TokenFile)
	}
}

func TestAnotherServerNeedsAnInvitationAndNeverSeesTheOldCredential(t *testing.T) {
	p, before, token := startServerTest(t)
	var sent credentials
	other, invite := startTestRelay(t, sent.wrap)
	if err := p.app.saveServer(context.Background(), serverInput{Server: other.URL, Invite: invite()}); err != nil {
		t.Fatal(err)
	}
	after := connects(t, p, other.URL)
	sent.mustNotInclude(t, token)
	if kept, err := os.ReadFile(before.Relay.TokenFile); err != nil || string(kept) != token || after.Relay.TokenFile == before.Relay.TokenFile {
		t.Fatalf("the previous credential was not kept in its own file: %v", err)
	}
}

func TestJoiningAgainAfterALostAnswerUsesTheSameInvitation(t *testing.T) {
	p, _, _ := startServerTest(t)
	lose := true
	other, invite := startTestRelay(t, func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/v1/enroll" && lose {
				lose = false
				next.ServeHTTP(httptest.NewRecorder(), r)
				w.WriteHeader(http.StatusBadGateway)
				return
			}
			next.ServeHTTP(w, r)
		})
	})
	input := serverInput{Server: other.URL, Invite: invite()}
	if err := p.app.saveServer(context.Background(), input); err == nil {
		t.Fatal("a lost answer was reported as success")
	}
	if err := p.app.saveServer(context.Background(), input); err != nil {
		t.Fatalf("the same invitation did not work again: %v", err)
	}
	connects(t, p, other.URL)
}

func TestServerStaysWhenTheNewOneDoesNotWork(t *testing.T) {
	p, cfg, token := startServerTest(t)
	other, invite := startTestRelay(t, unchanged)
	used := invite()
	if err := p.app.saveServer(context.Background(), serverInput{Server: other.URL, Invite: used}); err != nil {
		t.Fatal(err)
	}
	if err := config.SetServer(p.path, cfg.Relay.URL, cfg.Relay.TokenFile); err != nil {
		t.Fatal(err)
	}
	second, _, _ := startServerTest(t) // Another computer, with an invitation that is spent.
	var sent credentials
	website := httptest.NewServer(sent.wrap(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("{}")) })))
	defer website.Close()
	for _, test := range []struct {
		name, message string
		on            permissionTest
		input         serverInput
	}{
		{"nothing entered", "enter the server address", p, serverInput{}},
		{"same address", "already your server", p, serverInput{Server: cfg.Relay.URL + "/"}},
		{"another server without an invitation", "does not know this computer", p, serverInput{Server: other.URL}},
		{"spent invitation", "already been used", second, serverInput{Server: other.URL, Invite: used}},
		{"some website", "no Team Relay server", p, serverInput{Server: website.URL}},
		{"no encryption on the internet", "HTTPS", p, serverInput{Server: "http://relay.example.test"}},
	} {
		t.Run(test.name, func(t *testing.T) {
			before, _ := os.ReadFile(test.on.path)
			if err := test.on.app.saveServer(context.Background(), test.input); err == nil || !strings.Contains(err.Error(), test.message) {
				t.Fatalf("error = %v; want %q", err, test.message)
			}
			if after, _ := os.ReadFile(test.on.path); string(before) != string(after) {
				t.Fatal("the config was changed")
			}
		})
	}
	sent.mustNotInclude(t, token)
}

func TestServerStaysWhileATeammateRequestRuns(t *testing.T) {
	p, cfg, _ := startServerTest(t)
	other, invite := startTestRelay(t, unchanged)
	status := http.StatusLocked
	slowReceiver(t, &p.app, &status)
	if err := p.app.saveServer(context.Background(), serverInput{Server: other.URL, Invite: invite()}); err == nil || !strings.Contains(err.Error(), "working on a teammate") {
		t.Fatalf("error = %v", err)
	}
	connects(t, p, cfg.Relay.URL)
}
