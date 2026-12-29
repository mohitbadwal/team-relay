package desktop

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/alicebob/miniredis/v2"
	"github.com/mohitbadwal/team-relay/internal/auth"
	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/collaboration"
	"github.com/mohitbadwal/team-relay/internal/config"
	"github.com/mohitbadwal/team-relay/internal/lifecycle"
	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
	"github.com/mohitbadwal/team-relay/internal/server"
	"github.com/mohitbadwal/team-relay/internal/store"
	"github.com/redis/go-redis/v9"
)

// The test binary stands in for team-relay-agent when a test asks for it.
func TestMain(m *testing.M) {
	if result := os.Getenv("PERMISSION_TEST_DOCTOR"); result != "" && slices.Contains(os.Args, "doctor") {
		if result != "ok" {
			fmt.Println("the agent is not signed in")
			os.Exit(1)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

type permissionTest struct {
	app   app
	relay *client.Client
	path  string
}

// startTestRelay returns a relay, its handler, and a way to invite someone.
func startTestRelay(t *testing.T, wrap func(http.Handler) http.Handler) (*httptest.Server, func() string) {
	t.Helper()
	rdb := redis.NewClient(&redis.Options{Addr: miniredis.RunT(t).Addr()})
	t.Cleanup(func() { _ = rdb.Close() })
	bootstrap, _ := auth.NewToken(auth.TokenBootstrap)
	admin, _ := auth.NewToken(auth.TokenAdmin)
	collab, hub := collaboration.NewRedisStore(rdb), collaboration.NewHub()
	handler := server.NewHandler(store.NewRedis(rdb), server.Config{BootstrapToken: bootstrap, RevocationEvicter: collaboration.NewRevocationEvicter(collab, hub)}, nil)
	mux := http.NewServeMux()
	handler.RegisterRoutes(mux)
	collaboration.NewHandler(collab, handler.AuthenticateRequest, hub, nil).RegisterRoutes(mux)
	relay := httptest.NewServer(wrap(mux))
	t.Cleanup(relay.Close)
	postTo(t, relay.URL+"/v1/bootstrap", bootstrap, map[string]any{"organization_name": "Test", "admin_display_name": "Admin", "admin_email": "admin@example.test", "admin_token_hash": auth.Hash(admin), "idempotency_key": "tr_bootstrap_" + strings.Repeat("a", 64)})
	return relay, func() string {
		return postTo(t, relay.URL+"/v1/admin/invites", admin, map[string]any{"display_name": "Alice", "expires_in_seconds": 600})["invite_token"].(string)
	}
}

func postTo(t *testing.T, url, token string, input map[string]any) map[string]any {
	t.Helper()
	payload, _ := json.Marshal(input)
	request, _ := http.NewRequest(http.MethodPost, url, bytes.NewReader(payload))
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("Content-Type", "application/json")
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	var output map[string]any
	if err := json.NewDecoder(response.Body).Decode(&output); err != nil || response.StatusCode != http.StatusCreated {
		t.Fatalf("%s = %d %v %v", url, response.StatusCode, output, err)
	}
	return output
}

func startPermissionTest(t *testing.T, runtimeID, mode string, wrap func(http.Handler) http.Handler) permissionTest {
	t.Helper()
	relay, invite := startTestRelay(t, wrap)
	device, _ := auth.NewToken(auth.TokenDevice)
	postTo(t, relay.URL+"/v1/enroll", invite(), map[string]any{"device_name": "Laptop", "runtime": runtimeID, "permission_profile": mode, "device_token_hash": auth.Hash(device), "idempotency_key": "tr_enroll_" + strings.Repeat("b", 64)})

	state := filepath.Join(t.TempDir(), "state")
	if err := privatefs.EnsureDirectory(state); err != nil {
		t.Fatal(err)
	}
	path, token := filepath.Join(state, "config.yaml"), filepath.Join(state, "device-token")
	if err := privatefs.WriteNewFile(token, []byte(device), 0o600); err != nil {
		t.Fatal(err)
	}
	text := fmt.Sprintf("version: 1\nrelay:\n    url: %s\n    token_file: %q\nprofiles:\n    default:\n        runtime: %s\n        policy:\n            mode: %s\n", relay.URL, token, runtimeID, mode)
	if err := privatefs.WriteNewFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	own, err := client.New(relay.URL, device, nil)
	if err != nil {
		t.Fatal(err)
	}
	return permissionTest{app: app{settings: lifecycle.ReceiverSettings{ConfigPath: path, StateDir: state, Executable: self}}, relay: own, path: path}
}

// expect checks both sides: the file, and which mode the relay lets connect.
func (p permissionTest) expect(t *testing.T, runtimeID, mode string) {
	t.Helper()
	cfg, err := config.Load(p.path)
	if err != nil || cfg.Profiles["default"].Policy.Mode != mode {
		t.Fatalf("config mode = %q, %v; want %q", cfg.Profiles["default"].Policy.Mode, err, mode)
	}
	for _, claimed := range []protocol.PermissionMode{protocol.PermissionReadOnly, protocol.PermissionGuardedWrite} {
		_, err := p.relay.Heartbeat(context.Background(), protocol.AgentHeartbeat{DisplayName: "Alice", Availability: protocol.AvailabilityAvailable, AcceptingRequests: true, Runtime: protocol.RuntimeDescriptor{ID: runtimeID, DisplayName: "Agent"}, PermissionMode: claimed})
		if (err == nil) != (string(claimed) == mode) {
			t.Fatalf("connecting as %s while the device is %s: %v", claimed, mode, err)
		}
	}
}

func TestPermissionChangesOnTheRelayAndLocallyOrNotAtAll(t *testing.T) {
	same := func(next http.Handler) http.Handler { return next }
	older := func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if strings.HasSuffix(r.URL.Path, "/permission-profile") {
				http.NotFound(w, r)
				return
			}
			next.ServeHTTP(w, r)
		})
	}
	for _, test := range []struct {
		name, runtime, from, to, doctor, message string
		relay                                    func(http.Handler) http.Handler
	}{
		{"to auto", "claude-code", "read_only", "guarded_write", "ok", "", same},
		{"to read-only", "claude-code", "guarded_write", "read_only", "ok", "", same},
		{"agent not ready", "claude-code", "read_only", "guarded_write", "fails", "not signed in", same},
		{"older relay", "claude-code", "read_only", "guarded_write", "ok", "too old", older},
		{"Codex to read-only", "codex", "guarded_write", "read_only", "ok", "Codex cannot", same},
		{"unknown", "claude-code", "read_only", "custom", "ok", "choose", same},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Setenv("PERMISSION_TEST_DOCTOR", test.doctor)
			p := startPermissionTest(t, test.runtime, test.from, test.relay)
			p.expect(t, test.runtime, test.from)
			err := p.app.savePermission(context.Background(), test.to)
			if test.message == "" {
				if err != nil {
					t.Fatal(err)
				}
				p.expect(t, test.runtime, test.to)
				return
			}
			if err == nil || !strings.Contains(err.Error(), test.message) {
				t.Fatalf("error = %v; want %q", err, test.message)
			}
			p.expect(t, test.runtime, test.from)
		})
	}
}

