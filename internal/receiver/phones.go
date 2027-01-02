package receiver

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math/big"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

// A phone is a remote for this Mac. It reaches this receiver through the relay,
// inside TLS 1.3 in which both sides know exactly the other's certificate. So the
// relay can delay or drop what they say, but not read or change it.
//
// The phone learns this Mac's certificate from a code on the Mac's screen. Someone
// who saw that code too could connect first, so the person also compares a number
// on both and confirms it here.

const (
	maxPhones          = 5
	maxPhoneConns      = 4       // For one phone, which may come back before its old connection ends. One waits.
	maxPhoneLine       = 1 << 20 // A reply of the most that Reply takes, also when JSON escapes all of it.
	phonePairingTime   = 5 * time.Minute
	phoneHandshakeTime = 15 * time.Second
	phoneWriteTime     = 30 * time.Second
	phoneAskTime       = 20 * time.Second
	phoneRetryMax      = time.Minute
	phoneDropMax       = 4 * time.Second // The relay can be reached, so a phone that comes back does not wait long.
	phoneStopTime      = 3 * time.Second
	phoneWaited        = 3 * time.Second
	phoneStateInterval = time.Second
)

type phoneDialer interface {
	PhoneLink(context.Context, string) (net.Conn, error)
	BaseURL() string
}

// Phone is one that may connect. Link is not a secret: it only finds the secret's owner.
type Phone struct {
	ID          string    `json:"id"`
	Name        string    `json:"name"`
	Link        string    `json:"link"`
	Certificate string    `json:"certificate"` // SHA-256, in hex.
	AllowKey    []byte    `json:"allow_key"`   // Public. The phone uses it only after a fingerprint or its PIN.
	AddedAt     time.Time `json:"added_at"`
}

// PhoneStatus is what the person sees of it.
type PhoneStatus struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	AddedAt   time.Time `json:"added_at"`
	Connected bool      `json:"connected"`
	// Key stands for all that lets it in, so that one put in its place is noticed.
	Key string `json:"key"`
}

func (p Phone) status(connected bool) PhoneStatus {
	sum := sha256.Sum256([]byte(p.Link + p.Certificate + hex.EncodeToString(p.AllowKey)))
	return PhoneStatus{ID: p.ID, Name: p.Name, AddedAt: p.AddedAt, Connected: connected, Key: hex.EncodeToString(sum[:])}
}

// PhonePairing is a code on the screen, and then the phone that used it.
type PhonePairing struct {
	URL       string    `json:"url"`
	ExpiresAt time.Time `json:"expires_at"`
	Name      string    `json:"name,omitempty"` // With Code, once a phone used it.
	Code      string    `json:"code,omitempty"`
	Problem   string    `json:"problem,omitempty"`
}

type phonePairing struct {
	PhonePairing
	link        string
	certificate string
	allowKey    []byte
	answer      chan phoneSecret
	cancel      context.CancelFunc
}

// phoneSecret is what a phone gets when it is added.
type phoneSecret struct{ id, secret string }

type phoneFile struct {
	Key         []byte  `json:"key"`
	Certificate []byte  `json:"certificate"`
	Phones      []Phone `json:"phones"`
}

// Phones holds them in memory from the start, so that a changed file does not let
// anyone in while the receiver runs.
type Phones struct {
	path   string
	dialer phoneDialer
	handle func(context.Context, *phoneSession)
	logger *slog.Logger

	mu       sync.Mutex
	ctx      context.Context // Set while the receiver runs.
	file     phoneFile
	identity *tls.Certificate
	offers   map[string]context.CancelFunc // By phone.
	sessions map[string]net.Conn
	pairing  *phonePairing
	wg       sync.WaitGroup
}

func newPhones(stateDir string, dialer phoneDialer, handle func(context.Context, *phoneSession), logger *slog.Logger) (*Phones, error) {
	phones := &Phones{path: filepath.Join(stateDir, "phones.json"), dialer: dialer, handle: handle, logger: logger, offers: map[string]context.CancelFunc{}, sessions: map[string]net.Conn{}}
	data, err := privatefs.ReadFile(phones.path)
	if errors.Is(err, os.ErrNotExist) {
		return phones, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read phones: %w", err)
	}
	if err = json.Unmarshal(data, &phones.file); err == nil {
		err = phones.load()
	}
	if err != nil { // Requests must still arrive. The phones have to be added again.
		logger.Error("the list of phones is damaged, so it starts empty", "error", relayruntime.SafeSummary(err.Error()))
		phones.file, phones.identity = phoneFile{}, nil
	}
	return phones, nil
}

