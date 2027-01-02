package receiver

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/url"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mohitbadwal/team-relay/internal/protocol"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

// phoneRelay connects a phone with its Mac, and keeps all that passes.
type phoneRelay struct {
	t       *testing.T
	mu      sync.Mutex
	waiting map[string]net.Conn
	passed  bytes.Buffer
}

func (r *phoneRelay) BaseURL() string { return "https://relay.example" }

func (r *phoneRelay) PhoneLink(ctx context.Context, link string) (net.Conn, error) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	defer listener.Close()
	mac, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		return nil, err
	}
	relay, err := listener.Accept()
	if err != nil {
		return nil, err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.waiting[link] = relay
	return mac, nil
}

func (r *phoneRelay) Write(data []byte) (int, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.passed.Write(data)
}

// Read and Write of a phone's connection, as the relay sees it.
type watchedConn struct {
	net.Conn
	relay *phoneRelay
}

func (c watchedConn) Read(data []byte) (int, error) {
	n, err := c.Conn.Read(data)
	_, _ = c.relay.Write(data[:n])
	return n, err
}

func (c watchedConn) Write(data []byte) (int, error) {
	_, _ = c.relay.Write(data)
	return c.Conn.Write(data)
}

type testPhone struct {
	*testing.T
	relay       *phoneRelay
	certificate tls.Certificate
	mac         string // The pinned hash.
	conn        *tls.Conn
	lines       *json.Decoder
}

func newTestPhone(t *testing.T, relay *phoneRelay, pairing PhonePairing) (*testPhone, string) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := url.Parse(pairing.URL)
	if err != nil || parsed.Query().Get("relay") != relay.BaseURL() {
		t.Fatalf("code = %q, %v", pairing.URL, err)
	}
	return &testPhone{T: t, relay: relay, certificate: tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, mac: parsed.Query().Get("mac")}, parsed.Query().Get("secret")
}

func (p *testPhone) connect(secret string) error {
	p.Helper()
	sum := sha256.Sum256([]byte(secret))
	link := hex.EncodeToString(sum[:])
	var conn net.Conn
	waitUntil(p.T, "the Mac waits at the relay", func() bool {
		p.relay.mu.Lock()
		defer p.relay.mu.Unlock()
		conn = p.relay.waiting[link]
		delete(p.relay.waiting, link)
		return conn != nil
	})
	p.Cleanup(func() { _ = conn.Close() })
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	p.conn = tls.Client(watchedConn{conn, p.relay}, &tls.Config{
		MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{p.certificate}, InsecureSkipVerify: true,
		VerifyConnection: func(state tls.ConnectionState) error {
			sum := sha256.Sum256(state.PeerCertificates[0].Raw)
			if base64.RawURLEncoding.EncodeToString(sum[:]) != p.mac {
				return errors.New("this is another Mac")
			}
			return nil
		},
	})
	p.lines = json.NewDecoder(p.conn)
	return p.conn.Handshake()
}

func (p *testPhone) ask(message string) map[string]json.RawMessage {
	p.Helper()
	if _, err := io.WriteString(p.conn, message+"\n"); err != nil {
		p.Fatal(err)
	}
	for {
		got := p.next()
		if got["state"] == nil {
			return got
		}
	}
}

func (p *testPhone) next() map[string]json.RawMessage {
	p.Helper()
	var got map[string]json.RawMessage
	if err := p.lines.Decode(&got); err != nil {
		p.Fatal(err)
	}
	return got
}

func waitUntil(t *testing.T, what string, done func() bool) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); !done(); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("timed out: %s", what)
		}
	}
}

