package receiver

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

type ApprovalController interface {
	Pending() []PendingRecord
	InspectProposal(context.Context, string) (*protocol.ProposalPayload, error)
	AllowOnce(context.Context, string) error
	Approve(context.Context, string, ApprovalLevel) (ApprovalResult, error)
	ApproveWith(context.Context, string, ApprovalLevel, Choice) (ApprovalResult, error)
	Continues(string) *Place
	Reply(context.Context, string, string) error
	ApprovalGrants() ([]ApprovalGrant, error)
	RevokeApprovalGrant(string) error
	Deny(context.Context, string) error
	Stop(string) error
	ReadActivityEntries([]string) error
	RemoveActivityEntries([]string) error
	Pause(context.Context, time.Duration) (Pause, error)
	Resume() error
	Phones() *Phones
}

type controlBusyReporter interface {
	ControlBusy() bool
}

type ControlServer struct {
	address    string
	tokenHash  [32]byte
	controller ApprovalController
	clicks     clickGuard
	server     *http.Server
}

func NewControlServer(address, token string, controller ApprovalController) (*ControlServer, error) {
	if controller == nil {
		return nil, fmt.Errorf("approval controller is required")
	}
	if err := ValidateControlAddress(address); err != nil {
		return nil, err
	}
	if strings.TrimSpace(token) == "" {
		return nil, fmt.Errorf("control token is required")
	}
	control := &ControlServer{address: address, tokenHash: sha256.Sum256([]byte(token)), controller: controller}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", control.authorize(control.health))
	mux.HandleFunc("POST /v1/click", control.authorize(control.click))
	mux.HandleFunc("GET /v1/pending", control.authorize(control.listPending))
	mux.HandleFunc("GET /v1/requests/{request_id}/proposal", control.authorize(control.inspectProposal))
	mux.HandleFunc("POST /v1/requests/{request_id}/allow-once", control.authorize(control.allowOnce))
	mux.HandleFunc("POST /v1/requests/{request_id}/approve", control.authorize(control.approve))
	mux.HandleFunc("POST /v1/requests/{request_id}/reply", control.authorize(control.reply))
	mux.HandleFunc("POST /v1/requests/{request_id}/deny", control.authorize(control.deny))
	mux.HandleFunc("POST /v1/requests/{request_id}/stop", control.authorize(control.stop))
	mux.HandleFunc("POST /v1/activity/read", control.authorize(control.changeActivity(controller.ReadActivityEntries)))
	mux.HandleFunc("POST /v1/activity/remove", control.authorize(control.changeActivity(controller.RemoveActivityEntries)))
	mux.HandleFunc("POST /v1/pause", control.authorize(control.pause))
	mux.HandleFunc("DELETE /v1/pause", control.authorize(control.resume))
	mux.HandleFunc("GET /v1/phones", control.authorize(control.phones(func(phones *Phones, _ *http.Request) (any, error) {
		list, pairing := phones.List()
		return map[string]any{"phones": list, "pairing": pairing}, nil
	})))
	mux.HandleFunc("POST /v1/phones/pairing", control.authorize(control.phones(func(phones *Phones, _ *http.Request) (any, error) { return phones.Pair() })))
	mux.HandleFunc("DELETE /v1/phones/pairing", control.authorize(control.phones(func(phones *Phones, _ *http.Request) (any, error) {
		phones.Cancel()
		return map[string]string{"status": "cancelled"}, nil
	})))
	mux.HandleFunc("POST /v1/phones/pairing/{code}", control.authorize(control.phones(func(phones *Phones, r *http.Request) (any, error) { return phones.Confirm(r.PathValue("code")) })))
	mux.HandleFunc("DELETE /v1/phones/{phone_id}", control.authorize(control.phones(func(phones *Phones, r *http.Request) (any, error) {
		return map[string]string{"status": "removed"}, phones.Remove(r.PathValue("phone_id"))
	})))
	mux.HandleFunc("GET /v1/approval-grants", control.authorize(control.listApprovalGrants))
	mux.HandleFunc("DELETE /v1/approval-grants/{grant_id}", control.authorize(control.revokeApprovalGrant))
	control.server = &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       30 * time.Second,
	}
	return control, nil
}

