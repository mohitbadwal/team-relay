package receiver

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/mohitbadwal/team-relay/internal/privatefs"
	"github.com/mohitbadwal/team-relay/internal/protocol"
)

var (
	PetAnimals  = []string{"cat", "fox", "bunny", "bear", "owl", "frog"}
	PetMarkings = []string{"none", "patch", "stripes", "spots", "socks"}
	PetWears    = []string{"scarf", "bow", "cap", "glasses", "flower", "bandana", "headphones"}
)

// PetLook is all that teammates learn of a pet. It travels as a capability, which a
// relay passes on unread, so this works with one that knows nothing about pets. Color and Accent are hues.
type PetLook struct {
	Animal  string `json:"animal"`
	Marking string `json:"marking"`
	Wears   string `json:"wears"`
	Color   int    `json:"color"`
	Accent  int    `json:"accent"`
}

func (l PetLook) valid() bool {
	return slices.Contains(PetAnimals, l.Animal) && slices.Contains(PetMarkings, l.Marking) && slices.Contains(PetWears, l.Wears) &&
		l.Color >= 0 && l.Color < 360 && l.Accent >= 0 && l.Accent < 360
}

func (l PetLook) capability() string {
	return fmt.Sprintf("%s%s:%s:%s:%d:%d", protocol.CapabilityPet, l.Animal, l.Marking, l.Wears, l.Color, l.Accent)
}

// PetOf finds the look among an agent's capabilities.
func PetOf(capabilities []string) (PetLook, bool) {
	for _, capability := range capabilities {
		parts := strings.Split(capability, ":")
		if len(parts) != 6 || parts[0]+":" != protocol.CapabilityPet {
			continue
		}
		color, colorErr := strconv.Atoi(parts[4])
		accent, accentErr := strconv.Atoi(parts[5])
		look := PetLook{Animal: parts[1], Marking: parts[2], Wears: parts[3], Color: color, Accent: accent}
		return look, colorErr == nil && accentErr == nil && look.valid()
	}
	return PetLook{}, false
}

// Pet is this person's own. Why stays on this device.
type Pet struct {
	Look   PetLook     `json:"look"`
	From   string      `json:"from"` // random or habits
	Off    bool        `json:"off,omitempty"`
	MadeAt time.Time   `json:"made_at"`
	Why    []PetReason `json:"why,omitempty"`
}

// PetReason is why a pet has a trait, with the counts that decided it.
type PetReason struct {
	Trait string   `json:"trait"`
	Habit string   `json:"habit"`
	Proof string   `json:"proof,omitempty"`
	Bars  []PetBar `json:"bars,omitempty"`
}

type PetBar struct {
	Name  string `json:"name"`
	Count int    `json:"count"`
	Won   bool   `json:"won,omitempty"`
}

func petPath(stateDir string) string { return filepath.Join(stateDir, "pet.json") }

// ReadPet returns nil when there is none yet.
func ReadPet(stateDir string) (*Pet, error) {
	data, err := privatefs.ReadFile(petPath(stateDir))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read pet: %w", err)
	}
	var pet Pet
	if err := json.Unmarshal(data, &pet); err != nil || !pet.Look.valid() {
		return nil, nil // It gets a new one.
	}
	return &pet, nil
}

func WritePet(stateDir string, pet Pet) error {
	if !pet.Look.valid() {
		return errors.New("unknown pet look")
	}
	data, err := json.Marshal(pet)
	if err != nil {
		return err
	}
	return privatefs.AtomicWriteFile(petPath(stateDir), data, 0o600)
}
