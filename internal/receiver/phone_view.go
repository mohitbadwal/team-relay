package receiver

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/protocol"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

const (
	maxPhoneActivity = 50
	maxPhoneAsks     = 4
)

// phoneState is all that a phone shows, except long texts, which it asks for.
type phoneState struct {
	Mac      string         `json:"mac"`
	Busy     bool           `json:"busy"`
	Pause    *Pause         `json:"pause"`
	Requests []phoneRequest `json:"requests"`
	// The looks of pets: this person's own, and teammates' by name.
	Pet      *PetLook           `json:"pet"`
	Pets     map[string]PetLook `json:"pets"`
	Working  []phoneActivity    `json:"working"` // Changes with each step, so it is apart from the rest.
	Activity []phoneActivity    `json:"activity"`
}

type phoneRequest struct {
	PendingRecord
	Screen bool   `json:"screen,omitempty"` // Only a Mac can show it.
	Access string `json:"access"`           // What the agent may do: read_only or more.
	Place         // Where it would be answered.
	// Continues says that the agent still knows what was said before, which may be
	// a copy of one of this person's own chats.
	Continues bool   `json:"continues,omitempty"`
	Seen      string `json:"seen"`
}

// allowText is what the phone signs to allow a request once. Seen stands for all of
// the request that the person was shown, so that nothing else can be allowed with it.
func (r phoneRequest) allowText(mac string) string {
	return strings.Join([]string{"team-relay allow once", mac, r.Notice.RequestID, r.Seen}, "\n")
}

func (s *Service) phoneRequest(record PendingRecord) phoneRequest {
	request := phoneRequest{PendingRecord: record, Access: string(s.controller.ConfiguredPolicy().Mode), Place: Place{RuntimeID: s.controller.RuntimeID(), WorkDir: s.workDir}}
	if s.readsOnly(record.Notice.RequestedAccess) {
		request.Access = string(protocol.PermissionReadOnly)
	}
	if place := s.Continues(record.Notice.RequestID); place != nil {
		request.Place, request.Continues = *place, true
	}
	if isScreenInvite(record.Notice) { // The text has the key to the screen.
		request.Screen, request.Notice.PromptPreview = true, ""
	}
	seen := request
	seen.Saved, seen.ReceivedAt, seen.Notice.Status = "", time.Time{}, ""
	data, err := json.Marshal(seen)
	if err != nil {
		return request // Without Seen it cannot be allowed.
	}
	sum := sha256.Sum256(data)
	request.Seen = hex.EncodeToString(sum[:])
	return request
}

type phoneActivity struct {
	ActivityEntry
	HasAnswer bool `json:"has_answer,omitempty"`
}

func (s *Service) phoneState() (phoneState, error) {
	state := phoneState{Mac: s.heartbeat.DeviceName, Busy: s.hasActiveExecution(), Requests: []phoneRequest{}, Working: []phoneActivity{}, Activity: []phoneActivity{}}
	var err error
	if state.Pause, err = ReadPause(s.stateDir()); err != nil {
		state.Pause = &Pause{} // As the receiver takes it.
	}
	if pet, err := ReadPet(s.stateDir()); err == nil && pet != nil {
		state.Pet = &pet.Look
	}
	entries, err := ReadActivity(s.stateDir())
	if err != nil {
		return state, err
	}
	for _, record := range s.pending.List() {
		switch status := record.Notice.Status; {
		case status == protocol.StatusAwaitingApproval:
		case status != protocol.StatusAccepted && status != protocol.StatusRunning,
			slices.ContainsFunc(entries, func(entry ActivityEntry) bool { return entry.RequestID == record.Notice.RequestID }):
			continue
		default: // Allowed, and waits for room. Until it ends it stays in this list.
			record.Saved = SavedApprovalQueued
		}
		state.Requests = append(state.Requests, s.phoneRequest(record))
	}
	for _, entry := range entries[:min(len(entries), maxPhoneActivity)] {
		shown := phoneActivity{ActivityEntry: entry, HasAnswer: entry.Answer != ""}
		shown.Answer, shown.SessionID = "", ""
		if shown.HasAnswer {
			shown.Steps = nil
		}
		if shown.FinishedAt == nil && !shown.Sent {
			state.Working = append(state.Working, shown)
			continue
		}
		state.Activity = append(state.Activity, shown)
	}
	return state, nil
}

func isScreenInvite(notice protocol.RequestNotice) bool {
	return strings.HasPrefix(notice.PromptPreview, protocol.ScreenInvitePrefix)
}

