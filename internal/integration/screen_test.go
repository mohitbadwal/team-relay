package integration_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/alicebob/miniredis/v2"
	"github.com/mohitbadwal/team-relay/internal/auth"
	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/collaboration"
	"github.com/mohitbadwal/team-relay/internal/protocol"
	"github.com/mohitbadwal/team-relay/internal/server"
	"github.com/mohitbadwal/team-relay/internal/store"
	"github.com/redis/go-redis/v9"
)

// The relay sits behind an HTTP/2-capable HTTPS proxy, as it does in a
// deployment, so this also covers the WebSocket upgrade through one.
func TestScreenShareThroughHTTPSRelay(t *testing.T) {
	t.Parallel()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	rdb := redis.NewClient(&redis.Options{Addr: miniredis.RunT(t).Addr()})
	t.Cleanup(func() { _ = rdb.Close() })
	bootstrap, _ := auth.NewToken(auth.TokenBootstrap)
	admin, _ := auth.NewToken(auth.TokenAdmin)
	collab, hub := collaboration.NewRedisStore(rdb), collaboration.NewHub()
	handler := server.NewHandler(store.NewRedis(rdb), server.Config{BootstrapToken: bootstrap, RevocationEvicter: collaboration.NewRevocationEvicter(collab, hub)}, nil)
	mux := http.NewServeMux()
	handler.RegisterRoutes(mux)
	collaboration.NewHandler(collab, handler.AuthenticateRequest, hub, nil).RegisterRoutes(mux)
	backend := httptest.NewServer(server.LimitFailedSignIns(server.WithSecurityHeaders(mux)))
	t.Cleanup(backend.Close)
	target, _ := url.Parse(backend.URL)
	relay := httptest.NewUnstartedServer(httputil.NewSingleHostReverseProxy(target))
	relay.EnableHTTP2 = true
	relay.StartTLS()
	t.Cleanup(relay.Close)

	doJSON(t, relay.Client(), http.MethodPost, relay.URL+"/v1/bootstrap", bootstrap, map[string]any{
		"organization_name": "Screen Test", "admin_display_name": "Admin", "admin_email": "admin@example.test",
		"admin_token_hash": auth.Hash(admin), "idempotency_key": "tr_bootstrap_" + strings.Repeat("b", 64),
	}, http.StatusCreated, nil)
	join := func(name string) (*client.Client, enrolledDevice) {
		device := enrollDevice(t, relay, admin, name, strings.ToLower(name)+"@example.test", name, "claude-code")
		c, err := client.New(relay.URL, device.token, relay.Client())
		if err != nil {
			t.Fatal(err)
		}
		if _, err := c.Heartbeat(ctx, protocol.AgentHeartbeat{DisplayName: name, Availability: protocol.AvailabilityAvailable, AcceptingRequests: true,
			Runtime: protocol.RuntimeDescriptor{ID: "claude-code", DisplayName: "Claude"}, PermissionMode: protocol.PermissionReadOnly, Capabilities: []string{protocol.CapabilityPersonReply}}); err != nil {
			t.Fatal(err)
		}
		return c, device
	}
	sharer, _ := join("Sharer")
	viewer, viewerDevice := join("Viewer")
	outsider, _ := join("Outsider")
	invite := func(key, prompt string, person bool) string {
		request, err := sharer.CreateRequest(ctx, protocol.CreateRequest{TargetAgentID: viewerDevice.agentID, Title: "Screen share", Prompt: prompt, RequiresPerson: person, ExpiresInSeconds: 600, IdempotencyKey: key})
		if err != nil {
			t.Fatal(err)
		}
		return request.RequestID
	}
	refused := func(c *client.Client, id, why string) {
		t.Helper()
		if conn, err := c.ScreenTunnel(ctx, id); err == nil {
			conn.Close()
			t.Fatalf("opened a stream: %s", why)
		}
	}
	open := func(c *client.Client, id string) net.Conn {
		t.Helper()
		conn, err := c.ScreenTunnel(ctx, id)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = conn.Close() })
		return conn
	}
	ends := func(conn net.Conn, why string) {
		t.Helper()
		closed := make(chan struct{})
		go func() { _, _ = io.Copy(io.Discard, conn); close(closed) }()
		select {
		case <-closed:
		case <-time.After(5 * time.Second):
			t.Fatalf("stream stayed open: %s", why)
		}
	}

	refused(sharer, invite("plain", "an ordinary message", true), "not a screen invitation")
	refused(sharer, invite("agent", protocol.ScreenInvitePrefix+"x", false), "not addressed to a person")

	id := invite("first", protocol.ScreenInvitePrefix+"x", true)
	refused(outsider, id, "same team, not invited")
	host := open(sharer, id)
	refused(sharer, id, "second connection for one side")
	guest := open(viewer, id)
	refused(viewer, id, "second viewer")

	// Large enough to need many frames in each direction at once.
	exchange := func(to, from net.Conn) error {
		sent := make([]byte, 3<<20)
		_, _ = rand.Read(sent)
		go func() { _, _ = to.Write(sent) }()
		got := make([]byte, len(sent))
		if _, err := io.ReadFull(from, got); err != nil {
			return err
		}
		if !bytes.Equal(sent, got) {
			t.Error("bytes changed on the way")
		}
		return nil
	}
	back := make(chan error, 1)
	go func() { back <- exchange(guest, host) }()
	if err := exchange(host, guest); err != nil {
		t.Fatal(err)
	}
	if err := <-back; err != nil {
		t.Fatal(err)
	}
	_ = guest.Close()
	ends(host, "viewer left")

	id = invite("second", protocol.ScreenInvitePrefix+"y", true)
	host, guest = open(sharer, id), open(viewer, id)
	if _, err := guest.Write([]byte("hi")); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(host, make([]byte, 2)); err != nil {
		t.Fatal(err)
	}
	doJSON(t, relay.Client(), http.MethodDelete, relay.URL+"/v1/admin/devices/"+viewerDevice.deviceID, admin, nil, http.StatusNoContent, nil)
	ends(host, "viewer's device was revoked")
	ends(guest, "own device was revoked")
	refused(viewer, id, "revoked device")
}

func TestScreenShareNeverUsesPlainHTTPOnANetwork(t *testing.T) {
	t.Parallel()
	c, err := client.New("http://192.168.1.4:8080", "token", nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.ScreenTunnel(context.Background(), "req_1"); err == nil || !strings.Contains(err.Error(), "HTTPS") {
		t.Fatalf("error = %v", err)
	}
}
