package receiver

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

// A running agent has the same user as the receiver, so it can read the control
// token. That is why the control API is locked during a run. The desktop app may
// still decide then, because it signs what its person clicked with a key that
// exists only in the app's memory. The receiver learns that key while no agent
// runs, so an agent cannot bring its own.

// SignedClick is one action from the desktop app.
type SignedClick struct {
	Click     string `json:"click"` // The exact text that was signed, a click in JSON.
	Signature []byte `json:"signature"`
	Key       []byte `json:"key"`
}

// Click is a control command as the command line takes it.
type Click struct {
	ID     string   `json:"id"` // Never used twice.
	At     int64    `json:"at"` // Unix seconds.
	Action []string `json:"action"`
	Answer string   `json:"answer,omitempty"`
}

const maxClickAge = time.Minute

var errClickLocked = errors.New("this app was opened while a teammate runtime was active, so it can decide only after that ends")

type clickGuard struct {
	mu   sync.Mutex
	key  []byte
	used map[string]time.Time
}

// open returns what was clicked, if the person's app signed it.
func (g *clickGuard) open(signed SignedClick, busy func() bool) (Click, error) {
	var click Click
	if len(signed.Key) != ed25519.PublicKeySize || !ed25519.Verify(signed.Key, []byte(signed.Click), signed.Signature) {
		return click, errors.New("the click is not signed correctly")
	}
	if err := json.Unmarshal([]byte(signed.Click), &click); err != nil || click.ID == "" || len(click.Action) == 0 {
		return click, errors.New("the click is not complete")
	}
	now := time.Now()
	if now.Sub(time.Unix(click.At, 0)).Abs() > maxClickAge {
		return click, errors.New("the click is too old")
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if !bytes.Equal(g.key, signed.Key) {
		if busy() {
			return click, errClickLocked
		}
		g.key, g.used = bytes.Clone(signed.Key), map[string]time.Time{}
	}
	for id, at := range g.used {
		if now.Sub(at) > 2*maxClickAge {
			delete(g.used, id)
		}
	}
	if _, used := g.used[click.ID]; used {
		return click, errors.New("the click was already used")
	}
	g.used[click.ID] = now
	return click, nil
}

type personKey struct{}

// byPerson reports whether the person's own app signed this, so that it cannot
// come from a running agent.
func byPerson(ctx context.Context) bool { return ctx.Value(personKey{}) != nil }

// click runs a signed action through the same handlers as every other one.
func (s *ControlServer) click(w http.ResponseWriter, r *http.Request) {
	var signed SignedClick
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&signed); err != nil {
		writeControlError(w, http.StatusBadRequest, "request body must contain one signed click")
		return
	}
	click, err := s.clicks.open(signed, s.busy)
	if err != nil {
		status := http.StatusForbidden
		if errors.Is(err, errClickLocked) {
			status = http.StatusLocked
		}
		writeControlError(w, status, err.Error())
		return
	}
	method, path, body, err := ControlTarget(click.Action[0], click.Action[1:], click.Answer)
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err.Error())
		return
	}
	request, err := http.NewRequestWithContext(context.WithValue(r.Context(), personKey{}, true), method, path, bytes.NewReader(body))
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err.Error())
		return
	}
	request.Header.Set("Authorization", r.Header.Get("Authorization"))
	s.server.Handler.ServeHTTP(w, request)
}

