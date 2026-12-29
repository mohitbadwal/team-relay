package desktop

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/mohitbadwal/team-relay/internal/config"
	"github.com/mohitbadwal/team-relay/internal/mcpserver"
)

const (
	recentChats     = 400       // Files looked at, newest first.
	chatsPerProject = 60        // Enough to search; older ones have their ID.
	chatEdge        = 128 << 10 // Read from each end; a whole chat can be many MB.
)

// chatProject is a folder this person works in, with their own chats there. It
// is only for the app on this machine and is never sent to the relay.
type chatProject struct {
	Name    string `json:"name"`
	Folder  string `json:"folder"`
	Project string `json:"project,omitempty"` // As a request names it.
	Usual   bool   `json:"usual"`             // Where requests are answered by default.
	Chats   []chat `json:"chats"`
}

type chat struct {
	ID        string    `json:"id"`
	Title     string    `json:"title"`
	Folder    string    `json:"folder"`
	UpdatedAt time.Time `json:"updated_at"`
}

// chats lists the repositories this person used Claude Code in, latest first,
// and the usual folder in any case.
func (a app) chats(ctx context.Context) (any, error) {
	cfg, err := config.Load(a.settings.ConfigPath)
	if err != nil {
		return nil, err
	}
	directory := strings.TrimSpace(os.Getenv("CLAUDE_CONFIG_DIR"))
	if directory == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return nil, err
		}
		directory = filepath.Join(home, ".claude")
	}
	projects := findChats(directory, cfg.Profiles[cfg.Receiver.Profile].WorkDir)
	var wait sync.WaitGroup
	for index := range projects {
		wait.Add(1)
		go func() {
			defer wait.Done()
			projects[index].Project, _ = mcpserver.ProjectDetails(ctx, projects[index].Folder)
		}()
	}
	wait.Wait()
	return map[string]any{"projects": projects}, nil
}

func findChats(claudeDirectory, usual string) []chatProject {
	type file struct {
		path    string
		updated time.Time
	}
	var files []file
	paths, _ := filepath.Glob(filepath.Join(claudeDirectory, "projects", "*", "*.jsonl"))
	for _, path := range paths {
		if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() {
			files = append(files, file{path, info.ModTime().UTC()})
		}
	}
	slices.SortFunc(files, func(a, b file) int { return b.updated.Compare(a.updated) })

	projects, places, roots := []chatProject{}, map[string]int{}, map[string]string{}
	add := func(root string) int {
		index, known := places[root]
		if !known {
			index = len(projects)
			places[root] = index
			projects = append(projects, chatProject{Name: filepath.Base(root), Folder: root, Chats: []chat{}})
		}
		return index
	}
	for _, file := range files[:min(len(files), recentChats)] {
		found, ok := readChat(file.path)
		if !ok {
			continue
		}
		root, known := roots[found.Folder]
		if !known {
			root = projectRoot(found.Folder, usual)
			roots[found.Folder] = root
		}
		if root == "" {
			continue
		}
		index := add(root)
		if found.Title != "" && len(projects[index].Chats) < chatsPerProject {
			found.UpdatedAt = file.updated
			projects[index].Chats = append(projects[index].Chats, found)
		}
	}
	if usual != "" {
		projects[add(filepath.Clean(usual))].Usual = true
	}
	return projects
}

// readChat takes the folder and name of a chat from the two ends of its file. It
// leaves out one-shot runs, which include Team Relay's own.
func readChat(path string) (chat, bool) {
	file, err := os.Open(path)
	if err != nil {
		return chat{}, false
	}
	defer file.Close()
	head, _ := io.ReadAll(io.LimitReader(file, chatEdge))
	tail := head
	if info, err := file.Stat(); err == nil && info.Size() > chatEdge {
		if tail, err = io.ReadAll(io.NewSectionReader(file, info.Size()-chatEdge, chatEdge)); err != nil {
			return chat{}, false
		}
	}
	found := chat{ID: strings.TrimSuffix(filepath.Base(path), ".jsonl")}
	custom, automatic, prompt := "", "", ""
	for _, part := range [][]byte{head, tail} {
		for line := range bytes.SplitSeq(part, []byte("\n")) {
			var entry struct {
				Type        string `json:"type"`
				Cwd         string `json:"cwd"`
				Entrypoint  string `json:"entrypoint"`
				CustomTitle string `json:"customTitle"`
				AITitle     string `json:"aiTitle"`
				LastPrompt  string `json:"lastPrompt"`
			}
			if json.Unmarshal(line, &entry) != nil { // Also a line cut in half.
				continue
			}
			if entry.Entrypoint == "sdk-cli" {
				return chat{}, false
			}
			if found.Folder == "" { // Claude Code resumes a chat from where it began.
				found.Folder = entry.Cwd
			}
			switch entry.Type {
			case "custom-title":
				custom = entry.CustomTitle
			case "ai-title":
				automatic = entry.AITitle
			case "last-prompt":
				prompt = entry.LastPrompt
			}
		}
	}
	for _, title := range []string{custom, automatic, prompt} {
		if found.Title = shortTitle(title); found.Title != "" {
			break
		}
	}
	return found, found.Folder != ""
}

func shortTitle(value string) string {
	characters := []rune(strings.Join(strings.Fields(value), " "))
	if len(characters) > 90 {
		return string(characters[:89]) + "…"
	}
	return string(characters)
}

// projectRoot returns the repository a folder belongs to, which for a worktree is
// the main one. It is empty for folders that are gone, temporary or no
// repository, except the usual one.
func projectRoot(folder, usual string) string {
	if info, err := os.Stat(folder); err != nil || !info.IsDir() {
		return ""
	}
	if usual != "" && filepath.Clean(folder) == filepath.Clean(usual) {
		return filepath.Clean(usual)
	}
	for _, temporary := range []string{os.TempDir(), "/tmp", "/private/tmp"} {
		if isInside(folder, temporary) {
			return ""
		}
	}
	for root := filepath.Clean(folder); ; root = filepath.Dir(root) {
		git := filepath.Join(root, ".git")
		if info, err := os.Stat(git); err == nil {
			if info.IsDir() {
				return root
			}
			pointer, _ := os.ReadFile(git) // gitdir: /main/.git/worktrees/name
			target := strings.TrimSpace(strings.TrimPrefix(string(pointer), "gitdir:"))
			if main, _, ok := strings.Cut(filepath.ToSlash(target), "/.git/worktrees/"); ok && filepath.IsAbs(target) {
				if info, err := os.Stat(main); err != nil || !info.IsDir() {
					return "" // The repository of this worktree is gone.
				}
				return filepath.FromSlash(main)
			}
			return root
		}
		if root == filepath.Dir(root) {
			return ""
		}
	}
}

func isInside(folder, parent string) bool {
	relative, err := filepath.Rel(parent, folder)
	return err == nil && relative != ".." && !strings.HasPrefix(relative, ".."+string(filepath.Separator))
}
