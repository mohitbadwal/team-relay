package collaboration

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/mohitbadwal/team-relay/internal/auth"
)

func TestPhoneLink(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	hub := NewHub()
	handler := NewHandler(nil, func(r *http.Request) (auth.Principal, error) {
		return auth.Principal{OrganizationID: "org", MemberID: "m", DeviceID: "d", AgentID: r.Header.Get("Agent"), TokenKind: auth.TokenDevice}, nil
	}, hub, nil)
	mux := http.NewServeMux()
	handler.RegisterRoutes(mux)
	relay := httptest.NewServer(mux)
	defer relay.Close()
	sum := sha256.Sum256([]byte("secret"))
	link := hex.EncodeToString(sum[:])
	dial := func(side string, header http.Header) (*websocket.Conn, int) {
		conn, response, err := websocket.Dial(ctx, relay.URL+"/v1/phone-links/"+link+"/"+side, &websocket.DialOptions{HTTPHeader: header})
		if err != nil {
			if response == nil {
				t.Fatal(err)
			}
			return nil, response.StatusCode
		}
		return conn, response.StatusCode
	}
	mac := func(agent string) (*websocket.Conn, int) { return dial("mac", http.Header{"Agent": {agent}}) }
	phone := func(secret string) (*websocket.Conn, int) {
		return dial("phone", http.Header{"Authorization": {"Bearer " + secret}})
	}
	ready := func() {
		for ; ctx.Err() == nil; time.Sleep(time.Millisecond) {
			handler.phones.mu.Lock()
			waiting := handler.phones.waiting[link]
			attached := waiting != nil && waiting.sides[1] != nil
			handler.phones.mu.Unlock()
			if attached {
				return
			}
		}
	}

	if _, status := phone("secret"); status != http.StatusNotFound {
		t.Fatalf("a phone without its Mac got %d", status)
	}
	earlier, _ := mac("a")
	ready()
	if _, status := mac("b"); status != http.StatusConflict {
		t.Fatalf("another device waited on the same link: %d", status)
	}
	if _, status := phone(link); status != http.StatusNotFound { // What the Mac and the relay know.
		t.Fatalf("the link opened itself: %d", status)
	}
	waiting, _ := mac("a") // After sleep, while the relay still holds the old one.
	if _, _, err := earlier.Read(ctx); err == nil {
		t.Fatal("the earlier connection stayed")
	}
	ready()
	from, status := phone("secret")
	if from == nil {
		t.Fatalf("phone could not connect: %d", status)
	}
	a, b := websocket.NetConn(ctx, from, websocket.MessageBinary), websocket.NetConn(ctx, waiting, websocket.MessageBinary)
	for _, side := range [][2]io.ReadWriter{{a, b}, {b, a}} {
		if _, err := side[0].Write([]byte("hello")); err != nil {
			t.Fatal(err)
		}
		got := make([]byte, 5)
		if _, err := io.ReadFull(side[1], got); err != nil || string(got) != "hello" {
			t.Fatalf("got %q, %v", got, err)
		}
	}
	if _, status := phone("secret"); status != http.StatusNotFound {
		t.Fatalf("two phones shared one connection: %d", status)
	}
	hub.Revoke("org", "a")
	if _, err := a.Read(make([]byte, 1)); err == nil {
		t.Fatal("the phone stayed connected to a revoked Mac")
	}
	for ; ctx.Err() == nil; time.Sleep(time.Millisecond) {
		handler.phones.mu.Lock()
		left := handler.phones.total + len(handler.phones.owned) + len(handler.phones.waiting)
		handler.phones.mu.Unlock()
		if left == 0 {
			return
		}
	}
	t.Fatal("ended connections still count")
}

func TestPhoneLinkLimit(t *testing.T) {
	links := newPhoneLinks()
	for i := range maxPhoneLinksPerAgent {
		if _, err := links.wait(string(rune('a'+i)), "one"); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := links.wait("more", "one"); err == nil {
		t.Fatal("one Mac opened too many links")
	}
	if _, err := links.wait("more", "two"); err != nil {
		t.Fatal(err)
	}
}
