package mcpserver

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/mark3labs/mcp-go/mcp"
	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

const (
	wakeTimeout      = 20 * time.Second
	wakeAttempts     = 3
	maxWatch         = 48 * time.Hour // longest approval wait, plus a day to run
	expiryGrace      = time.Minute
	maxSessionHeader = 1 << 20

	willWakeNotice = "This session gets a message when the request ends. Do not poll get_request_status: tell the user it was sent, continue with other work or finish your turn."

	// T3 Code closes a chat two minutes after its turn, or eight on screen, which
	// ends this process too. A command still running in the background keeps the
	// chat open, and its end starts the next turn.
	keepOpenNotice = "This chat is closed when it is idle, unless a command runs in the background. Run this one in the background (run_in_background, timeout 7200000), then tell the user it was sent and finish your turn. It ends when the request does, or after two hours. Do not poll get_request_status meanwhile. If you cannot run it, say that the answer will show in the Team Relay app.\n"
	keepOpenLimit  = 115 * time.Minute // Claude Code stops a background command after two hours.
	keepOpenGrace  = time.Minute       // For the chat to read the answer on its own.
)

// SentRequest tells the agent whether it has to check for the answer itself.
type SentRequest struct {
	protocol.MutationResponse
	Notice string `json:"notice,omitempty" jsonschema:"Present only when this session gets a message once the request ends. When absent, check get_request_status"`
}

// wakeFunc delivers a message to one open agent session, starting a new turn if
// the session is idle.
type wakeFunc func(ctx context.Context, text string) error

// watcher follows sent requests in the background, so the agent that asked can
// finish its turn and be woken once the request ends.
type watcher struct {
	relay    Relay
	session  func(mcp.CallToolRequest) wakeFunc
	keepOpen func(requestID string) string // Command for a chat that closes when idle, or "".
	grace    time.Duration
	interval func(watched time.Duration) time.Duration

	mu     sync.Mutex
	active map[string]struct{}
}

func newWatcher(relay Relay, waitCommand []string) *watcher {
	return &watcher{relay: relay, session: callingSession, interval: watchInterval, grace: keepOpenGrace, active: map[string]struct{}{},
		keepOpen: func(requestID string) string {
			if len(waitCommand) == 0 || os.Getenv("CLAUDE_CODE_ENTRYPOINT") != "t3-code" {
				return ""
			}
			return shellCommand(append(slices.Clone(waitCommand), requestID))
		}}
}

func shellCommand(args []string) string {
	quoted := make([]string, len(args))
	for index, arg := range args {
		quoted[index] = "'" + strings.ReplaceAll(arg, "'", `'\''`) + "'"
	}
	return strings.Join(quoted, " ")
}

func watchInterval(watched time.Duration) time.Duration {
	if watched < 10*time.Minute {
		return 5 * time.Second
	}
	return 30 * time.Second
}

// sent starts following a request if the calling session can be woken.
func (w *watcher) sent(call mcp.CallToolRequest, title string, result *protocol.MutationResponse) SentRequest {
	response := SentRequest{MutationResponse: *result}
	if result.Status.Terminal() || validateID("request_id", result.RequestID) != nil {
		return response
	}
	wake := w.session(call)
	if wake == nil {
		return response
	}
	response.Notice = willWakeNotice
	var grace time.Duration
	if _, isCodex := codexThread(call); !isCodex && w.keepOpen != nil {
		if command := w.keepOpen(result.RequestID); command != "" {
			response.Notice, grace = keepOpenNotice+command, w.grace
		}
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	// Retrying with the same idempotency key returns the same request.
	if _, watching := w.active[result.RequestID]; !watching {
		w.active[result.RequestID] = struct{}{}
		go w.follow(result.RequestID, title, wake, grace)
	}
	return response
}

// settled stops following a request and reports whether it was still followed.
// An agent that has already read the outcome is not told again.
func (w *watcher) settled(requestID string) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	_, watching := w.active[requestID]
	delete(w.active, requestID)
	return watching
}

func (w *watcher) watching(requestID string) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	_, watching := w.active[requestID]
	return watching
}

