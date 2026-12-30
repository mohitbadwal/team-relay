package receiver

import (
	"slices"
	"testing"
	"time"

	relayruntime "github.com/mohitbadwal/team-relay/internal/runtime"
)

func TestTeammatesLearnOnlyThePetsLook(t *testing.T) {
	r := newParallelReceiver(t, relayruntime.PolicyReadOnly)
	before := r.service.currentHeartbeat().Capabilities
	look := PetLook{Animal: "fox", Marking: "stripes", Wears: "glasses", Color: 20, Accent: 215}
	pet := Pet{Look: look, From: "habits", MadeAt: time.Now(), Why: []PetReason{{Trait: "Fox", Habit: "You are busiest in the evening"}}}
	if err := WritePet(r.service.stateDir(), pet); err != nil {
		t.Fatal(err)
	}
	for range 2 { // It must not add up.
		if got := r.service.currentHeartbeat().Capabilities; !slices.Equal(got, append(slices.Clone(before), "pet:fox:stripes:glasses:20:215")) {
			t.Fatalf("capabilities = %v", got)
		}
	}
	if got, ok := PetOf(r.service.currentHeartbeat().Capabilities); !ok || got != look {
		t.Fatalf("read back %+v, %v", got, ok)
	}
	pet.Off = true
	if err := WritePet(r.service.stateDir(), pet); err != nil {
		t.Fatal(err)
	}
	if got := r.service.currentHeartbeat().Capabilities; !slices.Equal(got, before) {
		t.Fatalf("a pet that is off is still shown: %v", got)
	}
	for _, bad := range []string{"pet:dragon:none:bow:1:1", "pet:cat:none:bow:360:1", "pet:cat:none:bow:x:1", "pet:cat:none:bow:1", "person-reply"} {
		if _, ok := PetOf([]string{bad}); ok {
			t.Fatalf("%q was accepted", bad)
		}
	}
}
