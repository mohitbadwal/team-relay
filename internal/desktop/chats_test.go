package desktop

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestFindChatsGroupsOwnChatsByRepository(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	// Folders in the system's temporary directory are left out, so use another.
	if isInside(base, "/tmp") || isInside(base, "/private/tmp") {
		if base, err = os.MkdirTemp(".", "chats-test-"); err != nil {
			t.Fatal(err)
		}
		base, _ = filepath.Abs(base)
		t.Cleanup(func() { _ = os.RemoveAll(base) })
	}
	t.Setenv("TMPDIR", filepath.Join(base, "temporary"))
	t.Setenv("TMP", filepath.Join(base, "temporary"))
	shop, usual, tree := filepath.Join(base, "shop"), filepath.Join(base, "usual"), filepath.Join(base, "trees", "fix")
	for _, folder := range []string{filepath.Join(shop, "api"), filepath.Join(shop, ".git", "worktrees", "fix"), usual, tree, filepath.Join(base, "temporary", "x")} {
		if err := os.MkdirAll(folder, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	write := func(path, content string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(tree, ".git"), "gitdir: "+filepath.Join(shop, ".git", "worktrees", "fix")+"\n")
	claude, age := filepath.Join(base, "claude"), 0
	add := func(id, folder, rest string) {
		t.Helper()
		path := filepath.Join(claude, "projects", "p", id+".jsonl")
		write(path, `{"type":"user","cwd":"`+filepath.ToSlash(folder)+`"}`+"\n"+rest+"\n")
		age++
		when := time.Now().Add(-time.Duration(age) * time.Hour)
		if err := os.Chtimes(path, when, when); err != nil {
			t.Fatal(err)
		}
	}
	title := func(text string) string { return `{"type":"ai-title","aiTitle":"` + text + `"}` }
	add("in-tree", tree, title("Fix the cart"))
	add("renamed", filepath.Join(shop, "api"), `{"type":"custom-title","customTitle":"My name"}`+"\n"+strings.Repeat("{\"type\":\"x\"}\n", 40000)+title("Automatic name"))
	add("prompt", shop, `{"type":"last-prompt","lastPrompt":"why  is\nit slow"}`)
	add("relay-run", shop, `{"type":"user","entrypoint":"sdk-cli"}`+"\n"+title("From a teammate"))
	add("temporary", filepath.Join(base, "temporary", "x"), title("Scratch"))
	add("gone", filepath.Join(base, "gone"), title("Old"))

	projects := findChats(claude, usual)
	if len(projects) != 2 || projects[0].Folder != shop || projects[0].Usual || projects[1].Folder != usual || !projects[1].Usual {
		t.Fatalf("projects = %+v", projects)
	}
	var got []string
	for _, chat := range projects[0].Chats {
		got = append(got, chat.ID+"="+chat.Title)
	}
	if strings.Join(got, "|") != "in-tree=Fix the cart|renamed=My name|prompt=why is it slow" || filepath.Clean(projects[0].Chats[0].Folder) != tree {
		t.Fatalf("chats = %+v", projects[0].Chats)
	}
}
