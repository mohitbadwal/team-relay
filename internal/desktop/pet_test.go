package desktop

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/mohitbadwal/team-relay/internal/receiver"
)

func TestHabitsAreCountedFromTimesAndToolNames(t *testing.T) {
	folder, now := t.TempDir(), time.Date(2026, 12, 30, 23, 0, 0, 0, time.Local)
	write := func(name string, lines ...string) {
		t.Helper()
		path := filepath.Join(folder, name)
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, now, now); err != nil {
			t.Fatal(err)
		}
	}
	user := func(day, hour int) string {
		return fmt.Sprintf(`{"type":"user","message":{"content":"say \"type\":\"user\""},"timestamp":%q}`, time.Date(2026, 12, day, hour, 5, 0, 0, time.Local).UTC().Format(time.RFC3339))
	}
	tool := func(name string) string {
		return `{"type":"assistant","timestamp":"2026-12-12T09:00:00Z","message":{"content":[{"type":"tool_use","id":"t","name":"` + name + `","input":{}}]}}`
	}
	var evenings []string
	for day := 10; day < 20; day++ {
		evenings = append(evenings, user(day, 19), user(day, 20))
	}
	write("a/one.jsonl", append(evenings, tool("Edit"), tool("WebSearch"), tool("WebFetch"),
		`{"type":"user","message":{"content":[{"type":"tool_result"}]},"timestamp":"2026-12-12T09:00:00Z"}`,
		`{"type":"user","isMeta":true,"timestamp":"2026-12-12T09:00:00Z"}`,
		`{"type":"user","timestamp":"2025-01-01T09:00:00Z"}`)...)
	write("a/two.jsonl", evenings...)
	write("a/one/subagents/x.jsonl", user(12, 9), tool("Edit"))
	write("a/relay.jsonl", user(12, 9), `{"type":"assistant","entrypoint":"sdk-cli"}`)
	write("a/relay-codex.jsonl", `{"type":"session_meta","payload":{"originator":"codex_exec"}}`, user(12, 9), tool("Edit"))
	write("a/old.jsonl", strings.Replace(tool("WebSearch"), "2026-12", "2026-06", 1))
	write("a/codex.jsonl", `{"timestamp":"`+time.Date(2026, 12, 12, 19, 0, 0, 0, time.Local).UTC().Format(time.RFC3339)+`","type":"response_item","payload":{"type":"message","role":"user"}}`,
		`{"timestamp":"2026-12-12T09:00:00Z","type":"response_item","payload":{"type":"custom_tool_call","status":"completed","call_id":"c","name":"apply_patch","input":""}}`,
		`{"timestamp":"2026-12-12T09:00:00Z","type":"response_item","payload":{"type":"function_call","name":"spawn_agent","arguments":"{}"}}`)

	found := countHabits([]string{folder, filepath.Join(folder, "missing")}, now)
	if found.messages != 41 || found.hours[19] != 21 || found.hours[20] != 20 || len(found.days) != 10 || found.changes != 3 || found.lookups != 2 || found.helpers != 1 {
		t.Fatalf("habits = %+v", found)
	}
	look, why := found.dress(receiver.PetLook{Color: 20, Accent: 215})
	if look != (receiver.PetLook{Animal: "fox", Marking: "socks", Wears: "glasses", Color: 20, Accent: 215}) || len(why) != 3 {
		t.Fatalf("look = %+v, %+v", look, why)
	}
	if why[0].Proof != "100% of your messages are sent between 5 and 10 pm" || !why[0].Bars[2].Won || why[0].Bars[2].Count != 100 ||
		why[2].Proof != "2 web lookups in 30 days" || !why[2].Bars[0].Won {
		t.Fatalf("reasons = %+v", why)
	}
}

func TestNobodyInATeamHasTheSamePet(t *testing.T) {
	var team []receiver.PetLook
	for range 24 { // As many foxes as there are colors.
		look := randomLook()
		look.Animal = "fox"
		look = distinct(look, team)
		for _, other := range team {
			if other.Color == look.Color {
				t.Fatalf("two foxes have the color %d", look.Color)
			}
		}
		team = append(team, look)
	}
	if kept := distinct(team[0], team[1:]); kept != team[0] {
		t.Fatal("a pet that is already its own was changed")
	}
}

func TestPetKeepsItsAnimalAndColor(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	t.Setenv("CLAUDE_CONFIG_DIR", "")
	t.Setenv("CODEX_HOME", "")
	a := app{}
	a.settings.StateDir, a.settings.ConfigPath = filepath.Join(home, "state"), filepath.Join(home, "missing.yaml")
	pet := func(args ...string) receiver.Pet {
		t.Helper()
		value, err := a.pet(t.Context(), args)
		if err != nil {
			t.Fatal(err)
		}
		return value.(receiver.Pet)
	}
	first := pet()
	if first.From != "random" || first.Off || pet().Look != first.Look {
		t.Fatalf("first pet = %+v", first)
	}
	if _, err := a.pet(t.Context(), []string{"habits"}); err == nil {
		t.Fatal("a look was made from no habits")
	}
	if off := pet("off"); !off.Off || !pet().Off || off.Look != first.Look {
		t.Fatalf("off = %+v", off)
	}
	if on := pet("on"); on.Off || on.Look != first.Look {
		t.Fatalf("on = %+v", on)
	}

	chats := filepath.Join(home, ".claude", "projects", "p")
	if err := os.MkdirAll(chats, 0o700); err != nil {
		t.Fatal(err)
	}
	line := fmt.Sprintf("{\"type\":\"user\",\"timestamp\":%q}\n", time.Now().UTC().Format(time.RFC3339))
	if err := os.WriteFile(filepath.Join(chats, "c.jsonl"), []byte(strings.Repeat(line, habitMinimum)), 0o600); err != nil {
		t.Fatal(err)
	}
	made := pet("habits")
	if made.From != "habits" || made.Look.Animal != "frog" || made.Look.Color != first.Look.Color || made.Look.Wears != "cap" || len(made.Why) != 3 {
		t.Fatalf("from habits = %+v", made)
	}
	// A month later only what it wears and its markings may change.
	made.Look.Animal, made.Look.Wears, made.MadeAt = "owl", "scarf", time.Now().AddDate(0, -2, 0)
	if err := receiver.WritePet(a.settings.StateDir, made); err != nil {
		t.Fatal(err)
	}
	if on := pet("on"); on.Look.Animal != "owl" {
		t.Fatalf("turning pets on changed the animal: %+v", on)
	}
	made.Off = true
	if err := receiver.WritePet(a.settings.StateDir, made); err != nil {
		t.Fatal(err)
	}
	if off := pet(); off.Look != made.Look || !off.MadeAt.Equal(made.MadeAt) {
		t.Fatalf("chats were read while pets are off: %+v", off)
	}
	made.Off = false
	if err := receiver.WritePet(a.settings.StateDir, made); err != nil {
		t.Fatal(err)
	}
	if later := pet(); later.Look.Animal != "owl" || later.Look.Color != first.Look.Color || later.Look.Wears != "cap" || len(later.Why) != 3 || later.Why[0].Habit != made.Why[0].Habit {
		t.Fatalf("a month later = %+v", later)
	}
}
