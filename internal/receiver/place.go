package receiver

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

// NewChat as a Choice's session starts afresh instead of copying a chat.
const NewChat = "new"

// Place is the agent and folder a conversation is answered from. Only the
// recipient picks one; nothing in a request can.
type Place struct {
	RuntimeID string `json:"runtime"`
	WorkDir   string `json:"work_dir"`
}

// Choice is what the recipient picked for one request. An empty runtime or
// folder is the usual one.
type Choice struct {
	Place
	SessionID string
}

var errPlaceGone = errors.New("the folder or agent chosen for this conversation is no longer available")

// ChosenPlace returns where a conversation is answered when the recipient picked
// something else than the usual agent and folder.
func (c *Controller) ChosenPlace(conversationID string) (*Place, error) {
	return c.store.Place(conversationID)
}

// Choose sets where a conversation is answered from now on, and in which chat.
// The policy stays the recipient's own. The returned undo restores what was set.
func (c *Controller) Choose(ctx context.Context, conversationID string, choice Choice, readsOnly bool) (undo func() error, err error) {
	place, err := c.resolvePlace(choice.Place)
	if err != nil {
		return nil, err
	}
	adapter := c.adapter
	if place != nil {
		if adapter, err = c.build(*place); err != nil {
			return nil, err
		}
		capabilities, err := adapter.Probe(ctx)
		if err != nil {
			return nil, err
		}
		if !capabilities.Available {
			return nil, fmt.Errorf("%s is not ready: %s", capabilities.DisplayName, capabilities.Detail)
		}
		if err := relayruntime.ValidatePolicySupport(capabilities, adapter.ConfiguredPolicy()); err != nil {
			return nil, err
		}
		if readsOnly {
			policy, err := relayruntime.EffectivePolicy(adapter.ConfiguredPolicy(), readOnlyRun)
			if err != nil || !relayruntime.SupportsPolicy(capabilities, policy) {
				return nil, fmt.Errorf("this request may only read, which %s cannot guarantee", capabilities.DisplayName)
			}
		}
	}
	var session *relayruntime.SessionRef
	if choice.SessionID != NewChat {
		attacher, ok := adapter.(relayruntime.SessionAttacher)
		if !ok {
			return nil, fmt.Errorf("runtime %q cannot continue an existing session", adapter.ID())
		}
		attached, err := attacher.AttachSession(choice.SessionID)
		if err != nil {
			return nil, err
		}
		session = &attached
	}
	previousSession, err := c.store.Get(conversationID)
	if err != nil {
		return nil, err
	}
	previousPlace, err := c.store.Place(conversationID)
	if err != nil {
		return nil, err
	}
	if err := c.store.Bind(conversationID, session, place); err != nil {
		return nil, fmt.Errorf("persist the chosen chat: %w", err)
	}
	return func() error { return c.store.Bind(conversationID, previousSession, previousPlace) }, nil
}

// resolvePlace returns nil for the usual agent and folder.
func (c *Controller) resolvePlace(place Place) (*Place, error) {
	if place.RuntimeID = strings.TrimSpace(place.RuntimeID); place.RuntimeID == "" {
		place.RuntimeID = c.adapter.ID()
	}
	if strings.TrimSpace(place.WorkDir) == "" {
		place.WorkDir = c.workDir
	}
	if place.WorkDir = filepath.Clean(place.WorkDir); place == (Place{c.adapter.ID(), filepath.Clean(c.workDir)}) {
		return nil, nil
	}
	if c.build == nil {
		return nil, errors.New("this receiver answers only from its configured folder")
	}
	if info, err := os.Stat(place.WorkDir); !filepath.IsAbs(place.WorkDir) || err != nil || !info.IsDir() {
		return nil, errors.New("choose an existing folder")
	}
	return &place, nil
}

// adapterFor returns the runtime that answers a conversation.
func (c *Controller) adapterFor(conversationID string) (relayruntime.Adapter, error) {
	place, err := c.store.Place(conversationID)
	if err != nil || place == nil {
		return c.adapter, err
	}
	// The error goes to the requester, so it names no local folder.
	if info, err := os.Stat(place.WorkDir); c.build == nil || err != nil || !info.IsDir() {
		return nil, errPlaceGone
	}
	adapter, err := c.build(*place)
	if err != nil {
		return nil, errPlaceGone
	}
	return adapter, nil
}