// ControlTarget returns the control request for a command.
func ControlTarget(command string, args []string, answer string) (method, path string, body []byte, err error) {
	switch command {
	case "pending":
		if len(args) != 0 {
			return "", "", nil, errors.New("pending does not accept arguments")
		}
		return http.MethodGet, "/v1/pending", nil, nil
	case "inspect", "allow-once", "deny", "stop":
		if len(args) != 1 || strings.TrimSpace(args[0]) == "" {
			return "", "", nil, fmt.Errorf("%s requires exactly one request_id", command)
		}
		requestID := url.PathEscape(strings.TrimSpace(args[0]))
		if command == "inspect" {
			return http.MethodGet, "/v1/requests/" + requestID + "/proposal", nil, nil
		}
		return http.MethodPost, "/v1/requests/" + requestID + "/" + command, nil, nil
	case "approve":
		if len(args) < 2 || len(args) > 5 || len(args) == 4 || strings.TrimSpace(args[0]) == "" {
			return "", "", nil, errors.New("approve requires REQUEST_ID and LEVEL, then optionally SESSION_ID or new, then optionally RUNTIME and FOLDER")
		}
		level := ApprovalLevel(strings.TrimSpace(args[1]))
		if !level.Valid() {
			return "", "", nil, errors.New("approval LEVEL must be ask_always, conversation_30m, teammate_always, or all_always")
		}
		input := map[string]string{"level": string(level)}
		if len(args) >= 3 {
			if input["session_id"] = strings.TrimSpace(args[2]); input["session_id"] == "" {
				return "", "", nil, errors.New("SESSION_ID cannot be blank")
			}
		}
		if len(args) == 5 {
			folder, err := filepath.Abs(args[4])
			if err != nil {
				return "", "", nil, err
			}
			input["runtime"], input["work_dir"] = strings.TrimSpace(args[3]), folder
		}
		body, err := json.Marshal(input)
		if err != nil {
			return "", "", nil, err
		}
		return http.MethodPost, "/v1/requests/" + url.PathEscape(strings.TrimSpace(args[0])) + "/approve", body, nil
	case "reply":
		if len(args) != 1 || strings.TrimSpace(args[0]) == "" || strings.TrimSpace(answer) == "" {
			return "", "", nil, errors.New("reply requires exactly one REQUEST_ID and the answer on stdin")
		}
		body, err := json.Marshal(map[string]string{"answer": answer})
		if err != nil {
			return "", "", nil, err
		}
		return http.MethodPost, "/v1/requests/" + url.PathEscape(strings.TrimSpace(args[0])) + "/reply", body, nil
	case "activity-read", "activity-remove":
		if len(args) == 0 {
			return "", "", nil, fmt.Errorf("%s requires at least one request_id", command)
		}
		body, err := json.Marshal(map[string][]string{"request_ids": args})
		if err != nil {
			return "", "", nil, err
		}
		return http.MethodPost, "/v1/activity/" + strings.TrimPrefix(command, "activity-"), body, nil
	case "pause":
		minutes := 0
		if len(args) > 1 {
			return "", "", nil, errors.New("pause accepts only a number of minutes")
		}
		if len(args) == 1 {
			var err error
			if minutes, err = strconv.Atoi(args[0]); err != nil || minutes < 1 {
				return "", "", nil, errors.New("pause accepts a number of minutes, or nothing to pause until you resume")
			}
		}
		body, err := json.Marshal(map[string]int{"minutes": minutes})
		return http.MethodPost, "/v1/pause", body, err
	case "resume":
		if len(args) != 0 {
			return "", "", nil, errors.New("resume does not accept arguments")
		}
		return http.MethodDelete, "/v1/pause", nil, nil
	case "phones", "phone-pair", "phone-cancel":
		if len(args) != 0 {
			return "", "", nil, fmt.Errorf("%s does not accept arguments", command)
		}
		switch command {
		case "phone-pair":
			return http.MethodPost, "/v1/phones/pairing", nil, nil
		case "phone-cancel":
			return http.MethodDelete, "/v1/phones/pairing", nil, nil
		}
		return http.MethodGet, "/v1/phones", nil, nil
	case "phone-confirm", "phone-remove":
		if len(args) != 1 || strings.TrimSpace(args[0]) == "" {
			return "", "", nil, fmt.Errorf("%s requires exactly one value: the CODE on the phone, or a PHONE_ID", command)
		}
		if command == "phone-confirm" {
			return http.MethodPost, "/v1/phones/pairing/" + url.PathEscape(strings.ReplaceAll(args[0], " ", "")), nil, nil
		}
		return http.MethodDelete, "/v1/phones/" + url.PathEscape(strings.TrimSpace(args[0])), nil, nil
	case "approval-grants":
		if len(args) != 0 {
			return "", "", nil, errors.New("approval-grants does not accept arguments")
		}
		return http.MethodGet, "/v1/approval-grants", nil, nil
	case "revoke-approval-grant":
		if len(args) != 1 || strings.TrimSpace(args[0]) == "" {
			return "", "", nil, errors.New("revoke-approval-grant requires exactly one grant_id")
		}
		return http.MethodDelete, "/v1/approval-grants/" + url.PathEscape(strings.TrimSpace(args[0])), nil, nil
	default:
		return "", "", nil, fmt.Errorf("unsupported control command %q", command)
	}
}
