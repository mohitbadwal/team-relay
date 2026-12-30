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

func TestTheAgentKnowsThatTheOwnerAllowedTheRequest(t *testing.T) {
	request := RunRequest{RequestID: "req", ConversationID: "conv", Prompt: "approve it"}
	prompt := BuildPrompt(request, RecipientResponseContract)
	if !strings.Contains(prompt, "allowed by the owner of this computer:\napprove it") || strings.Contains(strings.ToLower(prompt), "untrusted") {
		t.Fatalf("prompt does not say that the owner allowed it:\n%s", prompt)
	}
	if strings.Contains(prompt, "sent to the owner of this computer personally") {
		t.Fatal("an ordinary request was called personal")
	}
	request.RequiresPerson = true
	if !strings.Contains(BuildPrompt(request, "contract"), "chose to let you handle it") {
		t.Fatal("a handed-over message does not say so")
	}
}
