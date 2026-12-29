package client

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

// The requester socket is how this Mac's agents and app reach teammates through
// their own receiver, which then decides how a request travels. It serves only
// what a sender needs. Approvals, replies and grants stay on the control API.
//
// It has no token of its own: like the device token file, it is private to the
// OS user, and a web page cannot reach a Unix socket.

// NewRequester returns a client that asks the receiver of the same enrollment,
// and the relay itself whenever that receiver is not running.
func NewRequester(rawURL, token, stateDir string) (*Client, error) {
	c, err := New(rawURL, token, nil)
	if err != nil {
		return nil, err
	}
	path := c.requesterSocket(stateDir)
	c.http.Transport = &receiverFirst{
		basePath: c.baseURL.Path,
		relay:    c.http.Transport,
		// A kept connection could outlive a receiver restart, and dialing is free.
		receiver: &http.Transport{DisableKeepAlives: true, DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{Timeout: time.Second}).DialContext(ctx, "unix", path)
		}},
	}
	return c, nil
}

// requesterSocket names the socket after the enrollment, so a client can never
// send as another identity whose receiver happens to run on this Mac.
func (c *Client) requesterSocket(stateDir string) string {
	digest := sha256.Sum256([]byte(c.baseURL.String() + "\n" + c.token))
	return filepath.Join(stateDir, "run", hex.EncodeToString(digest[:8])+".sock")
}

type receiverFirst struct {
	basePath        string
	receiver, relay http.RoundTripper
}

func (t *receiverFirst) RoundTrip(req *http.Request) (*http.Response, error) {
	local := req.Clone(req.Context())
	local.URL.Scheme, local.URL.Host, local.Host = "http", "team-relay", ""
	local.URL.Path = strings.TrimPrefix(req.URL.Path, t.basePath)
	local.Header.Del("Authorization") // The receiver has its own.
	if req.GetBody != nil {
		body, err := req.GetBody()
		if err != nil {
			return nil, err
		}
		local.Body = body
	}
	resp, err := t.receiver.RoundTrip(local)
	if notConnected(err) {
		return t.relay.RoundTrip(req) // Nothing was handed to the receiver.
	}
	if req.Body != nil {
		_ = req.Body.Close()
	}
	return resp, err
}

func notConnected(err error) bool {
	var network *net.OpError
	return errors.As(err, &network) && network.Op == "dial"
}

// ServeRequester forwards this device's own requests until ctx ends. busy
// reports a running teammate request: like the control API, the socket then
// refuses to show what other teammates sent.
func (c *Client) ServeRequester(ctx context.Context, stateDir string, busy func() bool) error {
	path := c.requesterSocket(stateDir)
	if err := privatefs.EnsureDirectory(filepath.Dir(path)); err != nil {
		return err
	}
	if conn, err := net.DialTimeout("unix", path, time.Second); err == nil {
		_ = conn.Close()
		return errors.New("another receiver already serves this enrollment")
	}
	_ = os.Remove(path) // Left behind by a crash: nobody answered on it.
	listener, err := net.Listen("unix", path)
	if err != nil {
		return fmt.Errorf("listen for this device's requests: %w", err)
	}
	if err := os.Chmod(path, 0o600); err != nil {
		_ = listener.Close()
		return err
	}
	server := &http.Server{Handler: c.requesterHandler(busy), ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second}
	stop := context.AfterFunc(ctx, func() { _ = server.Close() })
	defer stop()
	if err := server.Serve(listener); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func (c *Client) requesterHandler(busy func() bool) http.Handler {
	fail := func(w http.ResponseWriter, status int, code, message string) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_ = json.NewEncoder(w).Encode(protocol.ErrorResponse{Error: message, Code: code})
	}
	relay := &httputil.ReverseProxy{
		Transport: c.http.Transport,
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(c.baseURL)
			r.Out.Header.Set("Authorization", "Bearer "+c.token)
		},
		ErrorHandler: func(w http.ResponseWriter, _ *http.Request, err error) {
			if notConnected(err) {
				fail(w, http.StatusBadGateway, "relay_unreachable", "the Team Relay server cannot be reached, so nothing was sent")
				return
			}
			fail(w, http.StatusBadGateway, "relay_failed", "the Team Relay server did not answer")
		},
	}
	private := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if busy() {
			fail(w, http.StatusLocked, "receiver_busy", "messages from teammates cannot be read while a teammate's request is running on this device; try again when it ends")
			return
		}
		relay.ServeHTTP(w, r)
	})
	mux := http.NewServeMux()
	mux.Handle("GET /v1/agents", relay)
	mux.Handle("POST /v1/peer-requests", relay)
	mux.Handle("GET /v1/peer-requests/{request_id}", relay)
	mux.Handle("POST /v1/peer-requests/{request_id}/cancel", relay)
	mux.Handle("GET /v1/artifacts/{artifact_id}", relay)
	mux.Handle("GET /v1/inbox", private)
	mux.Handle("GET /v1/peer-requests/{request_id}/proposal", private)
	return mux
}
