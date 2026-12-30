package runtime

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unicode"
)

const (
	MaxEventLineBytes  = 2 * 1024 * 1024
	MaxFinalTextBytes  = 128 * 1024
	MaxDiagnosticBytes = 64 * 1024
	MaxSummaryRunes    = 320
)

var sensitiveValue = regexp.MustCompile(`(?i)(authorization|api[ _-]?key|password|secret|token)(\s*[:=]\s*)([^\s,;]+)`)
var credentialValue = regexp.MustCompile(`\b(tr_(?:boot|admin|inv|dev)_|trl_|cbr_|ghp_|github_pat_|sk-)[A-Za-z0-9_-]+`)

func ValidateRunRequest(request RunRequest) error {
	if strings.TrimSpace(request.RequestID) == "" {
		return fmt.Errorf("%w: request_id is required", ErrInvalidRequest)
	}
	if strings.TrimSpace(request.ConversationID) == "" {
		return fmt.Errorf("%w: conversation_id is required", ErrInvalidRequest)
	}
	if strings.TrimSpace(request.Prompt) == "" {
		return fmt.Errorf("%w: prompt is required", ErrInvalidRequest)
	}
	for _, path := range append(append([]string(nil), request.Attachments...), request.ReturnDirectory, request.WorktreeRoot) {
		if path == "" {
			continue
		}
		if !filepath.IsAbs(path) || filepath.Clean(path) != path {
			return fmt.Errorf("%w: recipient-resolved paths must be absolute and clean", ErrInvalidRequest)
		}
	}
	for _, workspace := range request.Workspaces {
		if !filepath.IsAbs(workspace.Path) || filepath.Clean(workspace.Path) != workspace.Path {
			return fmt.Errorf("%w: recipient-resolved workspace paths must be absolute and clean", ErrInvalidRequest)
		}
		switch workspace.Mode {
		case WorkspaceReadOnly, WorkspaceWritable:
		default:
			return fmt.Errorf("%w: invalid workspace mode %q", ErrInvalidRequest, workspace.Mode)
		}
	}
	return nil
}

func ValidateWorkDir(path string) (string, error) {
	if strings.TrimSpace(path) == "" {
		return "", fmt.Errorf("working directory is required")
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return "", fmt.Errorf("resolve working directory: %w", err)
	}
	// Resolve every symlink before the path is fingerprinted or handed to an
	// agent runtime. Keeping the caller's lexical path would let a same-user
	// process retarget a symlink after approval and silently change which
	// workspace the standing grant covers.
	canonical, err := filepath.EvalSymlinks(filepath.Clean(abs))
	if err != nil {
		return "", fmt.Errorf("resolve working directory symlinks: %w", err)
	}
	info, err := os.Stat(canonical)
	if err != nil {
		return "", fmt.Errorf("working directory: %w", err)
	}
	if !info.IsDir() {
		return "", fmt.Errorf("working directory is not a directory")
	}
	return filepath.Clean(canonical), nil
}

func Emit(ctx context.Context, sink EventSink, event Event) error {
	if event.At.IsZero() {
		event.At = time.Now().UTC()
	}
	event.Summary = SafeSummary(event.Summary)
	event.Tool = SafeSummary(event.Tool)
	event.Detail = SafeSummary(event.Detail)
	return SinkOrDiscard(sink).Emit(ctx, event)
}

func SafeSummary(value string) string {
	value = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.IsSpace(r) {
			return ' '
		}
		return r
	}, value)
	value = strings.Join(strings.Fields(value), " ")
	value = RedactSensitiveText(value)
	runes := []rune(value)
	if len(runes) > MaxSummaryRunes {
		return string(runes[:MaxSummaryRunes]) + "…"
	}
	return value
}

// RedactSensitiveText is a bounded defense-in-depth filter for answers leaving
// a recipient machine. It cannot recognize every possible secret, so local
// runtime isolation and recipient review remain necessary.
func RedactSensitiveText(value string) string {
	value = sensitiveValue.ReplaceAllString(value, "$1$2[REDACTED]")
	return credentialValue.ReplaceAllString(value, "[REDACTED]")
}

func Diagnostic(data []byte) string {
	if len(data) > MaxDiagnosticBytes {
		data = data[len(data)-MaxDiagnosticBytes:]
	}
	lines := strings.Split(strings.TrimSpace(string(data)), "\n")
	for index := len(lines) - 1; index >= 0; index-- {
		if summary := SafeSummary(lines[index]); summary != "" {
			return summary
		}
	}
	return ""
}

func ScanJSONLines(reader io.Reader, fn func(json.RawMessage) error) error {
	buffered := bufio.NewReaderSize(reader, 64*1024)
	for {
		line, readErr := readJSONLine(buffered)
		// Provider CLIs occasionally print non-JSON notices. Ignore these
		// rather than forwarding potentially sensitive raw output.
		if json.Valid(line) {
			if err := fn(json.RawMessage(line)); err != nil {
				return err
			}
		}
		if errors.Is(readErr, io.EOF) {
			return nil
		} else if readErr != nil {
			return readErr
		}
	}
}

