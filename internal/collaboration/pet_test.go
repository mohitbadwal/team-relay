package collaboration

import (
	"testing"

	"github.com/mohitbadwal/team-relay/internal/protocol"
)

func TestSearchDoesNotFindPeopleByTheirPet(t *testing.T) {
	card := protocol.AgentCard{DisplayName: "Alice", Capabilities: []string{"billing", "pet:bear:spots:cap:1:1"}}
	if matchesAgent(card, AgentQuery{Need: "bear"}) || !matchesAgent(card, AgentQuery{Need: "billing"}) {
		t.Fatal("the search looks at pets, or not at capabilities")
	}
}