func (p *Phones) load() error {
	key, err := x509.ParseECPrivateKey(p.file.Key)
	if err != nil {
		return fmt.Errorf("decode the key for phones: %w", err)
	}
	p.identity = &tls.Certificate{Certificate: [][]byte{p.file.Certificate}, PrivateKey: key}
	return nil
}

// ensureIdentity makes this Mac's certificate for phones, once.
func (p *Phones) ensureIdentity() error {
	if p.identity != nil {
		return nil
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return err
	}
	// Phones compare the whole certificate, so its name and dates say nothing.
	template := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Team Relay"}, NotBefore: time.Unix(0, 0), NotAfter: time.Date(9999, 1, 1, 0, 0, 0, 0, time.UTC)}
	if p.file.Certificate, err = x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key); err != nil {
		return err
	}
	if p.file.Key, err = x509.MarshalECPrivateKey(key); err != nil {
		return err
	}
	if err := p.save(p.file.Phones); err != nil {
		return err
	}
	return p.load()
}

func (p *Phones) save(phones []Phone) error {
	next := p.file
	next.Phones = phones
	data, err := json.Marshal(next)
	if err != nil {
		return err
	}
	if err := privatefs.AtomicWriteFile(p.path, data, 0o600); err != nil {
		return fmt.Errorf("save phones: %w", err)
	}
	p.file = next
	return nil
}

func (p *Phones) run(ctx context.Context) {
	p.mu.Lock()
	p.ctx = ctx
	for _, phone := range p.file.Phones {
		p.offer(phone)
	}
	p.mu.Unlock()
	<-ctx.Done()
	p.mu.Lock()
	p.ctx = nil
	p.stopPairing()
	p.mu.Unlock()
	p.wg.Wait()
}

// List also returns the code that is on the screen, if there is one.
func (p *Phones) List() ([]PhoneStatus, *PhonePairing) {
	p.mu.Lock()
	defer p.mu.Unlock()
	list := make([]PhoneStatus, 0, len(p.file.Phones))
	for _, phone := range p.file.Phones {
		list = append(list, phone.status(p.sessions[phone.ID] != nil))
	}
	if p.pairing == nil {
		return list, nil
	}
	pairing := p.pairing.PhonePairing
	return list, &pairing
}

// Pair shows a new code. An earlier one stops working.
func (p *Phones) Pair() (PhonePairing, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.ctx == nil {
		return PhonePairing{}, errors.New("a phone can be added once the receiver is connected")
	}
	if len(p.file.Phones) >= maxPhones {
		return PhonePairing{}, fmt.Errorf("at most %d phones can be connected, so remove one first", maxPhones)
	}
	if err := p.ensureIdentity(); err != nil {
		return PhonePairing{}, err
	}
	p.stopPairing()
	secret, link, err := newPhoneSecret()
	if err != nil {
		return PhonePairing{}, err
	}
	mac := sha256.Sum256(p.file.Certificate)
	values := url.Values{"relay": {p.dialer.BaseURL()}, "secret": {secret}, "mac": {base64.RawURLEncoding.EncodeToString(mac[:])}}
	ctx, cancel := context.WithTimeout(p.ctx, phonePairingTime)
	pairing := &phonePairing{PhonePairing: PhonePairing{URL: "teamrelay://pair?" + values.Encode(), ExpiresAt: time.Now().UTC().Add(phonePairingTime)}, link: link, answer: make(chan phoneSecret, 1), cancel: cancel}
	p.pairing = pairing
	p.wg.Add(1)
	go func() {
		defer p.wg.Done()
		p.listen(ctx, link, "", func(problem error) { p.pairingProblem(pairing, problem) }, func(ctx context.Context, conn *tls.Conn, certificate string) {
			p.pair(ctx, pairing, conn, certificate)
		})
		p.mu.Lock()
		defer p.mu.Unlock()
		if p.pairing == pairing {
			p.stopPairing()
		}
	}()
	return pairing.PhonePairing, nil
}