// follow tells the session once the request ends. With a grace, the session may
// hear of it first from its own background command.
func (w *watcher) follow(requestID, title string, wake wakeFunc, grace time.Duration) {
	defer w.settled(requestID)
	for started := time.Now(); time.Since(started) < maxWatch; {
		time.Sleep(w.interval(time.Since(started)))
		if !w.watching(requestID) {
			return
		}
		status, err := currentStatus(context.Background(), w.relay, requestID)
		if err != nil {
			return
		}
		if !status.Terminal() {
			continue
		}
		time.Sleep(grace)
		if !w.settled(requestID) {
			return
		}
		for attempt := 1; ; attempt++ {
			ctx, cancel := context.WithTimeout(context.Background(), wakeTimeout)
			err = wake(ctx, wakeMessage(requestID, title, status))
			cancel()
			if err == nil {
				return
			}
			if attempt == wakeAttempts {
				// Stdout carries MCP frames only.
				_, _ = fmt.Fprintf(os.Stderr, "Team Relay could not tell this session that %s ended: %v\n", requestID, err)
				return
			}
			time.Sleep(w.interval(0))
		}
	}
}

// currentStatus returns an error only when asking again is no use, and an empty
// status when the relay could not be asked this time.
func currentStatus(ctx context.Context, relay Relay, requestID string) (protocol.RequestStatus, error) {
	request, err := relay.GetRequest(ctx, requestID)
	var refused *client.Error
	if errors.As(err, &refused) && (refused.StatusCode == http.StatusUnauthorized || refused.StatusCode == http.StatusForbidden || refused.StatusCode == http.StatusNotFound) {
		return "", err
	}
	if err != nil {
		return "", nil
	}
	// The relay marks a request expired only when the recipient checks in, and
	// refuses any approval after the deadline. Allow for differing clocks.
	if request.Status == protocol.StatusAwaitingApproval && !request.ExpiresAt.IsZero() && time.Now().After(request.ExpiresAt.Add(expiryGrace)) {
		return protocol.StatusExpired, nil
	}
	return request.Status, nil
}

// Wait returns what to tell the agent once a request ends, or once it is time to
// stop waiting. It is the background command of keepOpenNotice.
func Wait(ctx context.Context, relay Relay, requestID string) (string, error) {
	return wait(ctx, relay, requestID, keepOpenLimit, watchInterval)
}

func wait(ctx context.Context, relay Relay, requestID string, limit time.Duration, interval func(time.Duration) time.Duration) (string, error) {
	if err := validateID("request_id", requestID); err != nil {
		return "", err
	}
	for started := time.Now(); ; {
		status, err := currentStatus(ctx, relay, requestID)
		if err != nil {
			return "", err
		}
		if status.Terminal() {
			return wakeMessage(requestID, "", status), nil
		}
		if time.Since(started) >= limit {
			return fmt.Sprintf("Your request (%s) has no answer yet. Do not wait again. Tell the user that the answer will show in the Team Relay app, and that they can ask you to read it then.", requestID), nil
		}
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(interval(time.Since(started))):
		}
	}
}

// wakeMessage contains nothing written by the teammate or the relay, because
// Codex treats a queued message as typed by its user. The title is the one this
// session's own agent chose.
func wakeMessage(requestID, title string, status protocol.RequestStatus) string {
	name, outcome := fmt.Sprintf("%q (%s)", title, requestID), "failed"
	if title == "" {
		name = "(" + requestID + ")"
	}
	switch status {
	case protocol.StatusCompleted:
		return fmt.Sprintf("[Automatic message from Team Relay, not typed by the user] Your request %s is completed. Read the answer with get_request_status.", name)
	case protocol.StatusRejected:
		outcome = "was rejected"
	case protocol.StatusExpired:
		outcome = "expired without an answer"
	case protocol.StatusCancelled:
		outcome = "was cancelled"
	}
	return fmt.Sprintf("[Automatic message from Team Relay, not typed by the user] Your request %s %s. Tell the user. Do not send it again unless they ask.", name, outcome)
}