// readJSONLine reads one line and cuts its long strings short, so that a picture
// in the output of an agent neither ends the run nor fills the memory. The rest
// stays valid JSON. A string is cut only after more characters than an answer may
// have bytes, so an answer that was cut is still refused as too long. A line that
// is too long even then comes back empty.
func readJSONLine(reader *bufio.Reader) ([]byte, error) {
	const afterBackslash = 5 // More than the four digits of a \u escape.
	var line []byte
	inString, tooLong := false, false
	characters, escape := 0, 0
	for {
		next, err := reader.ReadByte()
		if err != nil || next == '\n' {
			if tooLong {
				line = nil
			}
			return line, err
		}
		if !inString {
			inString, characters = next == '"', 0
		} else {
			switch {
			case escape == afterBackslash && next == 'u':
				escape = 4
			case escape == afterBackslash:
				escape = 0
			case escape > 0:
				escape--
			case next == '"':
				inString = false
			default:
				characters++
				if next == '\\' {
					escape = afterBackslash
				}
			}
			if inString && characters > MaxFinalTextBytes+1 {
				continue
			}
		}
		if tooLong = tooLong || len(line) >= MaxEventLineBytes; !tooLong {
			line = append(line, next)
		}
	}
}

func BuildPrompt(request RunRequest, responseContract string) string {
	var builder strings.Builder
	builder.WriteString(responseContract)
	builder.WriteString("\n\nTeammate request metadata:\nTitle: ")
	builder.WriteString(request.Title)
	builder.WriteString("\nRequester: ")
	builder.WriteString(request.Requester)
	if request.RequiresPerson {
		// No standing approval can start one of these.
		builder.WriteString("\nThis message was sent to the owner of this computer personally. The owner saw it and chose to let you handle it, including any step it asks the owner to do.")
	}
	builder.WriteString("\n\nTeammate request, allowed by the owner of this computer:\n")
	builder.WriteString(request.Prompt)
	if len(request.Attachments) > 0 {
		builder.WriteString("\n\nApproved attachment files:\n")
		for _, path := range request.Attachments {
			builder.WriteString("- ")
			builder.WriteString(path)
			builder.WriteByte('\n')
		}
	}
	if len(request.Workspaces) > 0 {
		builder.WriteString("\nApproved workspace directories:\n")
		for _, workspace := range request.Workspaces {
			builder.WriteString("- ")
			builder.WriteString(workspace.Path)
			builder.WriteString(" (")
			builder.WriteString(string(workspace.Mode))
			builder.WriteString(")\n")
		}
	}
	if request.ReturnDirectory != "" {
		builder.WriteString("\nPlace only finished deliverables directly in this return directory: ")
		builder.WriteString(request.ReturnDirectory)
		builder.WriteString("\nMention every returned filename in the final answer. At most five files with 2 MiB in total can be sent. For anything larger, name its path in the final answer instead.")
	}
	if request.WorktreeRoot != "" {
		builder.WriteString("\n\nAnother teammate request may be working in the same projects right now. Before you change anything in a Git repository, including its branch, make your own copy of it with `git worktree add` in a new folder inside this directory: ")
		builder.WriteString(request.WorktreeRoot)
		builder.WriteString("\nIf an earlier turn already made one there, continue in it. Edit, test, commit, and push only from that copy. In the original folder, only read: do not edit files, switch branches, stash, merge, or pull there. If you cannot make a copy, change nothing in that repository and say so. Leave the copy in place, and name its folder and branch in the final answer.")
	}
	return builder.String()
}

// PolicyInstructions make best-effort controls visible to the model in
// addition to runtime-native enforcement. They never replace the local policy.
func PolicyInstructions(policy Policy) string {
	var builder strings.Builder
	builder.WriteString("\n\nEffective recipient-owned runtime policy:\n- Mode: ")
	builder.WriteString(string(policy.Mode))
	if !policy.AllowWrites {
		builder.WriteString("\n- Do not write or modify files.")
	}
	if !policy.AllowShell {
		builder.WriteString("\n- Do not invoke a shell or execute commands.")
	}
	if !policy.AllowNetwork {
		builder.WriteString("\n- Do not access the network.")
	}
	if !policy.AllowMCPs {
		builder.WriteString("\n- Do not invoke MCP tools.")
	}
	if len(policy.DeniedCommands) > 0 {
		builder.WriteString("\n- Never run commands matching these locally denied prefixes (* stands for anything), and do not delete files another way instead: ")
		builder.WriteString(strings.Join(policy.DeniedCommands, ", "))
	}
	return builder.String()
}

// ConstrainRequest applies the already-computed effective policy to local path
// grants. A peer asking for a writable workspace or deliverable directory does
// not turn a read-only receiver into a writer.
func ConstrainRequest(request RunRequest, policy Policy) RunRequest {
	request.Workspaces = append([]Workspace(nil), request.Workspaces...)
	if !policy.AllowWrites {
		for index := range request.Workspaces {
			request.Workspaces[index].Mode = WorkspaceReadOnly
		}
		request.ReturnDirectory = ""
		request.WorktreeRoot = ""
	}
	return request
}
