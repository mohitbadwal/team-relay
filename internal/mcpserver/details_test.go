package mcpserver

import (
	"context"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

func TestRemoteProjectDropsCredentialsAndLocalPaths(t *testing.T) {
	for remote, want := range map[string]string{
		"git@github.com:acme/app.git":                    "github.com/acme/app",
		"https://user:secret@GitHub.com/acme/app.git":    "github.com/acme/app",
		"ssh://git@git.example.test:2222/acme/team/app/": "git.example.test/acme/team/app",
		"/Users/someone/private/app":                     "",
		"file:///Users/someone/private/app":              "",
		"../app":                                         "",
		`C:\Users\someone\app`:                           "",
		"":                                               "",
	} {
		if got := remoteProject(remote); got != want {
			t.Errorf("remoteProject(%q) = %q, want %q", remote, got, want)
		}
	}
}

func TestProjectDetailsAreEmptyOutsideARepository(t *testing.T) {
	folder := t.TempDir()
	if project, branch := projectDetails(context.Background(), folder); project != "" || branch != "" {
		t.Fatalf("an ordinary folder gave %q, %q", project, branch)
	}
	for _, args := range [][]string{{"init", "-q", "-b", "fix/login"}, {"remote", "add", "origin", "/Users/someone/private"}} {
		if output, err := exec.Command("git", append([]string{"-C", folder}, args...)...).CombinedOutput(); err != nil {
			t.Skipf("git: %s", output)
		}
	}
	project, branch := projectDetails(context.Background(), folder)
	if project != filepath.Base(folder) || branch != "fix/login" {
		t.Fatalf("got %q, %q", project, branch)
	}
}

type oldRelay struct {
	fakeRelay
	calls int
}

func (o *oldRelay) CreateRequest(ctx context.Context, request protocol.CreateRequest) (*protocol.MutationResponse, error) {
	if o.calls++; request.Context != nil {
		return nil, &client.Error{StatusCode: 400, Message: `invalid JSON request: json: unknown field "context"`}
	}
	return o.fakeRelay.CreateRequest(ctx, request)
}

func TestSendIncludesDetailsAndStillWorksWithAnOlderRelay(t *testing.T) {
	t.Setenv("T3CODE_THREAD_ID", "")
	relay := &fakeRelay{}
	result, err := (&Service{relay: relay}).send(context.Background(), protocol.CreateRequest{Title: "T"}, RequestDetails{About: "#389", OmitProjectDetails: true})
	want := protocol.RequestContext{About: "#389"}
	if err != nil || relay.created.Context == nil || *relay.created.Context != want || result.Context == nil || *result.Context != want {
		t.Fatalf("sent %+v, reported %+v, error %v", relay.created.Context, result.Context, err)
	}
	old := &oldRelay{}
	if result, err := (&Service{relay: old}).send(context.Background(), protocol.CreateRequest{Title: "T"}, RequestDetails{About: "#389"}); err != nil || old.calls != 2 || result.Context != nil {
		t.Fatalf("older relay: %+v after %d calls, error %v", result, old.calls, err)
	}
}
