package collaboration

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"math"
	"net"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

// A phone is a remote for its person's own Mac. The Mac keeps one connection
// waiting here for each of its phones, and the phone is joined to it. They run
// their own TLS inside, so the relay copies bytes it cannot read.
//
// Nothing is stored. A link is the SHA-256 of a secret that only the phone has:
// the Mac can wait on it but not use it, and a phone is removed when its Mac stops
// waiting.
const (
	maxPhoneLinksPerAgent = 24 // Waiting and open: four for each of five phones and for a new one.
	maxPhoneLinks         = 4096
	maxPhoneBytes         = int64(1 << 30)
	maxPhoneDuration      = 24 * time.Hour
	phonePingInterval     = 2 * time.Minute  // Each one wakes the phone's radio. Its Mac ends an old connection when it comes back.
	maxPhoneSilence       = 10 * time.Second // Until its first byte.
)

var phoneLinkName = regexp.MustCompile(`^[0-9a-f]{64}$`)

type phoneLink struct {
	*screenShare
	name string
}

type phoneLinks struct {
	mu      sync.Mutex
	waiting map[string]*phoneLink
	owned   map[string]int
	total   int
}

func newPhoneLinks() phoneLinks {
	return phoneLinks{waiting: make(map[string]*phoneLink), owned: make(map[string]int)}
}

// wait takes the place of an earlier connection of the same Mac, which may have
// slept without closing it.
func (p *phoneLinks) wait(name, owner string) (*phoneLink, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if earlier := p.waiting[name]; earlier != nil {
		if earlier.owner != owner {
			return nil, fmt.Errorf("%w: another device waits on this link", ErrConflict)
		}
		delete(p.waiting, name)
		earlier.close()
	}
	if p.total >= maxPhoneLinks || p.owned[owner] >= maxPhoneLinksPerAgent {
		return nil, fmt.Errorf("%w: too many phone connections are open", ErrConflict)
	}
	link := &phoneLink{&screenShare{owner: owner, paired: make(chan struct{}), done: make(chan struct{})}, name}
	p.waiting[name] = link
	p.owned[owner]++
	p.total++
	return link, nil
}

// take hands a waiting Mac to one phone. The Mac waits again with a new connection.
func (p *phoneLinks) take(name string) *phoneLink {
	p.mu.Lock()
	defer p.mu.Unlock()
	link := p.waiting[name]
	if link == nil || link.sides[1] == nil { // Or the Mac is only just connecting.
		return nil
	}
	delete(p.waiting, name)
	return link
}

func (p *phoneLinks) attach(link *phoneLink, side int, conn net.Conn) {
	p.mu.Lock()
	defer p.mu.Unlock()
	link.sides[side] = conn
	if link.sides[1-side] != nil {
		close(link.paired)
	}
}

func (p *phoneLinks) end(link *phoneLink) {
	link.close()
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.waiting[link.name] == link {
		delete(p.waiting, link.name)
	}
	if p.owned[link.owner]--; p.owned[link.owner] <= 0 {
		delete(p.owned, link.owner)
	}
	p.total--
}

func (h *Handler) phoneLinkMac(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.principal(w, r)
	if !ok {
		return
	}
	name := r.PathValue("link")
	if principal.AgentID == "" || !phoneLinkName.MatchString(name) {
		writeError(w, http.StatusBadRequest, "invalid_request", "a phone link needs a device and a SHA-256")
		return
	}
	link, err := h.phones.wait(name, principal.OrganizationID+"\x00"+principal.AgentID)
	if err != nil {
		h.writeStoreError(w, err)
		return
	}
	defer h.phones.end(link)

	// Revoking the Mac closes this channel, and with it the phone's connection.
	events, unsubscribe := h.hub.Subscribe(principal.OrganizationID, principal.AgentID)
	defer unsubscribe()
	go func() {
		for range events {
		}
		link.close()
	}()
	h.phonePipe(w, r, link, 1)
}

func (h *Handler) phoneLinkPhone(w http.ResponseWriter, r *http.Request) {
	secret, found := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	sum := sha256.Sum256([]byte(secret))
	// Not found also when the secret is wrong, so that nobody learns which links exist.
	var link *phoneLink
	if found && hex.EncodeToString(sum[:]) == r.PathValue("link") {
		link = h.phones.take(r.PathValue("link"))
	}
	if link == nil {
		writeError(w, http.StatusNotFound, "mac_away", "the Mac is not connected, or this phone was removed")
		return
	}
	defer link.close()
	// A Mac offers its next connection when this one is used, so a silent one would block it.
	silent := time.AfterFunc(maxPhoneSilence, func() {
		if link.bytes.Load() == 0 {
			link.close()
		}
	})
	defer silent.Stop()
	h.phonePipe(w, r, link, 0)
}

func (h *Handler) phonePipe(w http.ResponseWriter, r *http.Request, link *phoneLink, side int) {
	socket, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	ping := screenPingInterval
	if side == 0 {
		ping = phonePingInterval
	}
	pipe(socket, link.screenShare, side, func(conn net.Conn) { h.phones.attach(link, side, conn) },
		pipeLimits{bytes: maxPhoneBytes, duration: maxPhoneDuration, alone: math.MaxInt64, buffer: 16 << 10, ping: ping})
}
