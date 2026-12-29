package receiver

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"

	appconfig "github.com/mohitbadwal/team-relay/internal/config"
)

func TestOtherAgentKeepsPolicyWithoutMCP(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("uses a script in place of each agent")
	}
	bin := t.TempDir()
	for _, name := range []string{"claude", "codex"} {
		if err := os.WriteFile(filepath.Join(bin, name), []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", bin)
	config := appconfig.Config{Profiles: map[string]appconfig.ReceiverProfile{"p": {
		Runtime: "claude-code", Executable: filepath.Join(bin, "claude"), WorkDir: t.TempDir(), Policy: appconfig.PolicyConfig{Mode: "guarded_write"},
	}}}
	config.Receiver.Profile, config.Receiver.MaxConcurrent = "p", 1
	controller, err := BuildController(config, filepath.Join(t.TempDir(), "state", "sessions.json"))
	if err != nil {
		t.Fatal(err)
	}
	usual := controller.ConfiguredPolicy()
	other, err := controller.build(Place{"codex", t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	if got := other.ConfiguredPolicy(); !usual.AllowMCPs || got.AllowMCPs || got.Mode != usual.Mode || other.ID() != "codex" {
		t.Fatalf("usual %+v, other %+v", usual, got)
	}
	if _, err := controller.build(Place{"external", t.TempDir()}); err == nil {
		t.Fatal("an unknown agent was accepted")
	}
}
