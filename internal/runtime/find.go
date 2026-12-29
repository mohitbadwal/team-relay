package runtime

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
)

// FindExecutable looks for an agent on PATH, then where installers put it. Apps
// started by the system do not get the PATH of a shell.
func FindExecutable(id string) (string, error) {
	name := id
	if id == "claude-code" {
		name = "claude"
	}
	if path, err := exec.LookPath(name); err == nil {
		return filepath.Abs(path)
	}
	home, _ := os.UserHomeDir()
	candidates := []string{
		filepath.Join(home, ".local", "bin", name), "/opt/homebrew/bin/" + name, "/usr/local/bin/" + name,
		filepath.Join(home, ".local", "share", "mise", "shims", name), filepath.Join(home, ".bun", "bin", name),
	}
	if id == "codex" && goruntime.GOOS == "darwin" {
		candidates = append(candidates, "/Applications/ChatGPT.app/Contents/Resources/codex", "/Applications/Codex.app/Contents/Resources/codex")
	}
	for _, path := range candidates {
		if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() && info.Mode()&0o111 != 0 {
			return path, nil
		}
	}
	return "", fmt.Errorf("%s is not installed or not on PATH", name)
}