func (p *Phones) pairingProblem(pairing *phonePairing, problem error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	pairing.Problem = ""
	if problem != nil {
		pairing.Problem = relayruntime.SafeSummary(problem.Error())
	}
}

func (p *Phones) stopPairing() {
	if p.pairing != nil {
		p.pairing.cancel()
		p.pairing = nil
	}
}

// Cancel takes the code off the screen, and refuses a phone that waits.
func (p *Phones) Cancel() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.stopPairing()
}

// Confirm adds the waiting phone. The code names the one the person looked at.
func (p *Phones) Confirm(code string) (PhoneStatus, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	pairing := p.pairing
	if pairing == nil || pairing.Code == "" {
		return PhoneStatus{}, errors.New("no phone is waiting")
	}
	if code != pairing.Code {
		return PhoneStatus{}, errors.New("this is not the code of the phone that is waiting")
	}
	secret, link, err := newPhoneSecret()
	if err != nil {
		return PhoneStatus{}, err
	}
	phone := Phone{ID: link[:16], Name: pairing.Name, Link: link, Certificate: pairing.certificate, AllowKey: pairing.allowKey, AddedAt: time.Now().UTC()}
	if err := p.save(append(slices.Clone(p.file.Phones), phone)); err != nil {
		return PhoneStatus{}, err
	}
	p.offer(phone)
	pairing.answer <- phoneSecret{phone.ID, secret}
	p.pairing = nil // Its connection ends by itself once the phone has the secret.
	p.logger.Info("phone added", "phone_id", phone.ID)
	return phone.status(false), nil
}

// Remove also ends its connection.
func (p *Phones) Remove(id string) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	left := slices.DeleteFunc(slices.Clone(p.file.Phones), func(phone Phone) bool { return phone.ID == id })
	if len(left) == len(p.file.Phones) {
		return errors.New("there is no such phone")
	}
	if err := p.save(left); err != nil {
		return err
	}
	if cancel := p.offers[id]; cancel != nil {
		delete(p.offers, id)
		if conn := p.sessions[id]; conn != nil {
			go func() { // Tell it, or it would take this Mac for asleep.
				defer cancel()
				_ = conn.SetWriteDeadline(time.Now().Add(time.Second))
				_, _ = conn.Write([]byte("{\"removed\":true}\n"))
			}()
		} else {
			cancel()
		}
	}
	p.logger.Info("phone removed", "phone_id", id)
	return nil
}

// offer waits for one phone until it is removed. The caller holds mu.
func (p *Phones) offer(phone Phone) {
	if p.ctx == nil {
		return
	}
	ctx, cancel := context.WithCancel(p.ctx)
	p.offers[phone.ID] = cancel
	p.wg.Add(1)
	go func() {
		defer p.wg.Done()
		defer cancel()
		p.listen(ctx, phone.Link, phone.Certificate, func(error) {}, func(ctx context.Context, conn *tls.Conn, _ string) {
			defer p.enter(phone.ID, conn)()
			session := newPhoneSession(phone, conn)
			session.mac = p.macSum()
			p.handle(ctx, session)
		})
	}()
}

// enter ends the phone's earlier connection, which it lost without the relay noticing.
func (p *Phones) enter(id string, conn net.Conn) (leave func()) {
	p.mu.Lock()
	earlier := p.sessions[id]
	p.sessions[id] = conn
	p.mu.Unlock()
	if earlier != nil {
		go earlier.Close() // It may take a moment to say so.
	}
	return func() {
		p.mu.Lock()
		defer p.mu.Unlock()
		if p.sessions[id] == conn {
			delete(p.sessions, id)
		}
	}
}

