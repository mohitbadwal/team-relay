package desktop

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"

	"github.com/mohitbadwal/team-relay/internal/auth"
	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/config"
	"github.com/mohitbadwal/team-relay/internal/lifecycle"
	"github.com/mohitbadwal/team-relay/internal/privatefs"
)

type serverInput struct {
	Server string `json:"server"`
	// Invite joins a server that does not know this machine. Without it, the
	// server is the same one at a new address and gets the present credential.
	Invite string `json:"invite"`
}

// setServer changes which relay this machine uses, then restarts the connection.
func (a app) setServer(ctx context.Context, in io.Reader) (any, error) {
	var input serverInput
	if err := json.NewDecoder(io.LimitReader(in, 16384)).Decode(&input); err != nil {
		return nil, errors.New("invalid server form")
	}
	if err := a.checkConnectionOwner(ctx); err != nil {
		return nil, err
	}
	if err := a.saveServer(ctx, input); err != nil {
		return nil, err
	}
	var output bytes.Buffer
	if err := lifecycle.Run(ctx, "receiver", "restart", a.serviceConfig, false, &output, &output); err != nil {
		return nil, fmt.Errorf("server saved; could not restart your connection: %w", err)
	}
	if err := a.waitReady(ctx); err != nil {
		return nil, fmt.Errorf("server saved, but %w", err)
	}
	return a.info()
}

// saveServer changes the config only after the new server accepted this
// machine. The previous credential stays in its own file.
func (a app) saveServer(ctx context.Context, input serverInput) error {
	// As for permissions: a teammate's run must not be cut off, or do this itself.
	if a.controlStatus(ctx, "/v1/pending") == http.StatusLocked {
		return errors.New("your agent is working on a teammate's request. Wait until it is done, or stop it, then change the server")
	}
	cfg, err := config.Load(a.settings.ConfigPath)
	if err != nil {
		return err
	}
	server, invite := strings.TrimRight(strings.TrimSpace(input.Server), "/"), strings.TrimSpace(input.Invite)
	if server == "" {
		return errors.New("enter the server address")
	}
	if invite == "" && server == strings.TrimRight(cfg.Relay.URL, "/") {
		return errors.New("this is already your server address")
	}
	if err := client.CheckServer(ctx, server); err != nil {
		return fmt.Errorf("no Team Relay server answers at %s, so nothing was changed: %w", server, err)
	}
	tokenFile := cfg.Relay.TokenFile
	if invite != "" {
		if tokenFile, err = a.joinServer(ctx, cfg, server, invite); err != nil {
			return fmt.Errorf("could not join %s, so you are still on your present server: %w", server, err)
		}
	} else {
		token, err := cfg.DeviceToken()
		if err != nil {
			return err
		}
		relay, err := client.New(server, token, nil)
		if err != nil {
			return err
		}
		var refused *client.Error
		if err := relay.CheckCredential(ctx); errors.As(err, &refused) && refused.StatusCode == http.StatusUnauthorized {
			return errors.New("that server does not know this computer, so nothing was changed. If it is another server, choose that and enter an invitation from its admin")
		} else if err != nil {
			return fmt.Errorf("could not check the new address, so nothing was changed: %w", err)
		}
	}
	return config.SetServer(a.settings.ConfigPath, server, tokenFile)
}

// joinServer enrolls this machine at another server with a new credential, and
// returns the file that holds it. If an answer is lost, the same invitation
// finds the same file and so repeats the same enrollment.
func (a app) joinServer(ctx context.Context, cfg config.Config, server, invite string) (string, error) {
	profile := cfg.Profiles[cfg.Receiver.Profile]
	if profile.Runtime != "claude-code" && profile.Runtime != "codex" {
		return "", errors.New("this computer uses an external agent; join with the setup command instead")
	}
	path := filepath.Join(filepath.Dir(a.settings.ConfigPath), "device-token-"+auth.Hash(server + "\x00" + invite)[:12])
	payload, err := privatefs.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		var token string
		if token, err = auth.NewToken(auth.TokenDevice); err == nil {
			payload, err = []byte(token), privatefs.WriteNewFile(path, []byte(token), 0o600)
		}
	}
	if err != nil {
		return "", err
	}
	relay, err := client.New(server, invite, nil)
	if err != nil {
		return "", err
	}
	_, err = relay.Enroll(ctx, client.EnrollmentRequest{
		DisplayName: cfg.Receiver.DisplayName, DeviceName: cfg.Receiver.DeviceName, Runtime: profile.Runtime, PermissionProfile: profile.Policy.Mode,
		DeviceTokenHash: auth.Hash(string(payload)), IdempotencyKey: "tr_enroll_" + auth.Hash("enroll\x00"+string(payload)),
	})
	return path, err
}
