package mcpserver

import (
	"context"
	"errors"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"time"
	"unicode"

	"github.com/mark3labs/mcp-go/server"
	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

// send adds what the request is about and reports what was included.
func (s *Service) send(ctx context.Context, request protocol.CreateRequest, input RequestDetails) (protocol.MutationResponse, error) {
	details := protocol.RequestContext{About: contextLabel(input.About), App: contextLabel(sendingApp(ctx))}
	if !input.OmitProjectDetails {
		if folder, err := os.Getwd(); err == nil {
			details.Project, details.Branch = projectDetails(ctx, folder)
		}
	}
	if details != (protocol.RequestContext{}) {
		request.Context = &details
	}
	result, err := s.relay.CreateRequest(ctx, request)
	var rejected *client.Error
	if request.Context != nil && errors.As(err, &rejected) && rejected.StatusCode == http.StatusBadRequest && strings.Contains(rejected.Message, `unknown field "context"`) {
		// A relay from before this field refuses it and stores nothing.
		request.Context = nil
		result, err = s.relay.CreateRequest(ctx, request)
	}
	if err != nil {
		return protocol.MutationResponse{}, err
	}
	sent := *result
	sent.Context = request.Context
	return sent, nil
}

func sendingApp(ctx context.Context) string {
	if os.Getenv("T3CODE_THREAD_ID") != "" {
		return "T3 Code"
	}
	session, ok := server.ClientSessionFromContext(ctx).(server.SessionWithClientInfo)
	if !ok {
		return ""
	}
	name := session.GetClientInfo().Name
	switch {
	case strings.HasPrefix(name, "claude-code"):
		return "Claude Code"
	case strings.HasPrefix(name, "codex"):
		return "Codex"
	}
	return name
}

// projectDetails names the repository in folder and its branch. Both are empty
// outside a repository, so that an ordinary folder's name is not sent.
func projectDetails(ctx context.Context, folder string) (project, branch string) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	git := func(args ...string) string {
		output, err := exec.CommandContext(ctx, "git", append([]string{"-C", folder}, args...)...).Output()
		if err != nil {
			return ""
		}
		return strings.TrimSpace(string(output))
	}
	root := git("rev-parse", "--show-toplevel")
	if root == "" {
		return "", ""
	}
	if project = remoteProject(git("config", "--get", "remote.origin.url")); project == "" {
		project = filepath.Base(root)
	}
	return contextLabel(project), contextLabel(git("symbolic-ref", "--short", "-q", "HEAD"))
}

// remoteProject turns a Git remote into host/owner/name. It drops any
// credentials, and returns nothing for a remote that is a local path.
func remoteProject(remote string) string {
	host, name := "", ""
	if strings.Contains(remote, "://") {
		parsed, err := url.Parse(remote)
		if err != nil || parsed.Scheme == "file" {
			return ""
		}
		host, name = parsed.Hostname(), parsed.Path
	} else if before, after, ok := strings.Cut(remote, ":"); ok && len(before) > 1 && !strings.ContainsAny(before, `/\`) {
		host, name = before[strings.LastIndex(before, "@")+1:], after // git@host:owner/name.git
	}
	name = strings.TrimSuffix(strings.Trim(name, "/"), ".git")
	if host == "" || name == "" {
		return ""
	}
	return path.Join(strings.ToLower(host), name)
}

// contextLabel drops a value the relay would refuse, rather than the request.
func contextLabel(value string) string {
	value = strings.TrimSpace(value)
	if len(value) > protocol.MaxContextBytes || strings.ContainsFunc(value, unicode.IsControl) {
		return ""
	}
	return value
}
