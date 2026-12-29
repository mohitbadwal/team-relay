package runtime

import (
	"strings"
	"testing"
)

func TestOnlyARunThatMayWriteIsSentToItsOwnWorktree(t *testing.T) {
	request := RunRequest{RequestID: "req", ConversationID: "conv", Prompt: "change it", WorktreeRoot: "/private/copies/one"}
	writes, _ := DefaultPolicy(PolicyGuardedWrite)
	if prompt := BuildPrompt(ConstrainRequest(request, writes), "contract"); !strings.Contains(prompt, "git worktree add") || !strings.Contains(prompt, request.WorktreeRoot) {
		t.Fatalf("prompt does not send the run to its own folder:\n%s", prompt)
	}
	reads, _ := DefaultPolicy(PolicyReadOnly)
	if prompt := BuildPrompt(ConstrainRequest(request, reads), "contract"); strings.Contains(prompt, "worktree") {
		t.Fatalf("a run that only reads was told to make a copy:\n%s", prompt)
	}
	request.WorktreeRoot = "../elsewhere"
	if ValidateRunRequest(request) == nil {
		t.Fatal("a relative folder was accepted")
	}
}
