package config

import (
	"path/filepath"
	"strings"
	"testing"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
)

func TestLoadRejectsUnknownFields(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "state", "config.yaml")
	writePrivateTestFile(t, path, []byte("version: 1\nrelay:\n  url: https://relay.example\nunknown: true\n"))
	if _, err := Load(path); err == nil {
		t.Fatal("expected unknown field error")
	}
}

func TestEnvironmentOverridesRelayURL(t *testing.T) {
	t.Setenv("TEAM_RELAY_URL", "https://override.example")
	path := filepath.Join(t.TempDir(), "state", "config.yaml")
	writePrivateTestFile(t, path, []byte("version: 1\nrelay:\n  url: https://original.example\n"))
	cfg, err := Load(path)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Relay.URL != "https://override.example" {
		t.Fatalf("unexpected relay URL %q", cfg.Relay.URL)
	}
}

func TestRuntimeEnvironmentAllowlistUsesPortableUniqueNames(t *testing.T) {
	t.Parallel()

	testCases := []struct {
		name      string
		variables string
	}{
		{name: "invalid", variables: "    - BAD-NAME"},
		{name: "duplicate case insensitive", variables: "    - API_TOKEN\n    - api_token"},
	}
	for _, testCase := range testCases {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()
			path := filepath.Join(t.TempDir(), "state", "config.yaml")
			payload := "version: 1\nrelay:\n  url: https://relay.example\nreceiver:\n  profile: default\nprofiles:\n  default:\n    runtime: codex\n    environment_allowlist:\n" + testCase.variables + "\n"
			writePrivateTestFile(t, path, []byte(payload))
			if _, err := Load(path); err == nil {
				t.Fatal("expected invalid environment allowlist to be rejected")
			}
		})
	}
}

func TestDeviceTokenLoadsFromPrivateFile(t *testing.T) {
	t.Setenv("TEAM_RELAY_DEVICE_TOKEN", "")
	path := filepath.Join(t.TempDir(), "state", "device-token")
	writePrivateTestFile(t, path, []byte("tr_dev_test\n"))
	config := Config{Relay: RelayConfig{TokenFile: path}}
	token, err := config.DeviceToken()
	if err != nil {
		t.Fatal(err)
	}
	if token != "tr_dev_test" {
		t.Fatalf("token = %q", token)
	}
}

func writePrivateTestFile(t *testing.T, path string, payload []byte) {
	t.Helper()
	if err := privatefs.EnsureDirectory(filepath.Dir(path)); err != nil {
		t.Fatal(err)
	}
	if err := privatefs.AtomicWriteFile(path, payload, 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestSetPolicyModeChangesOnlyTheActiveProfile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state", "config.yaml")
	text := `version: 1
relay:
    url: https://relay.example
receiver:
    profile: work
profiles:
    other:
        runtime: codex
        policy:
            mode: guarded_write
    work:
        runtime: claude-code
        policy:
            mode: read_only # chosen at setup
            denied_commands:
                - git push
workspaces:
    repo: /srv/repo
`
	writePrivateTestFile(t, path, []byte(text))
	if err := SetPolicyMode(path, "guarded_write"); err != nil {
		t.Fatal(err)
	}
	payload, err := privatefs.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if want := strings.Replace(text, "mode: read_only", "mode: guarded_write", 1); string(payload) != want {
		t.Fatalf("config = %s\nwant %s", payload, want)
	}

	without := filepath.Join(t.TempDir(), "state", "config.yaml")
	writePrivateTestFile(t, without, []byte("version: 1\nrelay:\n  url: https://relay.example\n"))
	if err := SetPolicyMode(without, "guarded_write"); err == nil {
		t.Fatal("changed a config that has no receiver profile")
	}
}

func TestRuntimeLimitReplacesOnlyTheOneSetupWrote(t *testing.T) {
	for written, want := range map[string]int{"": DefaultRuntimeSecs, "    runtime_seconds: 900\n": DefaultRuntimeSecs, "    runtime_seconds: 1200\n": 1200} {
		path := filepath.Join(t.TempDir(), "state", "config.yaml")
		writePrivateTestFile(t, path, []byte("version: 1\nrelay:\n    url: https://relay.example\nreceiver:\n    profile: work\n"+written+"profiles:\n    work:\n        runtime: codex\n"))
		loaded, err := Load(path)
		if err != nil {
			t.Fatal(err)
		}
		if loaded.Receiver.RuntimeSecs != want {
			t.Errorf("%q gives %d seconds, want %d", written, loaded.Receiver.RuntimeSecs, want)
		}
	}
}
