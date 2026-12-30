package desktop

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/mohitbadwal/team-relay/skills"
)

var skillRoles = []string{"requester", "recipient"}

// skillsRoot is where an agent reads its owner's skills.
func skillsRoot(id string) (string, error) {
	variable, directory := "CLAUDE_CONFIG_DIR", ".claude"
	if id == "codex" {
		variable, directory = "CODEX_HOME", ".codex"
	}
	if configured := os.Getenv(variable); configured != "" {
		return filepath.Join(configured, "skills"), nil
	}
	home, err := os.UserHomeDir()
	return filepath.Join(home, directory, "skills"), err
}

// installSkills adds the skills an agent does not have yet and brings those of
// an earlier version up to date. Edited ones stay.
func installSkills(id string) error {
	root, err := skillsRoot(id)
	if err != nil {
		return err
	}
	for _, role := range skillRoles {
		dir := filepath.Join(root, "team-relay-"+role)
		if info, err := os.Lstat(dir); err == nil && !info.IsDir() {
			return errors.New("a Team Relay skill directory is a symlink or non-directory; it was left untouched")
		}
		if err := os.MkdirAll(dir, 0755); err != nil {
			return err
		}
		path := filepath.Join(dir, "SKILL.md")
		if info, err := os.Lstat(path); err == nil {
			if !info.Mode().IsRegular() || info.Size() == 0 {
				return errors.New("an existing Team Relay skill is empty or not a regular file; it was left untouched")
			}
			if _, _, err := updateSkill(path, role, false); err != nil {
				return err
			}
			continue
		} else if !errors.Is(err, os.ErrNotExist) {
			return err
		}
		payload, err := skills.Files.ReadFile(role + "/SKILL.md")
		if err != nil {
			return err
		}
		if err := writeSkill(path, payload); err != nil {
			return err
		}
	}
	return nil
}

// updateSkills brings installed skills up to date for every agent that has
// them. It installs none, and leaves edited ones unless replace is set.
func updateSkills(replace bool) (any, error) {
	updated, edited := false, false
	for _, id := range []string{"claude-code", "codex"} {
		root, err := skillsRoot(id)
		if err != nil {
			return nil, err
		}
		for _, role := range skillRoles {
			dir := filepath.Join(root, "team-relay-"+role)
			path := filepath.Join(dir, "SKILL.md")
			// A link belongs to whoever made it.
			if info, err := os.Lstat(dir); err != nil || !info.IsDir() {
				continue
			}
			if info, err := os.Lstat(path); err != nil || !info.Mode().IsRegular() {
				continue
			}
			changed, own, err := updateSkill(path, role, replace)
			if err != nil {
				return nil, err
			}
			updated, edited = updated || changed, edited || own
		}
	}
	return map[string]bool{"updated": updated, "edited": edited}, nil
}

func updateSkill(path, role string, replace bool) (updated, edited bool, err error) {
	installed, err := os.ReadFile(path)
	if err != nil {
		return false, false, err
	}
	current, err := skills.Files.ReadFile(role + "/SKILL.md")
	if err != nil || string(installed) == string(current) {
		return false, false, err
	}
	if !skills.Shipped(role, installed) {
		if !replace {
			return false, true, nil
		}
		kept := path + ".yours"
		for n := 2; ; n++ { // An earlier copy stays too.
			if _, err := os.Lstat(kept); errors.Is(err, os.ErrNotExist) {
				break
			} else if err != nil {
				return false, true, err
			}
			kept = fmt.Sprintf("%s.yours-%d", path, n)
		}
		if err := writeSkill(kept, installed); err != nil {
			return false, true, err
		}
	}
	return true, false, writeSkill(path, current)
}

// writeSkill replaces the file in one step, since a chat may read it meanwhile.
func writeSkill(path string, content []byte) error {
	file, err := os.CreateTemp(filepath.Dir(path), ".skill-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name()) // Fails once it was renamed.
	_, err = file.Write(content)
	if err := errors.Join(err, file.Chmod(0644), file.Close()); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}