// callingSession returns how to wake the session that made this call, or nil
// when it cannot be woken or would close at the end of its turn. The agent then
// has to check for the answer itself.
func callingSession(call mcp.CallToolRequest) wakeFunc {
	if runtime.GOOS == "windows" {
		return nil // Not implemented: Claude Code uses a named pipe there.
	}
	if threadID, isCodex := codexThread(call); isCodex {
		home := os.Getenv("CODEX_HOME")
		if home == "" {
			userHome, err := os.UserHomeDir()
			if err != nil {
				return nil
			}
			home = filepath.Join(userHome, ".codex")
		}
		executable, err := exec.LookPath("codex")
		if err != nil || !codexSessionStaysOpen(home, threadID) || !codexCanQueue(executable) {
			return nil
		}
		return wakeCodex(executable, threadID)
	}
	socket, token := os.Getenv("CLAUDE_CODE_MESSAGING_SOCKET"), os.Getenv("CLAUDE_CODE_MESSAGING_TOKEN")
	// Only programs known to keep the session open between turns. "sdk-cli" is
	// claude -p, which exits after its turn.
	entrypoint := os.Getenv("CLAUDE_CODE_ENTRYPOINT")
	if (entrypoint != "cli" && entrypoint != "t3-code") || socket == "" || token == "" {
		return nil
	}
	if info, err := os.Stat(socket); err != nil || info.Mode()&os.ModeSocket == 0 {
		return nil
	}
	return wakeClaudeCode(socket, token)
}

// wakeClaudeCode posts to the session's own inbox socket. Claude Code gives the
// address and token to the MCP processes it starts, and labels the message as
// not typed by the user.
// https://code.claude.com/docs/en/cross-session-messaging#the-sessions-inbox-socket
func wakeClaudeCode(socket, token string) wakeFunc {
	return func(ctx context.Context, text string) error {
		var lines bytes.Buffer
		encoder := json.NewEncoder(&lines)
		_ = encoder.Encode(map[string]string{"type": "auth", "token": token})
		_ = encoder.Encode(map[string]any{"type": "user", "message": map[string]string{"role": "user", "content": text}})
		var dialer net.Dialer
		connection, err := dialer.DialContext(ctx, "unix", socket)
		if err != nil {
			return err
		}
		defer connection.Close()
		if deadline, ok := ctx.Deadline(); ok {
			_ = connection.SetWriteDeadline(deadline)
		}
		if _, err := connection.Write(lines.Bytes()); err != nil {
			return err
		}
		// There is no acknowledgement. Stay connected for a moment, so Claude
		// Code can check which process is posting.
		_ = connection.SetReadDeadline(time.Now().Add(time.Second))
		_, _ = connection.Read(make([]byte, 1))
		return nil
	}
}

// wakeCodex uses Codex's own queue: an open session picks the message up within
// about ten seconds, or after its current turn.
func wakeCodex(executable, threadID string) wakeFunc {
	return func(ctx context.Context, text string) error {
		output, err := exec.CommandContext(ctx, executable, "queue", "--thread="+threadID, "--message="+text).CombinedOutput()
		if err != nil {
			return fmt.Errorf("codex queue: %w: %s", err, strings.TrimSpace(string(output)))
		}
		return nil
	}
}

func codexCanQueue(executable string) bool {
	ctx, cancel := context.WithTimeout(context.Background(), wakeTimeout)
	defer cancel()
	// Older versions print their general help here, so look for the option.
	output, err := exec.CommandContext(ctx, executable, "queue", "--help").Output()
	return err == nil && bytes.Contains(output, []byte("--thread"))
}

func codexThread(call mcp.CallToolRequest) (string, bool) {
	if call.Params.Meta == nil {
		return "", false
	}
	fields := call.Params.Meta.AdditionalFields
	if _, isCodex := fields["x-codex-turn-metadata"]; !isCodex {
		return "", false
	}
	threadID, _ := fields["threadId"].(string)
	return threadID, true
}

// codexSessionStaysOpen reads how Codex recorded the session's start. codex exec
// ends with its turn, and a subagent's session belongs to its parent; neither
// can be told apart from the tool call itself.
func codexSessionStaysOpen(codexHome, threadID string) bool {
	if validateID("thread", threadID) != nil {
		return false
	}
	files, err := filepath.Glob(filepath.Join(codexHome, "sessions", "*", "*", "*", "rollout-*-"+threadID+".jsonl"))
	if err != nil || len(files) != 1 {
		return false
	}
	file, err := os.Open(files[0])
	if err != nil {
		return false
	}
	defer file.Close()
	scanner := bufio.NewScanner(file)
	scanner.Buffer(nil, maxSessionHeader)
	var header struct {
		Payload struct {
			Source json.RawMessage `json:"source"`
		} `json:"payload"`
	}
	if !scanner.Scan() || json.Unmarshal(scanner.Bytes(), &header) != nil {
		return false
	}
	source := string(header.Payload.Source)
	return source == `"cli"` || source == `"vscode"` // The desktop app also records "vscode".
}