// listen keeps one connection waiting at the relay, and another as soon as a phone
// takes it. Only the phone with this certificate is served, or any for a pairing.
func (p *Phones) listen(ctx context.Context, link, certificate string, report func(error), serve func(context.Context, *tls.Conn, string)) {
	retry := time.Second
	slots := make(chan struct{}, maxPhoneConns)
	for ctx.Err() == nil {
		select {
		case slots <- struct{}{}:
		case <-ctx.Done():
			return
		}
		conn, err := p.dialer.PhoneLink(ctx, link)
		report(err)
		if err == nil {
			started := time.Now()
			stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
			reader := bufio.NewReader(conn)
			if _, err = reader.Peek(1); err == nil { // Nothing comes before a phone.
				retry = time.Second
				p.wg.Add(1)
				go func() {
					defer p.wg.Done()
					defer func() { <-slots }()
					defer conn.Close()
					defer stop()
					p.secure(ctx, peekedConn{conn, reader}, certificate, serve)
				}()
				continue
			}
			stop()
			_ = conn.Close()
			if time.Since(started) > phoneWaited { // The relay works: it restarted, this Mac slept, or a phone went away at once.
				retry = time.Second
			}
			retry = min(retry, phoneDropMax)
		}
		<-slots
		waitFor(ctx, retry)
		retry = min(2*retry, phoneRetryMax)
	}
}

func waitFor(ctx context.Context, duration time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(duration):
	}
}

func (p *Phones) secure(ctx context.Context, conn net.Conn, certificate string, serve func(context.Context, *tls.Conn, string)) {
	p.mu.Lock()
	identity := *p.identity
	p.mu.Unlock()
	secured := tls.Server(conn, &tls.Config{
		Certificates:           []tls.Certificate{identity},
		MinVersion:             tls.VersionTLS13,
		ClientAuth:             tls.RequireAnyClientCert, // The phone's own: compared below, not signed by anyone.
		SessionTicketsDisabled: true,                     // So that every connection proves the key.
		VerifyConnection: func(state tls.ConnectionState) error {
			if certificate != "" && certificateSum(state) != certificate {
				return errors.New("this is not the phone that was added")
			}
			return nil
		},
	})
	handshake, cancel := context.WithTimeout(ctx, phoneHandshakeTime)
	defer cancel()
	if err := secured.HandshakeContext(handshake); err != nil {
		p.logger.Warn("phone connection failed", "error", relayruntime.SafeSummary(err.Error()))
		waitFor(ctx, time.Second) // Still counts meanwhile, so a flood of them stays slow.
		return
	}
	serve(ctx, secured, certificateSum(secured.ConnectionState()))
	_ = secured.Close()
}

func certificateSum(state tls.ConnectionState) string {
	sum := sha256.Sum256(state.PeerCertificates[0].Raw)
	return hex.EncodeToString(sum[:])
}

type peekedConn struct {
	net.Conn
	reader *bufio.Reader
}

func (c peekedConn) Read(data []byte) (int, error) { return c.reader.Read(data) }

// pair asks the phone for its name and waits until the person confirms its code.
func (p *Phones) pair(ctx context.Context, pairing *phonePairing, conn *tls.Conn, certificate string) {
	session := newPhoneSession(Phone{}, conn)
	_ = conn.SetReadDeadline(time.Now().Add(phoneHandshakeTime))
	message, err := session.read()
	if err != nil || message.Do != "pair" {
		return
	}
	_ = conn.SetReadDeadline(time.Time{})
	if _, err := parseAllowKey(message.Key); err != nil {
		_ = session.write(map[string]any{"id": message.ID, "error": err.Error()})
		return
	}
	p.mu.Lock()
	if p.pairing != pairing || pairing.Code != "" { // The first phone has the code.
		p.mu.Unlock()
		_ = session.write(map[string]any{"id": message.ID, "error": "This code was already used. Show a new one on your Mac."})
		return
	}
	pairing.Name, pairing.certificate, pairing.allowKey = phoneName(message.Name), certificate, message.Key
	pairing.Code = phoneCode(p.file.Certificate, certificate, pairing.link)
	name := pairing.Name
	p.mu.Unlock()
	p.logger.Info("a phone waits to be confirmed", "name", name)
	// The next thing it says is that it kept its secret. Until then, this is its end.
	gone, kept := make(chan struct{}), false
	go func() {
		defer close(gone)
		message, err := session.read()
		kept = err == nil && message.Do == "paired"
	}()
	give := func(added phoneSecret) {
		defer pairing.cancel()
		err := session.write(map[string]any{"id": message.ID, "secret": added.secret})
		if err == nil {
			select {
			case <-gone:
			case <-time.After(phoneHandshakeTime):
				_ = conn.Close()
				<-gone
			}
		}
		if err != nil || !kept { // It could never connect, so do not list it.
			p.logger.Warn("the phone did not get its secret", "phone_id", added.id)
			_ = p.Remove(added.id)
		}
	}
	select {
	case added := <-pairing.answer:
		give(added)
	case <-gone:
		p.mu.Lock()
		if p.pairing == pairing {
			p.stopPairing()
		}
		p.mu.Unlock()
		select {
		case added := <-pairing.answer: // Confirmed in the same moment.
			give(added)
		default:
		}
	case <-ctx.Done():
		select {
		case added := <-pairing.answer:
			give(added)
		default:
		}
	}
}

