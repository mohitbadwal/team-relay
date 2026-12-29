package receiver

import (
	"context"
	"fmt"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

func TestActivityRecordsRunsAndRepliesButNotScreenInvitations(t *testing.T) {
	for _, test := range []struct {
		name, prompt, reply string
		want                int
	}{
		{name: "reply", prompt: "Please review this", reply: "Looks good", want: 1},
		{name: "screen invitation", prompt: protocol.ScreenInvitePrefix + "secret", reply: "Joined the screen share.", want: 0},
	} {
		t.Run(test.name, func(t *testing.T) {
			dir := t.TempDir() + "/state"
			payload := personPayload("req_1")
			payload.Prompt = test.prompt
			policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
			relay := &fakeRelayClient{heartbeat: make(chan struct{}, 1), submitted: make(chan protocol.ResultPayload, 1), payload: payload}
			service, stop := startPersonTest(t, relay, &fakeAdapter{policy: policy}, dir)
			// Left by an earlier try that was interrupted.
			if test.want == 1 {
				service.recordActivity("req_1", true, func(entry *ActivityEntry) {
					entry.StartedAt = time.Now().Add(-14 * time.Hour)
					entry.finish(protocol.StatusFailed)
					entry.FinishedAt, entry.Error = &entry.StartedAt, "interrupted"
				})
			}
			if err := service.handleEvent(peerRequestEvent(t, executionNotice(payload, protocol.StatusAwaitingApproval))); err != nil {
				t.Fatal(err)
			}
			if err := service.Reply(context.Background(), "req_1", test.reply); err != nil {
				t.Fatal(err)
			}
			awaitResult(t, relay)
			stop()
			entries, err := ReadActivity(dir)
			if err != nil || len(entries) != test.want {
				t.Fatalf("entries = %+v, error %v", entries, err)
			}
			if test.want == 0 {
				return
			}
			got := entries[0]
			if got.Error != "" || time.Since(got.StartedAt) > time.Minute || got.FinishedAt.Before(got.StartedAt) {
				t.Fatalf("the earlier try is still shown: %+v", got)
			}
			if got.Requester != "Alice" || got.Title != "Handoff" || got.Answer != test.reply || !got.AnsweredByPerson || got.Status != protocol.StatusCompleted || got.FinishedAt == nil || got.Runtime != "" {
				t.Fatalf("entry = %+v", got)
			}
		})
	}
}

func TestActivityCanBeReadWhileStepsAreWritten(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("only the Mac app reads the file of a running receiver")
	}
	dir := t.TempDir() + "/state"
	if err := privatefs.EnsureDirectory(dir); err != nil {
		t.Fatal(err)
	}
	log := activityLog{path: activityPath(dir)}
	step := func(entry *ActivityEntry) { entry.addStep(ActivityStep{Text: "Read a.go"}) }
	if err := log.update("req_1", true, step); err != nil {
		t.Fatal(err)
	}
	written := make(chan error, 1)
	go func() {
		for range 300 {
			if err := log.update("req_1", false, step); err != nil {
				written <- err
				return
			}
			time.Sleep(time.Millisecond)
		}
		written <- nil
	}()
	for reads := 0; ; reads++ {
		if entries, err := ReadActivity(dir); err != nil || len(entries) != 1 || len(entries[0].Steps) == 0 {
			t.Fatalf("read %d: entries = %+v, error %v", reads, entries, err)
		}
		select {
		case err := <-written:
			if err != nil {
				t.Fatal(err)
			}
			return
		default:
		}
	}
}

func TestActivityIsBoundedAndNewestFirst(t *testing.T) {
	dir := t.TempDir() + "/state"
	if err := privatefs.EnsureDirectory(dir); err != nil {
		t.Fatal(err)
	}
	log := activityLog{path: activityPath(dir)}
	for i := range maxActivityEntries + 5 {
		if err := log.update(fmt.Sprint(i), true, func(entry *ActivityEntry) {
			entry.finish(protocol.StatusCompleted)
			if i == maxActivityEntries+4 {
				entry.Answer = strings.Repeat("é", maxActivityAnswer+10)
			}
		}); err != nil {
			t.Fatal(err)
		}
	}
	if err := log.update("unknown", false, func(*ActivityEntry) { t.Fatal("edited a missing entry") }); err != nil {
		t.Fatal(err)
	}
	entries, err := ReadActivity(dir)
	if err != nil || len(entries) != maxActivityEntries || entries[0].RequestID != fmt.Sprint(maxActivityEntries+4) || len([]rune(entries[0].Answer)) != maxActivityAnswer+1 {
		t.Fatalf("got %d entries, first %q, error %v", len(entries), entries[0].RequestID, err)
	}
	if time.Since(entries[0].StartedAt) > time.Minute {
		t.Fatal("missing start time")
	}
}

func TestActivityClosesRunsInterruptedByARestart(t *testing.T) {
	dir := t.TempDir() + "/state"
	if err := privatefs.EnsureDirectory(dir); err != nil {
		t.Fatal(err)
	}
	log := activityLog{path: activityPath(dir)}
	if err := log.update("req_1", true, func(entry *ActivityEntry) { entry.Status = protocol.StatusRunning }); err != nil {
		t.Fatal(err)
	}
	policy, _ := relayruntime.DefaultPolicy(relayruntime.PolicyReadOnly)
	_, stop := startPersonTest(t, &fakeRelayClient{heartbeat: make(chan struct{}, 1)}, &fakeAdapter{policy: policy}, dir)
	defer stop()
	entries, err := ReadActivity(dir)
	if err != nil || len(entries) != 1 || entries[0].Status != protocol.StatusFailed || entries[0].FinishedAt == nil || entries[0].Error == "" {
		t.Fatalf("activity = %+v, error %v", entries, err)
	}
}