// servePhone sends what changed and does what the person asks from the phone.
func (s *Service) servePhone(ctx context.Context, session *phoneSession) {
	stopping := ctx // Ends when this receiver stops or the phone is removed, not when it loses its connection.
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go s.followPeople(ctx, session)
	go func() {
		defer session.conn.Close() // Ends the reading below.
		// ponytail: compares once a second while a phone is connected; signal changes if that ever costs something.
		ticker := time.NewTicker(phoneStateInterval)
		defer ticker.Stop()
		last := map[string]json.RawMessage{}
		for {
			state, err := s.phoneState()
			if people := session.people.Load(); people != nil {
				state.Pets = *people
			}
			if err != nil {
				s.logger.Warn("read the state for a phone failed", "error", relayruntime.SafeSummary(err.Error()))
			} else {
				if session.away.Load() {
					for i := range state.Working {
						state.Working[i].Steps = nil
					}
				}
				if changed := changes(state, last); len(changed) > 0 && session.write(map[string]any{"state": changed}) != nil {
					return
				}
			}
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
		}
	}()
	// Several at once, so that one slow answer does not hold up the rest.
	var asked sync.WaitGroup
	defer asked.Wait()
	slots := make(chan struct{}, maxPhoneAsks)
	for {
		message, err := session.read()
		if err != nil {
			return
		}
		slots <- struct{}{}
		asked.Add(1)
		go func() {
			defer asked.Done()
			defer func() { <-slots }()
			answer := map[string]any{"id": message.ID}
			// A decision goes on when the phone loses its connection in the middle.
			ctx, cancel := context.WithTimeout(context.WithValue(context.WithoutCancel(ctx), personKey{}, true), phoneAskTime)
			defer cancel()
			defer context.AfterFunc(stopping, func() { waitFor(ctx, phoneStopTime); cancel() })()
			if value, err := s.answerPhone(ctx, session, message); err != nil {
				answer["error"] = relayruntime.SafeSummary(err.Error())
			} else {
				answer["value"] = value
			}
			_ = session.write(answer) // The reading ends too when this fails.
		}()
	}
}

// changes returns the parts of a state that are not as in last, and keeps them there.
func changes(state phoneState, last map[string]json.RawMessage) map[string]json.RawMessage {
	data, err := json.Marshal(state)
	var parts map[string]json.RawMessage
	if err != nil || json.Unmarshal(data, &parts) != nil {
		return nil
	}
	for name, part := range parts {
		if bytes.Equal(part, last[name]) {
			delete(parts, name)
		} else {
			last[name] = part
		}
	}
	return parts
}

// followPeople learns what teammates' pets look like.
func (s *Service) followPeople(ctx context.Context, session *phoneSession) {
	directory, ok := s.client.(interface {
		ListAgents(context.Context, client.AgentQuery) (*protocol.AgentDirectoryResponse, error)
	})
	for ok && ctx.Err() == nil {
		if found, err := directory.ListAgents(ctx, client.AgentQuery{Limit: 50}); err == nil {
			people := map[string]PetLook{}
			for _, agent := range found.Agents {
				if look, ok := PetOf(agent.Capabilities); ok {
					people[agent.DisplayName] = look
				}
			}
			session.people.Store(&people)
		}
		waitFor(ctx, time.Minute)
	}
}

// allowFromPhone also needs the key that the phone uses only after a fingerprint.
func (s *Service) allowFromPhone(ctx context.Context, session *phoneSession, message phoneMessage) error {
	s.approvalDecisionMu.Lock() // So that it stays what the person saw.
	defer s.approvalDecisionMu.Unlock()
	record, ok := s.pending.Get(message.RequestID)
	if !ok || record.Notice.Status != protocol.StatusAwaitingApproval {
		return errors.New("this request is no longer waiting")
	}
	request := s.phoneRequest(record)
	if request.Screen || request.Seen == "" {
		return errors.New("open your Mac to see this")
	}
	key, err := parseAllowKey(session.phone.AllowKey)
	if err != nil {
		return err
	}
	sum := sha256.Sum256([]byte(request.allowText(session.mac)))
	if !ecdsa.VerifyASN1(key, sum[:], message.Signature) {
		return errors.New("something about this request changed on your Mac, so read it again")
	}
	_, err = s.approveLocked(ctx, message.RequestID, ApprovalLevelAskAlways)
	return err
}

func (s *Service) answerPhone(ctx context.Context, session *phoneSession, message phoneMessage) (any, error) {
	switch message.Do {
	case "ping":
		return "pong", nil
	case "request": // All of its text.
		record, ok := s.pending.Get(message.RequestID)
		if ok && isScreenInvite(record.Notice) {
			return nil, errors.New("open your Mac to see this screen")
		}
		return s.InspectProposal(ctx, message.RequestID)
	case "answer":
		entries, err := ReadActivity(s.stateDir())
		if err != nil {
			return nil, err
		}
		for _, entry := range entries {
			if entry.RequestID == message.RequestID {
				return entry.Answer, nil
			}
		}
		return nil, errors.New("your Mac no longer has this answer")
	case "away", "back":
		session.away.Store(message.Do == "away")
		return nil, nil
	case "allow":
		return nil, s.allowFromPhone(ctx, session, message)
	case "decline":
		return nil, s.Deny(ctx, message.RequestID)
	case "reply":
		if record, ok := s.pending.Get(message.RequestID); ok && isScreenInvite(record.Notice) {
			return nil, errors.New("open your Mac to see this screen")
		}
		return nil, s.Reply(ctx, message.RequestID, message.Text)
	case "stop":
		return nil, s.Stop(message.RequestID)
	case "read":
		return nil, s.ReadActivityEntries([]string{message.RequestID})
	case "pause":
		_, err := s.Pause(ctx, time.Duration(message.Minutes)*time.Minute)
		return nil, err
	case "resume":
		return nil, s.Resume()
	case "leave": // The person disconnects this phone on the phone.
		return nil, s.phones.Remove(session.phone.ID)
	default:
		return nil, errors.New("your Mac does not know this yet, so update Team Relay there")
	}
}
