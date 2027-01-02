package receiver

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

// maxPause keeps a mistyped number from hiding someone for good. A pause without
// an end lasts until the person resumes.
const maxPause = 7 * 24 * time.Hour

var errPauseShortened = errors.New("a pause cannot be shortened while a teammate's request runs")

// Pause is that this device takes no new requests. Its person can still ask
// others. Until is nil when it lasts until they resume.
type Pause struct {
	Until *time.Time `json:"until,omitempty"`
}

func (p *Pause) active(now time.Time) bool {
	return p != nil && (p.Until == nil || now.Before(*p.Until))
}

func pausePath(stateDir string) string { return filepath.Join(stateDir, "pause.json") }

// ReadPause returns the pause that is on now, or nil.
func ReadPause(stateDir string) (*Pause, error) {
	data, err := privatefs.ReadFile(pausePath(stateDir))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read pause: %w", err)
	}
	var pause Pause
	if err := json.Unmarshal(data, &pause); err != nil {
		return nil, fmt.Errorf("decode pause: %w", err)
	}
	if !pause.active(time.Now()) {
		return nil, nil
	}
	return &pause, nil
}

func (s *Service) stateDir() string { return filepath.Dir(s.pending.path) }

// paused errs on the side of not taking requests: a pause that cannot be read is
// one somebody asked for.
func (s *Service) paused() bool {
	pause, err := ReadPause(s.stateDir())
	if err != nil {
		s.logger.Warn("read pause failed, so no requests are taken", "error", relayruntime.SafeSummary(err.Error()))
		return true
	}
	return pause != nil
}

// Pause stops new requests for a while, or until Resume when duration is zero.
// What runs or was allowed by the person goes on. An agent that runs may be able to
// reach this, so only the person can bring the end closer meanwhile.
func (s *Service) Pause(ctx context.Context, duration time.Duration) (Pause, error) {
	if duration < 0 || duration > maxPause {
		return Pause{}, errors.New("a pause lasts at most 7 days, or until you resume")
	}
	var pause Pause
	if duration > 0 {
		until := time.Now().UTC().Add(duration)
		pause.Until = &until
	}
	data, err := json.Marshal(pause)
	if err != nil {
		return Pause{}, err
	}
	// A saved approval must not start a request after this returns.
	s.approvalDecisionMu.Lock()
	defer s.approvalDecisionMu.Unlock()
	if pause.Until != nil && s.hasActiveExecution() && !byPerson(ctx) {
		current, err := ReadPause(s.stateDir())
		if err != nil || current != nil && (current.Until == nil || pause.Until.Before(*current.Until)) {
			return Pause{}, errPauseShortened
		}
	}
	if err := privatefs.AtomicWriteFile(pausePath(s.stateDir()), data, 0o600); err != nil {
		return Pause{}, fmt.Errorf("save pause: %w", err)
	}
	s.publishPause()
	return pause, nil
}

func (s *Service) Resume() error {
	if err := privatefs.Remove(pausePath(s.stateDir())); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("remove pause: %w", err)
	}
	s.publishPause()
	return nil
}

// publishPause tells the relay now instead of at the next heartbeat.
func (s *Service) publishPause() {
	select {
	case s.pauseChanged <- struct{}{}:
	default:
	}
}
