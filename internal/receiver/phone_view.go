package receiver

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/mohitbadwal/team-relay/internal/protocol"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

const maxPhoneActivity = 50

// phoneState is all that a phone shows, except long texts, which it asks for.
type phoneState struct {
	Mac      string          `json:"mac"`
	Agent    string          `json:"agent"`
	Folder   string          `json:"folder"`
	Policy   string          `json:"policy"`
	Busy     bool            `json:"busy"`
	Pause    *Pause          `json:"pause,omitempty"`
	Requests []phoneRequest  `json:"requests"`
	Activity []phoneActivity `json:"activity"`
}

type phoneRequest struct {
	PendingRecord
	Screen bool `json:"screen,omitempty"` // Only a Mac can show it.
}

type phoneActivity struct {
	ActivityEntry
	HasAnswer bool `json:"has_answer,omitempty"`
}

func (s *Service) phoneState() (phoneState, error) {
	heartbeat := s.currentHeartbeat()
	state := phoneState{Mac: heartbeat.DeviceName, Agent: heartbeat.Runtime.DisplayName, Folder: s.workDir, Policy: string(heartbeat.PermissionMode), Busy: s.hasActiveExecution(), Requests: []phoneRequest{}, Activity: []phoneActivity{}}
	var err error
	if state.Pause, err = ReadPause(s.stateDir()); err != nil {
		return state, err
	}
	for _, record := range s.pending.List() {
		request := phoneRequest{PendingRecord: record}
		if isScreenInvite(record.Notice) { // The text has the key to the screen.
			request.Screen, request.Notice.PromptPreview = true, ""
		}
		state.Requests = append(state.Requests, request)
	}
	entries, err := ReadActivity(s.stateDir())
	if err != nil {
		return state, err
	}
	for _, entry := range entries[:min(len(entries), maxPhoneActivity)] {
		shown := phoneActivity{ActivityEntry: entry, HasAnswer: entry.Answer != ""}
		shown.Answer, shown.SessionID = "", ""
		if shown.HasAnswer {
			shown.Steps = nil
		}
		state.Activity = append(state.Activity, shown)
	}
	return state, nil
}

func isScreenInvite(notice protocol.RequestNotice) bool {
	return strings.HasPrefix(notice.PromptPreview, protocol.ScreenInvitePrefix)
}

// servePhone sends what changed and answers what the phone asks. For now a phone
// can only read.
func (s *Service) servePhone(ctx context.Context, session *phoneSession) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		defer session.conn.Close() // Ends the reading below.
		// ponytail: compares once a second while a phone is connected; signal changes if that ever costs something.
		ticker := time.NewTicker(phoneStateInterval)
		defer ticker.Stop()
		var last []byte
		for {
			state, err := s.phoneState()
			if err != nil {
				s.logger.Warn("read the state for a phone failed", "error", relayruntime.SafeSummary(err.Error()))
			} else if now, err := json.Marshal(state); err == nil && !bytes.Equal(now, last) {
				if session.write(map[string]json.RawMessage{"state": now}) != nil {
					return
				}
				last = now
			}
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
		}
	}()
	for {
		message, err := session.read()
		if err != nil {
			return
		}
		answer := map[string]any{"id": message.ID}
		if value, err := s.answerPhone(ctx, message); err != nil {
			answer["error"] = relayruntime.SafeSummary(err.Error())
		} else {
			answer["value"] = value
		}
		if session.write(answer) != nil {
			return
		}
	}
}

func (s *Service) answerPhone(ctx context.Context, message phoneMessage) (any, error) {
	switch message.Do {
	case "ping":
		return "pong", nil
	case "request": // All of its text.
		record, ok := s.pending.Get(message.RequestID)
		if ok && isScreenInvite(record.Notice) {
			return nil, errors.New("open your Mac to see this screen")
		}
		ctx, cancel := context.WithTimeout(ctx, phoneAskTime) // Nothing else is read meanwhile, not even the relay's pongs.
		defer cancel()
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
	default:
		return nil, errors.New("your Mac does not know this yet, so update Team Relay there")
	}
}