func (s *ControlServer) Serve(ctx context.Context) error {
	listener, err := net.Listen("tcp", s.address)
	if err != nil {
		return fmt.Errorf("listen on local control address: %w", err)
	}
	shutdownDone := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			_ = s.server.Shutdown(shutdownCtx)
			cancel()
		case <-shutdownDone:
		}
	}()
	err = s.server.Serve(listener)
	close(shutdownDone)
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

func (s *ControlServer) authorize(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		header := r.Header.Get("Authorization")
		if !strings.HasPrefix(header, "Bearer ") {
			writeControlError(w, http.StatusUnauthorized, "valid local control token required")
			return
		}
		provided := strings.TrimSpace(strings.TrimPrefix(header, "Bearer "))
		providedHash := sha256.Sum256([]byte(provided))
		if provided == "" || subtle.ConstantTimeCompare(providedHash[:], s.tokenHash[:]) != 1 {
			writeControlError(w, http.StatusUnauthorized, "valid local control token required")
			return
		}
		// A delegated runtime currently shares the daemon user's OS identity in
		// this preview. Refuse every sensitive control read/mutation while it is
		// active so merely reading the bearer cannot immediately expose or alter
		// another teammate request. Health remains available to supervisors, and
		// stopping the active run or pausing only ever means less work: Pause refuses
		// to shorten a pause for anyone but the person. A click checks for itself
		// that the person's app signed it.
		open := r.Pattern == "GET /health" || r.Pattern == "POST /v1/requests/{request_id}/stop" || r.Pattern == "POST /v1/pause" || r.Pattern == "POST /v1/click"
		if !open && !byPerson(r.Context()) && s.busy() {
			writeControlError(w, http.StatusLocked, "local approval control is unavailable while a teammate runtime is active")
			return
		}
		next(w, r)
	}
}

func (s *ControlServer) busy() bool {
	reporter, ok := s.controller.(controlBusyReporter)
	return ok && reporter.ControlBusy()
}

func (s *Service) ControlBusy() bool { return s.hasActiveExecution() }

func (s *ControlServer) health(w http.ResponseWriter, _ *http.Request) {
	writeControlJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *ControlServer) listPending(w http.ResponseWriter, _ *http.Request) {
	writeControlJSON(w, http.StatusOK, map[string]any{"requests": s.controller.Pending(), "busy": s.busy(), "observed_at": time.Now().UTC()})
}

func (s *ControlServer) inspectProposal(w http.ResponseWriter, r *http.Request) {
	requestID := strings.TrimSpace(r.PathValue("request_id"))
	if requestID == "" {
		writeControlError(w, http.StatusBadRequest, "request_id is required")
		return
	}
	proposal, err := s.controller.InspectProposal(r.Context(), requestID)
	if err != nil {
		writeControlError(w, http.StatusConflict, err.Error())
		return
	}
	writeControlJSON(w, http.StatusOK, struct {
		*protocol.ProposalPayload
		Continues *Place `json:"continues,omitempty"`
	}{proposal, s.controller.Continues(requestID)})
}

func (s *ControlServer) allowOnce(w http.ResponseWriter, r *http.Request) {
	requestID := strings.TrimSpace(r.PathValue("request_id"))
	if requestID == "" {
		writeControlError(w, http.StatusBadRequest, "request_id is required")
		return
	}
	result, err := s.controller.Approve(r.Context(), requestID, ApprovalLevelAskAlways)
	if err != nil {
		writeControlError(w, http.StatusConflict, err.Error())
		return
	}
	writeControlJSON(w, http.StatusAccepted, result)
}