func (p *Phones) macSum() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	sum := sha256.Sum256(p.file.Certificate)
	return hex.EncodeToString(sum[:])
}

func parseAllowKey(der []byte) (*ecdsa.PublicKey, error) {
	key, err := x509.ParsePKIXPublicKey(der)
	if public, ok := key.(*ecdsa.PublicKey); err == nil && ok && public.Curve == elliptic.P256() {
		return public, nil
	}
	return nil, errors.New("update Team Relay on this phone, then try again")
}

// phoneCode is the number that the phone and this Mac show. The phone computes the
// same from the certificate it got from the code on the screen and its own.
func phoneCode(mac []byte, phone, link string) string {
	own := sha256.Sum256(mac)
	sum := sha256.Sum256([]byte("team-relay phone code\n" + hex.EncodeToString(own[:]) + "\n" + phone + "\n" + link))
	number := new(big.Int).SetBytes(sum[:8])
	return fmt.Sprintf("%06d", number.Mod(number, big.NewInt(1_000_000)).Int64())
}

func phoneName(name string) string {
	name = strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsPrint(r) {
			return r
		}
		return -1
	}, name))
	if runes := []rune(name); len(runes) > 40 {
		name = string(runes[:40])
	}
	if name == "" {
		return "Phone"
	}
	return name
}

func newPhoneSecret() (secret, link string, err error) {
	random := make([]byte, 32)
	if _, err := rand.Read(random); err != nil {
		return "", "", fmt.Errorf("generate a secret for the phone: %w", err)
	}
	secret = base64.RawURLEncoding.EncodeToString(random)
	sum := sha256.Sum256([]byte(secret))
	return secret, hex.EncodeToString(sum[:]), nil
}

// phoneSession speaks one JSON object per line. The phone numbers what it asks.
type phoneSession struct {
	phone  Phone
	mac    string // The hash of this Mac's certificate.
	people atomic.Pointer[map[string]PetLook]
	away   atomic.Bool // Nobody looks at the phone, so steps are not worth waking it for.
	conn   net.Conn
	lines  *bufio.Scanner
	writes sync.Mutex
}

type phoneMessage struct {
	ID        int64  `json:"id"`
	Do        string `json:"do"`
	RequestID string `json:"request_id,omitempty"`
	Name      string `json:"name,omitempty"`
	Key       []byte `json:"key,omitempty"`
	Signature []byte `json:"signature,omitempty"`
	Text      string `json:"text,omitempty"`
	Minutes   int    `json:"minutes,omitempty"`
}

func newPhoneSession(phone Phone, conn net.Conn) *phoneSession {
	lines := bufio.NewScanner(conn)
	lines.Buffer(make([]byte, 4096), maxPhoneLine)
	return &phoneSession{phone: phone, conn: conn, lines: lines}
}

func (s *phoneSession) read() (phoneMessage, error) {
	var message phoneMessage
	if !s.lines.Scan() {
		return message, errors.Join(s.lines.Err(), net.ErrClosed)
	}
	return message, json.Unmarshal(s.lines.Bytes(), &message)
}

func (s *phoneSession) write(value any) error {
	var line bytes.Buffer
	if err := json.NewEncoder(&line).Encode(value); err != nil {
		return err
	}
	s.writes.Lock()
	defer s.writes.Unlock()
	_ = s.conn.SetWriteDeadline(time.Now().Add(phoneWriteTime))
	_, err := s.conn.Write(line.Bytes())
	return err
}
