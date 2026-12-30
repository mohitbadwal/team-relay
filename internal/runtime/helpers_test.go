package runtime

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestValidateWorkDirReturnsCanonicalSymlinkTarget(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	target := filepath.Join(root, "target")
	if err := os.Mkdir(target, 0o700); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "workspace")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}

	got, err := ValidateWorkDir(link)
	if err != nil {
		t.Fatal(err)
	}
	want, err := filepath.EvalSymlinks(target)
	if err != nil {
		t.Fatal(err)
	}
	if got != want {
		t.Fatalf("canonical work dir = %q, want %q", got, want)
	}
}

func TestValidateWorkDirCanonicalPathDoesNotFollowLaterSymlinkRetarget(t *testing.T) {
	root := t.TempDir()
	first := filepath.Join(root, "first")
	second := filepath.Join(root, "second")
	for _, directory := range []string{first, second} {
		if err := os.Mkdir(directory, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	link := filepath.Join(root, "workspace")
	if err := os.Symlink(first, link); err != nil {
		t.Fatal(err)
	}

	validated, err := ValidateWorkDir(link)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(link); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(second, link); err != nil {
		t.Fatal(err)
	}

	firstCanonical, err := filepath.EvalSymlinks(first)
	if err != nil {
		t.Fatal(err)
	}
	secondCanonical, err := filepath.EvalSymlinks(link)
	if err != nil {
		t.Fatal(err)
	}
	if validated != firstCanonical || validated == secondCanonical {
		t.Fatalf("validated path changed scope after retarget: got %q, first %q, second %q", validated, firstCanonical, secondCanonical)
	}
}

func TestScanJSONLinesCutsOnlyLongStrings(t *testing.T) {
	long := strings.Repeat("x", MaxFinalTextBytes+1)
	scan := func(output string) (events []map[string]any) {
		t.Helper()
		if err := ScanJSONLines(strings.NewReader(output), func(raw json.RawMessage) error {
			if len(raw) > MaxEventLineBytes {
				t.Errorf("an event has %d bytes", len(raw))
			}
			var event map[string]any
			if err := json.Unmarshal(raw, &event); err != nil {
				t.Errorf("%v: %.80s", err, raw)
			}
			events = append(events, event)
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		return events
	}

	// Everything around the picture stays, and so do the lines after it.
	events := scan(`{"type":"a","picture":"` + strings.Repeat("iVBORw0K", 1<<20) + `","id":7}` + "\n\nnot JSON \"\n" + `{"type":"b"}` + "\r\n" + `{"type":"last"}`)
	if len(events) != 3 || events[0]["type"] != "a" || events[0]["id"] != 7.0 || events[1]["type"] != "b" || events[2]["type"] != "last" {
		t.Fatalf("events = %.300v", events)
	}
	// Whatever character the cut meets, the string still ends where it did.
	for _, end := range []string{`\"`, `\\`, `\n`, `\u0022`, `\ud83d\ude00`, "é", `\\\"`} {
		for shift := 0; shift < 8; shift++ {
			events := scan(`{"text":"` + long[shift:] + strings.Repeat(end, 5) + `","id":7}` + "\n" + `{"id":8}`)
			if len(events) != 2 || events[0]["id"] != 7.0 || events[1]["id"] != 8.0 {
				t.Fatalf("%s at %d: %d events", end, shift, len(events))
			}
		}
	}
	// The longest answer arrives whole, even when every character is escaped. A
	// longer one still looks too long.
	whole := strings.Repeat("\n", MaxFinalTextBytes)
	encoded, _ := json.Marshal(map[string]string{"text": whole})
	if events := scan(string(encoded)); len(events) != 1 || events[0]["text"] != whole {
		t.Fatal("the longest answer was changed")
	}
	encoded, _ = json.Marshal(map[string]string{"text": whole + whole})
	if events := scan(string(encoded)); len(events) != 1 || len(events[0]["text"].(string)) <= MaxFinalTextBytes {
		t.Fatal("an answer that is too long looks like a whole one")
	}
	// Too long even so: only that line is left out.
	events = scan(`["` + strings.Repeat(long+`","`, 20) + `"]` + "\n" + `{"id":9}`)
	if len(events) != 1 || events[0]["id"] != 9.0 {
		t.Fatalf("%d events after a line that is too long", len(events))
	}
}
