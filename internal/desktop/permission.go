package desktop

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/config"
	"github.com/mohitbadwal/team-relay/internal/lifecycle"
)

// setPermission changes what an approved request may do on this machine, then
// restarts the connection. It needs no new invitation.
func (a app) setPermission(ctx context.Context, mode string) (any, error) {
	if err := a.checkConnectionOwner(ctx); err != nil {
		return nil, err
	}
	if err := a.savePermission(ctx, mode); err != nil {
		return nil, err
	}
	var output bytes.Buffer
	if err := lifecycle.Run(ctx, "receiver", "restart", a.serviceConfig, false, &output, &output); err != nil {
		return nil, fmt.Errorf("permissions saved; could not restart your connection: %w", err)
	}
	if err := a.waitReady(ctx); err != nil {
		return nil, fmt.Errorf("permissions saved, but %w", err)
	}
	return map[string]any{"permission": mode}, nil
}

// savePermission changes the relay and the local file together. The relay
// refuses a device whose heartbeat claims another profile than its own, so a
// failure on one side restores the other.
func (a app) savePermission(ctx context.Context, mode string) error {
	// The restart would end a teammate's run. This also must not be a way for that
	// run to give itself more permissions.
	if a.controlStatus(ctx, "/v1/pending") == http.StatusLocked {
		return errors.New("your agent is working on a teammate's request. Wait until it is done, or stop it, then change the permissions")
	}
	cfg, err := config.Load(a.settings.ConfigPath)
	if err != nil {
		return err
	}
	profile := cfg.Profiles[cfg.Receiver.Profile]
	previous := profile.Policy.Mode
	switch {
	case mode != "read_only" && mode != "guarded_write":
		return errors.New("choose read_only or guarded_write")
	case previous != "read_only" && previous != "guarded_write":
		return errors.New("this machine uses custom permissions; change them in config.yaml")
	case mode == "read_only" && profile.Runtime == "codex":
		return errors.New("Codex cannot run read-only, because its shell cannot be turned off")
	}
	relay, err := a.relay()
	if err != nil {
		return err
	}
	// Undoing has to work even when the action used up its 90 seconds.
	undo, cancel := context.WithTimeout(context.WithoutCancel(ctx), 100*time.Second)
	defer cancel()
	if err := relay.SetPermissionProfile(ctx, mode); err != nil {
		var refused *client.Error
		if errors.As(err, &refused) && refused.StatusCode == http.StatusNotFound {
			return errors.New("your team's relay is too old to change permissions. Ask your admin to update it, then try again. Nothing was changed")
		}
		_ = relay.SetPermissionProfile(undo, previous) // Only the answer may have been lost.
		return fmt.Errorf("could not change the permissions: %w", err)
	}
	err = config.SetPolicyMode(a.settings.ConfigPath, mode)
	if err == nil {
		if _, err = command(ctx, nil, a.settings.Executable, "--config", a.settings.ConfigPath, "--state-dir", a.settings.StateDir, "doctor"); err == nil {
			return nil
		}
	}
	err = fmt.Errorf("your agent cannot run with these permissions, so they were not changed: %w", err)
	return errors.Join(err, config.SetPolicyMode(a.settings.ConfigPath, previous), relay.SetPermissionProfile(undo, previous))
}