func TestPermissionIsRestoredAfterTheActionTimedOut(t *testing.T) {
	t.Setenv("PERMISSION_TEST_DOCTOR", "ok")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	p := startPermissionTest(t, "claude-code", "read_only", func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			next.ServeHTTP(w, r)
			if r.Method == http.MethodPut {
				cancel() // The relay has changed it, but the action is out of time.
			}
		})
	})
	if err := p.app.savePermission(ctx, "guarded_write"); err == nil {
		t.Fatal("reported success")
	}
	p.expect(t, "claude-code", "read_only")
}

func TestCustomPermissionsStayInTheConfigFile(t *testing.T) {
	p := startPermissionTest(t, "claude-code", "custom", func(next http.Handler) http.Handler { return next })
	before, _ := os.ReadFile(p.path)
	if err := p.app.savePermission(context.Background(), "guarded_write"); err == nil || !strings.Contains(err.Error(), "custom permissions") {
		t.Fatalf("error = %v", err)
	}
	if after, _ := os.ReadFile(p.path); !bytes.Equal(before, after) {
		t.Fatal("changed a custom profile")
	}
}

// slowReceiver answers like the receiver on a computer that is busy with
// something else.
func slowReceiver(t *testing.T, a *app, status *int) {
	t.Helper()
	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		time.Sleep(1500 * time.Millisecond)
		w.WriteHeader(*status)
	}))
	t.Cleanup(control.Close)
	a.settings.ControlAddress = strings.TrimPrefix(control.URL, "http://")
	if err := privatefs.WriteNewFile(filepath.Join(a.settings.StateDir, "control.token"), []byte("local"), 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestBusyComputerIsNotDisconnected(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state")
	if err := privatefs.EnsureDirectory(state); err != nil {
		t.Fatal(err)
	}
	a, status := app{settings: lifecycle.ReceiverSettings{StateDir: state}}, http.StatusOK
	slowReceiver(t, &a, &status)
	if !a.healthy(context.Background()) {
		t.Fatal("a receiver that answers slowly is still running")
	}
	status = http.StatusServiceUnavailable
	if a.healthy(context.Background()) {
		t.Fatal("a receiver that reports a problem is not healthy")
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	a.settings.ControlAddress = listener.Addr().String()
	_ = listener.Close()
	if started := time.Now(); a.healthy(context.Background()) || time.Since(started) > 5*time.Second {
		t.Fatalf("a stopped receiver has to show at once, took %s", time.Since(started))
	}
}

func TestPermissionStaysWhileATeammateRequestRuns(t *testing.T) {
	t.Setenv("PERMISSION_TEST_DOCTOR", "ok")
	p := startPermissionTest(t, "claude-code", "read_only", func(next http.Handler) http.Handler { return next })
	status := http.StatusLocked
	slowReceiver(t, &p.app, &status) // A run keeps the computer busy.
	if err := p.app.savePermission(context.Background(), "guarded_write"); err == nil || !strings.Contains(err.Error(), "working on a teammate") {
		t.Fatalf("error = %v", err)
	}
	p.expect(t, "claude-code", "read_only")
	status = http.StatusOK
	if err := p.app.savePermission(context.Background(), "guarded_write"); err != nil {
		t.Fatal(err)
	}
	p.expect(t, "claude-code", "guarded_write")
}
