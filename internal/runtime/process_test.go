package runtime

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"
)

func TestExecuteJSONLinesAddsTrustedEnvironmentAfterSanitization(t *testing.T) {
	t.Setenv("RUNTIME_PROCESS_HELPER", "1")
	t.Setenv("AGENT_RELAY_RECIPIENT_RUN", "spoofed-host-value")
	t.Setenv("TEAM_RELAY_DEVICE_TOKEN", "must-not-cross-runtime-boundary")
	var received struct {
		RecipientRun string `json:"recipient_run"`
		DeviceToken  string `json:"device_token"`
	}
	err := ExecuteJSONLines(context.Background(), CommandSpec{
		Executable:           os.Args[0],
		Args:                 []string{"-test.run=^TestRuntimeProcessHelper$", "--"},
		EnvironmentAllowlist: []string{"RUNTIME_PROCESS_HELPER", "AGENT_RELAY_RECIPIENT_RUN", "TEAM_RELAY_DEVICE_TOKEN"},
		Environment:          map[string]string{"AGENT_RELAY_RECIPIENT_RUN": "1"},
	}, func(raw json.RawMessage) error {
		return json.Unmarshal(raw, &received)
	})
	if err != nil {
		t.Fatal(err)
	}
	if received.RecipientRun != "1" {
		t.Fatalf("recipient marker = %q, want trusted override", received.RecipientRun)
	}
	if received.DeviceToken != "" {
		t.Fatal("relay authority crossed the runtime boundary")
	}
}

func TestExecuteJSONLinesRejectsAuthorityEnvironmentOverride(t *testing.T) {
	err := ExecuteJSONLines(context.Background(), CommandSpec{
		Executable:  "must-not-start",
		Environment: map[string]string{"TEAM_RELAY_DEVICE_TOKEN": "forbidden"},
	}, nil)
	if err == nil || !strings.Contains(err.Error(), "relay authority environment variable") {
		t.Fatalf("authority override error = %v", err)
	}
}

func TestTimeLimitIsExplained(t *testing.T) {
	t.Setenv("RUNTIME_PROCESS_HELPER", "hang")
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	err := ExecuteJSONLines(ctx, CommandSpec{
		Executable: os.Args[0], Args: []string{"-test.run=^TestRuntimeProcessHelper$", "--"},
		EnvironmentAllowlist: []string{"RUNTIME_PROCESS_HELPER"},
	}, func(json.RawMessage) error { return nil })
	if err == nil {
		t.Fatal("a run past its limit succeeded")
	}
	for limit, want := range map[time.Duration]string{2 * time.Hour: "2 hours", time.Hour: "1 hour ", 15 * time.Minute: "15 minutes", 90 * time.Second: "90 seconds"} {
		if got := ExplainTimeLimit(ctx, limit, err).Error(); !strings.Contains(got, want) || strings.Contains(got, "deadline") {
			t.Errorf("limit %s is explained as %q", limit, got)
		}
	}
	// Any other failure, also one with a deadline of its own, keeps its reason.
	if other := fmt.Errorf("probe: %w", context.DeadlineExceeded); ExplainTimeLimit(context.Background(), time.Hour, other) != other {
		t.Error("an unrelated failure was called a time limit")
	}
}

func TestRuntimeProcessHelper(t *testing.T) {
	if os.Getenv("RUNTIME_PROCESS_HELPER") == "hang" {
		time.Sleep(time.Minute)
	}
	if os.Getenv("RUNTIME_PROCESS_HELPER") != "1" {
		return
	}
	encoded, _ := json.Marshal(map[string]string{
		"recipient_run": os.Getenv("AGENT_RELAY_RECIPIENT_RUN"),
		"device_token":  os.Getenv("TEAM_RELAY_DEVICE_TOKEN"),
	})
	_, _ = os.Stdout.Write(append(encoded, '\n'))
}
