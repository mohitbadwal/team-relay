package desktop

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/mohitbadwal/team-relay/skills"
)

func TestCurrentSkillsAreListedAsShipped(t *testing.T) {
	for _, role := range skillRoles {
		content, err := skills.Files.ReadFile(role + "/SKILL.md")
		if err != nil {
			t.Fatal(err)
		}
		if !skills.Shipped(role, content) {
			t.Errorf("add the new version to skills/shipped.txt, or later updates will treat it as edited: shasum -a 256 skills/%s/SKILL.md", role)
		}
	}
}

func TestUpdateSkillsReplacesOnlyWhatWasNotEdited(t *testing.T) {
	claude, codex := t.TempDir(), t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", claude)
	t.Setenv("CODEX_HOME", codex)
	path := func(root, role string) string { return filepath.Join(root, "skills", "team-relay-"+role, "SKILL.md") }
	write := func(path, content string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	read := func(path string) string {
		content, _ := os.ReadFile(path)
		return string(content)
	}
	update := func(replace, updated, edited bool) {
		t.Helper()
		got, err := updateSkills(replace)
		if err != nil {
			t.Fatal(err)
		}
		if result := got.(map[string]bool); result["updated"] != updated || result["edited"] != edited {
			t.Fatalf("update = %v, want updated %v, edited %v", result, updated, edited)
		}
	}

	update(false, false, false)
	if _, err := os.Stat(filepath.Join(claude, "skills")); !os.IsNotExist(err) {
		t.Fatal("an update installed skills nobody asked for")
	}
	current, _ := skills.Files.ReadFile("requester/SKILL.md")
	if err := installSkills("claude-code"); err != nil {
		t.Fatal(err)
	}
	update(false, false, false)

	old, err := os.ReadFile(filepath.Join("testdata", "recipient-first.md"))
	if err != nil {
		t.Fatal(err)
	}
	write(path(claude, "recipient"), string(old))
	write(path(codex, "requester"), "my own words")
	update(false, true, true)
	if latest, _ := skills.Files.ReadFile("recipient/SKILL.md"); read(path(claude, "recipient")) != string(latest) {
		t.Fatal("an earlier version was not updated")
	}
	if read(path(codex, "requester")) != "my own words" {
		t.Fatal("an edited skill was replaced")
	}
	update(true, true, false)
	if read(path(codex, "requester")) != string(current) || read(path(codex, "requester")+".yours") != "my own words" {
		t.Fatal("the new skill was not put beside a copy of the edited one")
	}
	update(false, false, false)
	write(path(codex, "requester"), "my second words")
	update(true, true, false)
	if read(path(codex, "requester")+".yours") != "my own words" || read(path(codex, "requester")+".yours-2") != "my second words" {
		t.Fatal("a second copy replaced the first")
	}
}

func TestUpdateSkillsLeavesLinks(t *testing.T) {
	root, elsewhere := t.TempDir(), t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", root)
	t.Setenv("CODEX_HOME", t.TempDir())
	if err := os.WriteFile(filepath.Join(elsewhere, "SKILL.md"), []byte("linked"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(root, "skills"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(elsewhere, filepath.Join(root, "skills", "team-relay-requester")); err != nil {
		t.Skip("cannot make links here")
	}
	if _, err := updateSkills(true); err != nil {
		t.Fatal(err)
	}
	if content, _ := os.ReadFile(filepath.Join(elsewhere, "SKILL.md")); string(content) != "linked" {
		t.Fatal("a linked skill was replaced")
	}
}