func (s *ControlServer) approve(w http.ResponseWriter, r *http.Request) {
	requestID := strings.TrimSpace(r.PathValue("request_id"))
	if requestID == "" {
		writeControlError(w, http.StatusBadRequest, "request_id is required")
		return
	}
	var input struct {
		Level     ApprovalLevel `json:"level"`
		SessionID string        `json:"session_id"` // Or NewChat.
		RuntimeID string        `json:"runtime"`
		WorkDir   string        `json:"work_dir"`
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&input); err != nil {
		writeControlError(w, http.StatusBadRequest, "request body must contain one valid approval level")
		return
	}
	if err := ensureControlJSONEnd(decoder); err != nil {
		writeControlError(w, http.StatusBadRequest, err.Error())
		return
	}
	if !input.Level.Valid() {
		writeControlError(w, http.StatusBadRequest, "level must be ask_always, conversation_30m, teammate_always, or all_always")
		return
	}
	var result ApprovalResult
	var err error
	if input.SessionID != "" {
		result, err = s.controller.ApproveWith(r.Context(), requestID, input.Level, Choice{Place{input.RuntimeID, input.WorkDir}, input.SessionID})
	} else if input.RuntimeID != "" || input.WorkDir != "" {
		writeControlError(w, http.StatusBadRequest, "session_id must be new or a chat when a runtime or folder is chosen")
		return
	} else {
		result, err = s.controller.Approve(r.Context(), requestID, input.Level)
	}
	if err != nil {
		writeControlError(w, http.StatusConflict, err.Error())
		return
	}
	writeControlJSON(w, http.StatusAccepted, result)
}

func (s *ControlServer) reply(w http.ResponseWriter, r *http.Request) {
	requestID := strings.TrimSpace(r.PathValue("request_id"))
	var input struct {
		Answer string `json:"answer"`
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&input); err != nil {
		writeControlError(w, http.StatusBadRequest, "request body must contain one answer")
		return
	}
	if err := ensureControlJSONEnd(decoder); err != nil {
		writeControlError(w, http.StatusBadRequest, err.Error())
		return
	}
	if err := s.controller.Reply(r.Context(), requestID, input.Answer); err != nil {
		writeControlError(w, http.StatusConflict, err.Error())
		return
	}
	writeControlJSON(w, http.StatusAccepted, map[string]string{"request_id": requestID, "status": "replied"})
}

func (s *ControlServer) phones(do func(*Phones, *http.Request) (any, error)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		phones := s.controller.Phones()
		if phones == nil {
			writeControlError(w, http.StatusNotFound, "phones are unavailable")
			return
		}
		value, err := do(phones, r)
		if err != nil {
			writeControlError(w, http.StatusConflict, err.Error())
			return
		}
		writeControlJSON(w, http.StatusOK, value)
	}
}

func (s *ControlServer) listApprovalGrants(w http.ResponseWriter, _ *http.Request) {
	grants, err := s.controller.ApprovalGrants()
	if err != nil {
		writeControlError(w, http.StatusConflict, err.Error())
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{"grants": grants, "observed_at": time.Now().UTC()})
}

func (s *ControlServer) revokeApprovalGrant(w http.ResponseWriter, r *http.Request) {
	grantID := strings.TrimSpace(r.PathValue("grant_id"))
	if grantID == "" {
		writeControlError(w, http.StatusBadRequest, "grant_id is required")
		return
	}
	if err := s.controller.RevokeApprovalGrant(grantID); err != nil {
		writeControlError(w, http.StatusConflict, err.Error())
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]string{"grant_id": grantID, "status": "revoked"})
}

func ensureControlJSONEnd(decoder *json.Decoder) error {
	var trailing any
	if err := decoder.Decode(&trailing); !errors.Is(err, io.EOF) {
		return errors.New("request body must contain exactly one JSON object")
	}
	return nil
}