// pairPhone goes through the whole pairing and returns the phone's own secret.
func pairPhone(t *testing.T, relay *phoneRelay, phones *Phones) (*testPhone, string) {
	t.Helper()
	var pairing PhonePairing
	waitUntil(t, "the receiver runs", func() bool {
		var err error
		pairing, err = phones.Pair()
		return err == nil
	})
	phone, secret := newTestPhone(t, relay, pairing)
	if err := phone.connect(secret); err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(phone.conn, `{"id":1,"do":"pair","name":" Pixel\n9 "}`+"\n"); err != nil {
		t.Fatal(err)
	}
	var code string
	waitUntil(t, "the Mac shows the phone", func() bool {
		_, shown := phones.List()
		if shown != nil && shown.Code != "" {
			code = shown.Code
			if shown.Name != "Pixel9" {
				t.Fatalf("name = %q", shown.Name)
			}
		}
		return code != ""
	})

	// The code is what the phone computes from its own side.
	mac, _ := base64.RawURLEncoding.DecodeString(phone.mac)
	own, link := sha256.Sum256(phone.certificate.Certificate[0]), sha256.Sum256([]byte(secret))
	sum := sha256.Sum256([]byte("team-relay phone code\n" + hex.EncodeToString(mac) + "\n" + hex.EncodeToString(own[:]) + "\n" + hex.EncodeToString(link[:])))
	number := new(big.Int).SetBytes(sum[:8])
	if want := number.Mod(number, big.NewInt(1e6)).String(); strings.TrimLeft(code, "0") != strings.TrimLeft(want, "0") || len(code) != 6 {
		t.Fatalf("the Mac shows %s and the phone %s", code, want)
	}

	// Another phone that saw the same code comes too late, and cannot be confirmed.
	late, _ := newTestPhone(t, relay, pairing)
	if err := late.connect(secret); err != nil {
		t.Fatal(err)
	}
	if got := late.ask(`{"id":1,"do":"pair","name":"Late"}`); got["error"] == nil || got["secret"] != nil {
		t.Fatalf("a second phone got %s", got)
	}
	if _, err := phones.Confirm("nothing"); err == nil {
		t.Fatal("a wrong code was confirmed")
	}
	added, err := phones.Confirm(code)
	if err != nil || added.Name != "Pixel9" {
		t.Fatalf("confirm = %+v, %v", added, err)
	}
	var kept string
	if err := json.Unmarshal(phone.next()["secret"], &kept); err != nil || kept == secret || kept == "" {
		t.Fatalf("the phone got %q, %v", kept, err)
	}
	if _, err := io.WriteString(phone.conn, `{"id":2,"do":"paired"}`+"\n"); err != nil {
		t.Fatal(err)
	}
	_ = phone.conn.Close()
	return phone, kept
}

func TestPhonePairsReadsAndIsRemoved(t *testing.T) {
	relay := &phoneRelay{t: t, waiting: map[string]net.Conn{}}
	r := newParallelReceiver(t, relayruntime.PolicyReadOnly, parallelRequest("first", "conv_1", "alice"))
	r.arrive("first")
	first, _ := r.pending.Get("first")
	notice, _ := json.Marshal(first.Notice)
	if err := json.Unmarshal(notice, &r.relay.proposal); err != nil {
		t.Fatal(err)
	}
	r.relay.proposal.Prompt = r.relay.payloads["first"].Prompt
	invite := executionNotice(r.relay.payloads["first"], protocol.StatusAwaitingApproval)
	invite.RequestID, invite.PromptPreview = "screen", protocol.ScreenInvitePrefix+"key-of-the-screen"
	if err := r.service.pending.Upsert(invite); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(t.TempDir(), "state")
	phones, err := newPhones(dir, relay, r.service.servePhone, slog.New(slog.DiscardHandler))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { phones.run(ctx); close(done) }()
	phone, secret := pairPhone(t, relay, phones)

	if err := phone.connect(secret); err != nil {
		t.Fatal(err)
	}
	var state phoneState
	if err := json.Unmarshal(phone.next()["state"], &state); err != nil {
		t.Fatal(err)
	}
	if len(state.Requests) != 2 {
		t.Fatalf("state = %+v", state)
	}
	for _, request := range state.Requests {
		if request.Screen != (request.Notice.RequestID == "screen") || request.Screen && request.Notice.PromptPreview != "" {
			t.Fatalf("the phone got the key to a screen: %+v", request)
		}
	}
	if got := phone.ask(`{"id":2,"do":"request","request_id":"screen"}`); got["error"] == nil || string(got["id"]) != "2" {
		t.Fatalf("a phone opened a screen: %s", got)
	}
	if got := phone.ask(`{"id":3,"do":"request","request_id":"first"}`); got["value"] == nil {
		t.Fatalf("a phone could not read a request: %s", got)
	}
	if got := phone.ask(`{"id":4,"do":"allow-once","request_id":"first"}`); got["error"] == nil {
		t.Fatalf("a phone could allow: %s", got)
	}
	if err := r.service.pending.Remove("screen"); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(phone.next()["state"], &state); err != nil || len(state.Requests) != 1 {
		t.Fatalf("the phone did not see the change: %+v, %v", state, err)
	}
	relay.mu.Lock()
	passed := relay.passed.String()
	relay.mu.Unlock()
	for _, private := range []string{secret, "Pixel", `"requests"`, "conv_1"} {
		if strings.Contains(passed, private) {
			t.Fatalf("the relay could read %q", private)
		}
	}

	// It stays after a restart, also of its key.
	cancel()
	<-done
	if phones, err = newPhones(dir, relay, r.service.servePhone, slog.New(slog.DiscardHandler)); err != nil {
		t.Fatal(err)
	}
	ctx, cancel = context.WithCancel(context.Background())
	done = make(chan struct{})
	go func() { phones.run(ctx); close(done) }()
	defer func() { cancel(); <-done }()
	relay.mu.Lock()
	clear(relay.waiting)
	relay.mu.Unlock()
	if err := phone.connect(secret); err != nil {
		t.Fatal(err)
	}
	phone.next()
	again := *phone // Back from another network, before anyone noticed that the first one ended.
	if err := again.connect(secret); err != nil {
		t.Fatal(err)
	}
	again.next()
	for {
		var got map[string]json.RawMessage
		if err := phone.lines.Decode(&got); err != nil {
			break
		}
	}
	phone = &again

	// Who knows its secret, as the relay does, still is not this phone.
	other, _ := newTestPhone(t, relay, PhonePairing{URL: "teamrelay://pair?" + url.Values{"relay": {relay.BaseURL()}, "mac": {phone.mac}}.Encode()})
	if err := other.connect(secret); err == nil {
		if err := other.lines.Decode(&struct{}{}); err == nil {
			t.Fatal("another phone got in")
		}
	}

	list, _ := phones.List()
	if len(list) != 1 || !list[0].Connected {
		t.Fatalf("phones = %+v", list)
	}
	if err := phones.Remove(list[0].ID); err != nil {
		t.Fatal(err)
	}
	for {
		var got map[string]json.RawMessage
		if err := phone.lines.Decode(&got); err != nil {
			if errors.Is(err, context.DeadlineExceeded) || strings.Contains(err.Error(), "timeout") {
				t.Fatal("a removed phone stayed connected")
			}
			break
		}
	}
	if list, _ := phones.List(); len(list) != 0 {
		t.Fatalf("phones = %+v", list)
	}
}

