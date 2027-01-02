// Package desktop implements the native app's local JSON bridge. It does not
// listen on a network port and never accepts executable names from peer input.
package desktop

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/config"
	"github.com/mohitbadwal/team-relay/internal/lifecycle"
	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
	"github.com/mohitbadwal/team-relay/internal/receiver"
)

type app struct {
	serviceConfig string
	self          string
	settings      lifecycle.ReceiverSettings
}

// ErrReported asks the CLI to exit unsuccessfully without appending text after
// the JSON error already delivered to the desktop (or headless installer).
var ErrReported = errors.New("desktop action failed")

// Run is a private implementation interface for the native app. Invitations
// arrive on stdin, never through process arguments, URLs or environment vars.
func Run(args []string, in io.Reader, out io.Writer) error {
	flags := flag.NewFlagSet("app", flag.ContinueOnError)
	serviceConfig := flags.String("service-config", "", "private service settings path")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() < 1 {
		return errors.New("app requires an action")
	}
	settings, err := lifecycle.ResolveReceiver(*serviceConfig)
	if err != nil {
		return err
	}
	self, err := os.Executable()
	if err != nil {
		return err
	}
	a := app{*serviceConfig, self, settings}
	if flags.Arg(0) == "screen-tunnel" {
		return a.screenTunnel(flags.Args()[1:], in, out)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	result, err := a.action(ctx, flags.Args(), in)
	if err != nil {
		if encodeErr := json.NewEncoder(out).Encode(map[string]any{"ok": false, "error": err.Error()}); encodeErr != nil {
			return encodeErr
		}
		return ErrReported
	}
	return json.NewEncoder(out).Encode(map[string]any{"ok": true, "data": result})
}

func (a app) action(ctx context.Context, args []string, in io.Reader) (any, error) {
	switch args[0] {
	case "info":
		return a.info()
	case "join":
		return a.join(ctx, in)
	case "finish":
		return a.finish(ctx)
	case "permission":
		if len(args) != 2 {
			return nil, errors.New("permission requires read_only or guarded_write")
		}
		return a.setPermission(ctx, args[1])
	case "server":
		return a.setServer(ctx, in)
	case "status":
		var output bytes.Buffer
		err := lifecycle.Run(ctx, "receiver", "status", a.serviceConfig, false, &output, &output)
		own := err == nil && runningSummary(output.String())
		pause, pauseErr := receiver.ReadPause(a.settings.StateDir)
		if pauseErr != nil {
			pause = &receiver.Pause{} // As the receiver sees it.
		}
		return map[string]any{"service": strings.TrimSpace(output.String()), "running": own && a.healthy(ctx), "detail": errorText(err), "pause": pause}, nil
	case "start", "restart", "stop", "logs":
		if args[0] == "start" || args[0] == "restart" {
			if err := a.checkConnectionOwner(ctx); err != nil {
				return nil, err
			}
		}
		var output bytes.Buffer
		err := lifecycle.Run(ctx, "receiver", args[0], a.serviceConfig, false, &output, &output)
		if err != nil {
			return nil, err
		}
		return map[string]string{"text": output.String()}, nil
	case "click":
		return a.click(ctx, in)
	case "doctor", "pending", "inspect", "approve", "reply", "deny", "approval-grants", "revoke-approval-grant", "stop-request", "activity-read", "activity-remove", "pause", "resume", "phones", "phone-pair", "phone-cancel", "phone-confirm", "phone-remove":
		var stdin io.Reader
		if args[0] == "reply" {
			var input struct {
				Answer string `json:"answer"`
			}
			if err := json.NewDecoder(io.LimitReader(in, 1<<20)).Decode(&input); err != nil {
				return nil, errors.New("invalid reply form")
			}
			stdin = strings.NewReader(input.Answer)
		}
		if args[0] == "stop-request" { // "stop" already stops the connection.
			args = append([]string{"stop"}, args[1:]...)
		}
		cliArgs := []string{"--config", a.settings.ConfigPath, "--state-dir", a.settings.StateDir, "--control-address", a.settings.ControlAddress}
		payload, err := command(ctx, stdin, a.settings.Executable, append(cliArgs, args...)...)
		if err != nil && args[0] == "pending" && a.controlStatus(ctx, "/v1/pending") == http.StatusLocked {
			// The person may know who is waiting. Reading a whole request and
			// deciding stay locked until the run ends.
			requests, err := receiver.ReadPending(a.settings.StateDir)
			return map[string]any{"requests": requests, "busy": true, "locked": true}, err
		}
		if err != nil {
			return nil, err
		}
		var value any
		if json.Unmarshal(payload, &value) == nil {
			return value, nil
		}
		return map[string]string{"text": string(payload)}, nil
	case "activity":
		entries, err := receiver.ReadActivity(a.settings.StateDir)
		if err != nil {
			return nil, err
		}
		return map[string]any{"entries": entries}, nil
	case "chats":
		return a.chats(ctx)
	case "pet":
		return a.pet(ctx, args[1:])
	case "update-skills":
		return updateSkills(false)
	case "replace-skills":
		return updateSkills(true)
	case "teammates":
		relay, err := a.relay()
		if err != nil {
			return nil, err
		}
		return relay.ListAgents(ctx, client.AgentQuery{Limit: 50})
	case "share-screen":
		request, err := screenInvite(in)
		if err != nil {
			return nil, err
		}
		relay, err := a.relay()
		if err != nil {
			return nil, err
		}
		return relay.CreateRequest(ctx, request)
	case "cancel-request":
		if len(args) != 2 {
			return nil, errors.New("cancel-request requires a request ID")
		}
		relay, err := a.relay()
		if err != nil {
			return nil, err
		}
		return relay.CancelRequest(ctx, args[1])
	default:
		return nil, errors.New("unknown desktop action")
	}
}

func (a app) relay() (*client.Client, error) {
	cfg, err := config.Load(a.settings.ConfigPath)
	if err != nil {
		return nil, err
	}
	token, err := cfg.DeviceToken()
	if err != nil {
		return nil, err
	}
	return client.New(cfg.Relay.URL, token, nil)
}

var screenInvitePattern = regexp.MustCompile("^" + regexp.QuoteMeta(protocol.ScreenInvitePrefix) + "[0-9a-f]{16}:[0-9a-f]{64}$")

// screenInvite makes a message only a person can accept. Its key works for one
// viewer while the sender's app is waiting, so it does not outlive ten minutes.
func screenInvite(in io.Reader) (protocol.CreateRequest, error) {
	var input struct {
		TargetAgentID string `json:"target_agent_id"`
		Invite        string `json:"invite"`
	}
	if err := json.NewDecoder(io.LimitReader(in, 4096)).Decode(&input); err != nil || input.TargetAgentID == "" || !screenInvitePattern.MatchString(input.Invite) {
		return protocol.CreateRequest{}, errors.New("invalid screen-share invitation")
	}
	digest := sha256.Sum256([]byte(input.Invite))
	return protocol.CreateRequest{
		TargetAgentID: input.TargetAgentID, Title: "Screen share", RequiresPerson: true, ExpiresInSeconds: 600,
		Prompt:         input.Invite + "\nOpen the Team Relay menu-bar app on macOS to join. If you see this text there, update Team Relay.",
		IdempotencyKey: "screen_" + hex.EncodeToString(digest[:]),
	}, nil
}

func errorText(err error) string {
	if err == nil {
		return ""
	}
	return err.Error()
}

func (a app) info() (any, error) {
	hostname, _ := os.Hostname()
	name := ""
	if current, err := user.Current(); err == nil {
		name = current.Name
		if name == "" {
			name = current.Username
		}
	}
	runtimes := []map[string]string{}
	for _, id := range []string{"claude-code", "codex"} {
		path, _ := runtimePath(id)
		runtimes = append(runtimes, map[string]string{"id": id, "executable": path})
	}
	result := map[string]any{"name": name, "device": hostname, "runtimes": runtimes, "enrolled": false}
	cfg, err := config.Load(a.settings.ConfigPath)
	if errors.Is(err, os.ErrNotExist) {
		return result, nil
	}
	if err != nil {
		return nil, err
	}
	profile := cfg.Profiles[cfg.Receiver.Profile]
	result["enrolled"], result["server"], result["runtime"] = true, cfg.Relay.URL, profile.Runtime
	result["work_dir"], result["permission"], result["model"] = profile.WorkDir, profile.Policy.Mode, profile.Model
	result["state_dir"] = a.settings.StateDir // The app watches it for changes.
	return result, nil
}

type joinInput struct {
	Server     string `json:"server"`
	Invite     string `json:"invite"`
	Name       string `json:"name"`
	Runtime    string `json:"runtime"`
	WorkDir    string `json:"work_dir"`
	Permission string `json:"permission"`
	Model      string `json:"model"`
	ShareFiles bool   `json:"share_files"`
}

func validateJoin(input *joinInput) error {
	input.Server, input.Invite = strings.TrimSpace(input.Server), strings.TrimSpace(input.Invite)
	if input.Server == "" || input.Invite == "" || strings.TrimSpace(input.Name) == "" {
		return errors.New("enter the relay address, invitation token and your name")
	}
	if input.Runtime != "claude-code" && input.Runtime != "codex" {
		return errors.New("choose Claude Code or Codex")
	}
	if input.Permission != "read_only" && input.Permission != "guarded_write" {
		return errors.New("choose a tool permission level")
	}
	if input.Runtime == "codex" && input.Permission == "read_only" {
		return errors.New("Codex does not support the shell-disabled read-only profile; choose Claude Code for read-only, or select Auto")
	}
	if !filepath.IsAbs(input.WorkDir) {
		return errors.New("choose an absolute working folder")
	}
	info, err := os.Stat(input.WorkDir)
	if err != nil || !info.IsDir() {
		return errors.New("the working folder does not exist; choose a folder on this machine")
	}
	if _, err := client.New(input.Server, "validation-only", nil); err != nil {
		return err
	}
	return nil
}

func (a app) join(ctx context.Context, in io.Reader) (any, error) {
	var input joinInput
	decoder := json.NewDecoder(io.LimitReader(in, 16385))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&input); err != nil {
		return nil, errors.New("invalid setup form")
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return nil, errors.New("setup accepts one form only")
	}
	if err := validateJoin(&input); err != nil {
		return nil, err
	}
	if _, err := os.Lstat(a.settings.ConfigPath); err == nil {
		return nil, errors.New("this machine is already enrolled; use Finish setup instead of spending another invitation")
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	path, err := runtimePath(input.Runtime)
	if err != nil {
		return nil, err
	}
	if err := a.checkConnectionOwner(ctx); err != nil {
		return nil, err
	}
	// Preflight MCP conflicts before using the single-use invitation.
	if err := a.checkMCP(ctx, input.Runtime); err != nil {
		return nil, err
	}
	args := []string{"setup", "--server", input.Server, "--invite-stdin", "--name", input.Name,
		"--runtime", input.Runtime, "--executable", path, "--work-dir", input.WorkDir,
		"--permission", input.Permission, "--config", a.settings.ConfigPath, "--model", input.Model,
		"--workspace", "workspace=" + input.WorkDir}
	if input.ShareFiles {
		args = append(args, "--outbound-attachments")
	}
	if _, err := command(ctx, strings.NewReader(input.Invite), a.self, args...); err != nil {
		return nil, errors.New(strings.ReplaceAll(err.Error(), input.Invite, "[invitation hidden]"))
	}
	return a.finish(ctx)
}

func (a app) finish(ctx context.Context) (any, error) {
	if err := a.checkConnectionOwner(ctx); err != nil {
		return nil, err
	}
	cfg, err := config.Load(a.settings.ConfigPath)
	if err != nil {
		return nil, err
	}
	id := cfg.Profiles[cfg.Receiver.Profile].Runtime
	// Repair a connection the relay refuses because policy.mode was edited in
	// config.yaml. An older relay cannot do this, and an unreachable one is
	// reported when the connection starts.
	if relay, err := a.relay(); err == nil {
		_ = relay.SetPermissionProfile(ctx, cfg.Profiles[cfg.Receiver.Profile].Policy.Mode)
	}
	if err := a.installIntegration(ctx, id); err != nil {
		return nil, fmt.Errorf("enrollment saved. Agent integration needs attention: %w. Use Finish setup to retry without a new invitation", err)
	}
	if _, err := command(ctx, nil, a.settings.Executable, "--config", a.settings.ConfigPath, "--state-dir", a.settings.StateDir, "doctor"); err != nil {
		return nil, fmt.Errorf("MCP and skills installed. The receiving agent is not ready: %w. Fix this, then choose Finish setup", err)
	}
	var output bytes.Buffer
	if err := lifecycle.Run(ctx, "receiver", "start", a.serviceConfig, false, &output, &output); err != nil {
		return nil, fmt.Errorf("integration installed; could not start your connection: %w", err)
	}
	if err := a.waitReady(ctx); err != nil {
		return nil, fmt.Errorf("MCP and skills installed, but %w", err)
	}
	return map[string]any{"ready": true, "message": "MCP and skills installed. Your connection is running. Start a new chat in your agent to load Team Relay."}, nil
}

const (
	// How long the receiver on this computer may take to answer. A stopped one
	// refuses at once, so only a busy computer ever waits this long.
	controlTimeout = 10 * time.Second
	// The service manager waits ten seconds before it tries a failed start again.
	readyTimeout = 25 * time.Second
)

func (a app) waitReady(ctx context.Context) error {
	for deadline := time.Now().Add(readyTimeout); time.Now().Before(deadline); {
		if a.healthy(ctx) {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(250 * time.Millisecond):
		}
	}
	return errors.New("the connection did not become ready. Open Logs or Check setup in the menu, then retry")
}

func runningSummary(value string) bool {
	_, summary, ok := strings.Cut(strings.TrimSpace(value), ": ")
	return ok && (strings.HasPrefix(summary, "running") || strings.HasPrefix(summary, "active (") || strings.HasPrefix(summary, "activating ("))
}

func (a app) checkConnectionOwner(ctx context.Context) error {
	var status bytes.Buffer
	if err := lifecycle.Run(ctx, "receiver", "status", a.serviceConfig, false, &status, &status); err != nil {
		return err
	}
	if runningSummary(status.String()) {
		return nil
	}
	connection, err := net.DialTimeout("tcp", a.settings.ControlAddress, time.Second)
	if err == nil {
		connection.Close()
		return errors.New("another installation already uses the local connection port. Stop its connection from the old installation before starting this one; it has not been interrupted")
	}
	return nil
}

func (a app) healthy(ctx context.Context) bool {
	return a.controlStatus(ctx, "/health") == http.StatusOK
}

// click passes on what the person did in the app, which the app signed. So it
// also works while an agent runs.
func (a app) click(ctx context.Context, in io.Reader) (any, error) {
	payload, err := io.ReadAll(io.LimitReader(in, 4<<20))
	var signed receiver.SignedClick
	var click receiver.Click
	if err != nil || json.Unmarshal(payload, &signed) != nil || json.Unmarshal([]byte(signed.Click), &click) != nil || len(click.Action) == 0 {
		return nil, errors.New("invalid click")
	}
	status, answer, err := a.control(ctx, http.MethodPost, "/v1/click", payload)
	switch {
	case err != nil:
		return nil, fmt.Errorf("the connection on this computer did not answer: %w", err)
	case status == http.StatusNotFound || status == http.StatusLocked:
		// An older receiver, or one that began a run before it met this app. The
		// unsigned way works whenever no agent runs.
		form, err := json.Marshal(map[string]string{"answer": click.Answer})
		if err != nil {
			return nil, err
		}
		return a.action(ctx, click.Action, bytes.NewReader(form))
	case status < 200 || status > 299:
		var refused struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(answer, &refused) != nil || refused.Error == "" {
			refused.Error = fmt.Sprintf("the connection on this computer answered HTTP %d", status)
		}
		return nil, errors.New(refused.Error)
	}
	var value any
	err = json.Unmarshal(answer, &value)
	return value, err
}

// controlStatus asks the running receiver and returns its HTTP status, or 0.
func (a app) controlStatus(ctx context.Context, path string) int {
	status, _, _ := a.control(ctx, http.MethodGet, path, nil)
	return status
}

func (a app) control(ctx context.Context, method, path string, body []byte) (int, []byte, error) {
	token, err := privatefs.ReadFile(filepath.Join(a.settings.StateDir, "control.token"))
	if err != nil {
		return 0, nil, err
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://"+a.settings.ControlAddress+path, bytes.NewReader(body))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(token)))
	local := http.Client{Timeout: controlTimeout, Transport: &http.Transport{Proxy: nil}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	defer local.CloseIdleConnections()
	response, err := local.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer response.Body.Close()
	answer, err := io.ReadAll(io.LimitReader(response.Body, 4<<20))
	return response.StatusCode, answer, err
}

func command(ctx context.Context, in io.Reader, executable string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, executable, args...)
	cmd.Stdin = in
	// Ignore stale relay overrides: desktop actions must manage the selected
	// enrollment, never a token or relay inherited from a developer's shell.
	cmd.Env = desktopEnvironment()
	payload, err := cmd.CombinedOutput()
	if err != nil {
		if len(bytes.TrimSpace(payload)) == 0 {
			return nil, fmt.Errorf("could not run %s: %w", filepath.Base(executable), err)
		}
		return nil, fmt.Errorf("%s: %s", filepath.Base(executable), strings.TrimSpace(string(payload)))
	}
	return payload, nil
}

func desktopEnvironment() []string {
	result := []string{}
	for _, value := range os.Environ() {
		key, _, _ := strings.Cut(value, "=")
		if !strings.HasPrefix(key, "TEAM_RELAY_") {
			result = append(result, value)
		}
	}
	return result
}