func (s *ControlServer) deny(w http.ResponseWriter, r *http.Request) {
	requestID := strings.TrimSpace(r.PathValue("request_id"))
	if requestID == "" {
		writeControlError(w, http.StatusBadRequest, "request_id is required")
		return
	}
	if err := s.controller.Deny(r.Context(), requestID); err != nil {
		writeControlError(w, http.StatusConflict, err.Error())
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]string{"request_id": requestID, "status": "rejected"})
}

func (s *ControlServer) stop(w http.ResponseWriter, r *http.Request) {
	requestID := strings.TrimSpace(r.PathValue("request_id"))
	if err := s.controller.Stop(requestID); err != nil {
		writeControlError(w, http.StatusConflict, err.Error())
		return
	}
	writeControlJSON(w, http.StatusAccepted, map[string]string{"request_id": requestID, "status": "stopping"})
}

func (s *ControlServer) pause(w http.ResponseWriter, r *http.Request) {
	var input struct {
		Minutes int `json:"minutes"` // Zero lasts until the person resumes.
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&input); err != nil || input.Minutes < 0 || input.Minutes > int(maxPause/time.Minute) {
		writeControlError(w, http.StatusBadRequest, "minutes must be 0 (until you resume) through 10080")
		return
	}
	if err := ensureControlJSONEnd(decoder); err != nil {
		writeControlError(w, http.StatusBadRequest, err.Error())
		return
	}
	pause, err := s.controller.Pause(r.Context(), time.Duration(input.Minutes)*time.Minute)
	if errors.Is(err, errPauseShortened) {
		writeControlError(w, http.StatusLocked, err.Error())
		return
	}
	if err != nil {
		writeControlError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeControlJSON(w, http.StatusOK, pause)
}

func (s *ControlServer) resume(w http.ResponseWriter, _ *http.Request) {
	if err := s.controller.Resume(); err != nil {
		writeControlError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]string{"status": "resumed"})
}

func (s *ControlServer) changeActivity(change func([]string) error) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var input struct {
			RequestIDs []string `json:"request_ids"`
		}
		decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&input); err != nil || len(input.RequestIDs) == 0 {
			writeControlError(w, http.StatusBadRequest, "request body must contain request_ids")
			return
		}
		if err := ensureControlJSONEnd(decoder); err != nil {
			writeControlError(w, http.StatusBadRequest, err.Error())
			return
		}
		if err := change(input.RequestIDs); err != nil {
			writeControlError(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeControlJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	}
}

func ValidateControlAddress(address string) error {
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return fmt.Errorf("control address must be host:port: %w", err)
	}
	if strings.EqualFold(host, "localhost") {
		return nil
	}
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("control address must bind to a loopback IP")
	}
	return nil
}

func LoadOrCreateControlToken(path string) (string, error) {
	if path == "" {
		return "", fmt.Errorf("control token path is required")
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	if err := privatefs.EnsureDirectory(filepath.Dir(abs)); err != nil {
		return "", fmt.Errorf("protect control token directory: %w", err)
	}
	data, err := privatefs.ReadFile(abs)
	if err == nil {
		token := strings.TrimSpace(string(data))
		if token == "" {
			return "", fmt.Errorf("control token file is empty")
		}
		return token, nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return "", fmt.Errorf("read control token: %w", err)
	}
	random := make([]byte, 32)
	if _, err := rand.Read(random); err != nil {
		return "", fmt.Errorf("generate control token: %w", err)
	}
	token := "trl_" + base64.RawURLEncoding.EncodeToString(random)
	err = privatefs.AtomicWriteNewFile(abs, []byte(token+"\n"), 0o600)
	if errors.Is(err, os.ErrExist) {
		return LoadOrCreateControlToken(abs)
	}
	if err != nil {
		return "", fmt.Errorf("create control token: %w", err)
	}
	return token, nil
}

func writeControlJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func writeControlError(w http.ResponseWriter, status int, message string) {
	writeControlJSON(w, status, map[string]string{"error": message})
}