func TestPhoneRefusesAnotherMac(t *testing.T) {
	relay := &phoneRelay{t: t, waiting: map[string]net.Conn{}}
	phones, err := newPhones(filepath.Join(t.TempDir(), "state"), relay, nil, slog.New(slog.DiscardHandler))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { phones.run(ctx); close(done) }()
	defer func() { cancel(); <-done }()
	var pairing PhonePairing
	waitUntil(t, "the receiver runs", func() bool { pairing, err = phones.Pair(); return err == nil })
	phone, secret := newTestPhone(t, relay, pairing)
	phone.mac = base64.RawURLEncoding.EncodeToString(make([]byte, 32))
	if err := phone.connect(secret); err == nil {
		t.Fatal("the phone trusted a Mac that its code does not name")
	}
	phones.Cancel()
	if _, shown := phones.List(); shown != nil {
		t.Fatal("the code stayed")
	}
}

func TestPhoneThatNeverGotItsSecretIsNotListed(t *testing.T) {
	relay := &phoneRelay{t: t, waiting: map[string]net.Conn{}}
	phones, err := newPhones(filepath.Join(t.TempDir(), "state"), relay, nil, slog.New(slog.DiscardHandler))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { phones.run(ctx); close(done) }()
	defer func() { cancel(); <-done }()
	var pairing PhonePairing
	waitUntil(t, "the receiver runs", func() bool { pairing, err = phones.Pair(); return err == nil })
	phone, secret := newTestPhone(t, relay, pairing)
	if err := phone.connect(secret); err != nil {
		t.Fatal(err)
	}
	_, _ = io.WriteString(phone.conn, `{"id":1,"do":"pair","name":"Pixel"}`+"\n")
	waitUntil(t, "the Mac shows the phone", func() bool { _, pairing := phones.List(); return pairing != nil && pairing.Code != "" })
	_, shown := phones.List()
	if _, err := phones.Confirm(shown.Code); err != nil {
		t.Fatal(err)
	}
	_ = phone.conn.Close() // Before it said that it kept the secret.
	waitUntil(t, "the phone is gone", func() bool { list, _ := phones.List(); return len(list) == 0 })
}
