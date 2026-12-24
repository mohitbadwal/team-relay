package collaboration

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/mohitbadwal/team-relay/internal/auth"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

// Screen sharing between Macs that cannot reach each other directly. The relay
// joins exactly the requester and target of one live invitation and copies
// opaque bytes between them. The Macs run their own TLS inside this stream.
const (
	maxScreenShares         = 32
	maxScreenSharesPerAgent = 2
	maxScreenBytes          = int64(8 << 30)
	maxScreenDuration       = 2 * time.Hour
	screenPingInterval      = 25 * time.Second
)

type screenShare struct {
	owner  string
	sides  [2]net.Conn // Requester, target.
	taken  [2]bool
	paired chan struct{}
	done   chan struct{}
	once   sync.Once
	bytes  atomic.Int64
}

func (s *screenShare) close() { s.once.Do(func() { close(s.done) }) }

type screenShares struct {
	mu       sync.Mutex
	active   map[string]*screenShare
	maxBytes int64
}

func newScreenShares() screenShares {
	return screenShares{active: make(map[string]*screenShare), maxBytes: maxScreenBytes}
}

func (s *screenShares) join(key, owner string, side int) (*screenShare, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	share := s.active[key]
	if share == nil {
		owned := 0
		for _, other := range s.active {
			if other.owner == owner {
				owned++
			}
		}
		if len(s.active) >= maxScreenShares || owned >= maxScreenSharesPerAgent {
			return nil, fmt.Errorf("%w: too many screen shares are open", ErrConflict)
		}
		share = &screenShare{owner: owner, paired: make(chan struct{}), done: make(chan struct{})}
		s.active[key] = share
	}
	if share.taken[side] {
		return nil, fmt.Errorf("%w: this device already joined the screen share", ErrConflict)
	}
	share.taken[side] = true
	return share, nil
}

func (s *screenShares) attach(share *screenShare, side int, conn net.Conn) {
	s.mu.Lock()
	defer s.mu.Unlock()
	share.sides[side] = conn
	if share.sides[1-side] != nil {
		close(share.paired)
	}
}

func (s *screenShares) end(key string, share *screenShare) {
	share.close()
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.active[key] == share {
		delete(s.active, key)
	}
}

// ScreenShare returns a waiting screen-share invitation to either of its two
// devices. Any other request cannot be used to open a stream.
func (s *RedisStore) ScreenShare(ctx context.Context, principal auth.Principal, requestID string) (protocol.Request, error) {
	request, err := s.GetRequest(ctx, principal, requestID)
	if err != nil {
		return protocol.Request{}, err
	}
	if !request.RequiresPerson || !strings.HasPrefix(request.PromptPreview, protocol.ScreenInvitePrefix) ||
		request.Status != protocol.StatusAwaitingApproval || !s.now().UTC().Before(request.ExpiresAt) {
		return protocol.Request{}, fmt.Errorf("%w: not a waiting screen-share invitation", ErrConflict)
	}
	return request, nil
}

func (h *Handler) screen(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.principal(w, r)
	if !ok {
		return
	}
	request, err := h.store.ScreenShare(r.Context(), principal, r.PathValue("request_id"))
	if err != nil {
		h.writeStoreError(w, err)
		return
	}
	side := 0
	if principal.AgentID == request.TargetAgentID {
		side = 1
	}
	key := principal.OrganizationID + "\x00" + request.RequestID
	share, err := h.screens.join(key, request.RequesterAgentID, side)
	if err != nil {
		h.writeStoreError(w, err)
		return
	}
	defer h.screens.end(key, share)

	// Revoking a device closes this channel, which ends its share at once.
	// Drain it: the hub drops a subscriber that stops reading.
	events, unsubscribe := h.hub.Subscribe(principal.OrganizationID, principal.AgentID)
	defer unsubscribe()
	go func() {
		for range events {
		}
		share.close()
	}()

	socket, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer socket.CloseNow()
	ctx, cancel := context.WithTimeout(context.Background(), maxScreenDuration)
	defer cancel()
	conn := websocket.NetConn(ctx, socket, websocket.MessageBinary)
	go func() { // Reads and writes on conn stop as soon as either side ends.
		defer cancel()
		expiry := time.NewTimer(request.ExpiresAt.Sub(h.store.now()))
		defer expiry.Stop()
		ping := time.NewTicker(screenPingInterval)
		defer ping.Stop()
		for {
			select {
			case <-share.done:
				return
			case <-ctx.Done():
				return
			case <-expiry.C:
				select {
				case <-share.paired:
				default:
					return
				}
			case <-ping.C:
				pingCtx, stop := context.WithTimeout(ctx, screenPingInterval)
				err := socket.Ping(pingCtx)
				stop()
				if err != nil {
					return
				}
			}
		}
	}()
	h.screens.attach(share, side, conn)

	buffer := make([]byte, 64<<10)
	for {
		count, readErr := conn.Read(buffer)
		if count > 0 {
			select {
			case <-share.paired:
			case <-share.done:
				return
			case <-ctx.Done():
				return
			}
			if share.bytes.Add(int64(count)) > h.screens.maxBytes {
				h.logger.Warn("screen share reached its data limit", "request_id", request.RequestID)
				return
			}
			if _, err := share.sides[1-side].Write(buffer[:count]); err != nil {
				return
			}
		}
		if readErr != nil {
			return
		}
	}
}
