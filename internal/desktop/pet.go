package desktop

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"math/rand/v2"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/mohitbadwal/team-relay/internal/client"
	"github.com/mohitbadwal/team-relay/internal/receiver"
)

const (
	habitDays    = 30
	habitMinimum = 20 // Messages, before habits say anything.
)

// pet returns this person's pet, and makes one when there is none. The look is
// random until they ask for one from their habits, because it may hint at when
// they work.
func (a app) pet(ctx context.Context, args []string) (any, error) {
	current, err := receiver.ReadPet(a.settings.StateDir)
	if err != nil {
		return nil, err
	}
	pet := receiver.Pet{From: "random"}
	if current != nil {
		pet = *current
	}
	change := ""
	if len(args) > 0 {
		change = args[0]
	}
	now := time.Now()
	switch change {
	case "":
	case "on":
		pet.Off = false
	case "off":
		pet.Off = true
	case "random":
		pet = receiver.Pet{From: "random", Look: randomLook()}
	case "habits":
		pet.From = "habits"
	default:
		return nil, errors.New("pet takes on, off, random or habits")
	}
	if current == nil && change != "random" {
		pet.Look = randomLook()
	}
	// What it wears follows its person every month. Its animal and color stay, so
	// that teammates always know it.
	if pet.From == "habits" && !pet.Off && (change == "habits" || now.Sub(pet.MadeAt) > habitDays*24*time.Hour) {
		found, err := readHabits(now)
		if err == nil {
			animal, why := pet.Look.Animal, pet.Why
			pet.Look, pet.Why = found.dress(pet.Look)
			if change != "habits" {
				pet.Look.Animal = animal
				pet.Why = append(why[:min(1, len(why))], pet.Why[1:]...)
			}
			pet.MadeAt = now
		} else if change == "habits" {
			return nil, err
		}
	}
	if !pet.Off {
		pet.Look = a.unlikeTeammates(ctx, pet.Look)
	}
	if pet.MadeAt.IsZero() {
		pet.MadeAt = now
	}
	if err := receiver.WritePet(a.settings.StateDir, pet); err != nil {
		return nil, err
	}
	return pet, nil
}

func randomLook() receiver.PetLook {
	pick := func(from []string) string { return from[rand.IntN(len(from))] }
	color := rand.IntN(24) * 15
	return receiver.PetLook{Animal: pick(receiver.PetAnimals), Marking: pick(receiver.PetMarkings), Wears: pick(receiver.PetWears), Color: color, Accent: accentFor(color)}
}

func accentFor(color int) int { return (color + 90 + rand.IntN(13)*15) % 360 }

// unlikeTeammates changes the color when a teammate has the same animal in it.
// ponytail: two people who start within one heartbeat can still match; the next
// start of either app sets them apart.
func (a app) unlikeTeammates(ctx context.Context, look receiver.PetLook) receiver.PetLook {
	relay, err := a.relay()
	if err != nil {
		return look
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	team, err := relay.ListAgents(ctx, client.AgentQuery{Limit: 50})
	if err != nil {
		return look // Checked again at the next start.
	}
	var others []receiver.PetLook
	for _, agent := range team.Agents {
		if other, ok := receiver.PetOf(agent.Capabilities); ok {
			others = append(others, other)
		}
	}
	return distinct(look, others)
}

func distinct(look receiver.PetLook, others []receiver.PetLook) receiver.PetLook {
	free := func(color, apart int) bool {
		return !slices.ContainsFunc(others, func(other receiver.PetLook) bool {
			distance := (color - other.Color + 360) % 360
			return other.Animal == look.Animal && min(distance, 360-distance) < apart
		})
	}
	if free(look.Color, 15) {
		return look
	}
	// As far from the others as there is room for.
	for _, apart := range []int{45, 30, 15} {
		for _, step := range rand.Perm(24) {
			if free(step*15, apart) {
				look.Color, look.Accent = step*15, accentFor(step*15)
				return look
			}
		}
	}
	return look
}

// habits are counts only: when messages were sent, in how many chats, and which
// tools an agent used. No text is kept.
type habits struct {
	messages                         int
	hours                            [24]int
	days                             map[string]struct{}
	chats                            map[string]map[string]struct{} // Hour to chats.
	changes, lookups, helpers, pages int
}

func newHabits() habits {
	return habits{days: map[string]struct{}{}, chats: map[string]map[string]struct{}{}}
}

func (h *habits) add(other habits) {
	h.messages += other.messages
	for hour, count := range other.hours {
		h.hours[hour] += count
	}
	for day := range other.days {
		h.days[day] = struct{}{}
	}
	for hour, chats := range other.chats {
		if h.chats[hour] == nil {
			h.chats[hour] = map[string]struct{}{}
		}
		for chat := range chats {
			h.chats[hour][chat] = struct{}{}
		}
	}
	h.changes, h.lookups, h.helpers, h.pages = h.changes+other.changes, h.lookups+other.lookups, h.helpers+other.helpers, h.pages+other.pages
}

// dress turns habits into a look. The animal's own color stays.
// ponytail: the limits are a first guess from one person's month; tune them once
// a few people have pets.
func (h habits) dress(look receiver.PetLook) (receiver.PetLook, []receiver.PetReason) {
	between := func(from, to int) (sum int) {
		for hour := from; hour != to; hour = (hour + 1) % 24 {
			sum += h.hours[hour]
		}
		return sum
	}
	share := func(count int) int { return (count*100 + h.messages/2) / max(1, h.messages) }
	times := []struct {
		animal, name, when, hours string
		count                     int
	}{
		{"bunny", "Morning", "You are busiest in the morning", "between 5 am and noon", between(5, 12)},
		{"bear", "Afternoon", "You are busiest in the afternoon", "between noon and 5 pm", between(12, 17)},
		{"fox", "Evening", "You are busiest in the evening", "between 5 and 10 pm", between(17, 22)},
		{"owl", "Night", "You are busiest at night", "between 10 pm and 5 am", between(22, 5)},
	}
	busiest := 0
	for index, time := range times {
		if time.count > times[busiest].count {
			busiest = index
		}
	}
	top := times[busiest]
	look.Animal = top.animal
	animal := receiver.PetReason{Habit: top.when, Proof: fmt.Sprintf("%d%% of your messages are sent %s", share(top.count), top.hours)}
	won := true
	if len(h.days) < 8 {
		look.Animal, won = "frog", false
		animal.Habit, animal.Proof = "You use your agent on a few busy days", fmt.Sprintf("Active on %d of the last %d days", len(h.days), habitDays)
	} else if top.count*20 < h.messages*7 { // Under 35%.
		look.Animal, won = "cat", false
		animal.Habit, animal.Proof = "You work at any time of the day", "No part of the day stands out"
	}
	for index, time := range times {
		animal.Bars = append(animal.Bars, receiver.PetBar{Name: time.name, Count: share(time.count), Won: won && index == busiest})
	}

	open := 0
	for _, chats := range h.chats {
		open += len(chats)
	}
	average := float64(open) / float64(max(1, len(h.chats)))
	marking := receiver.PetReason{Proof: fmt.Sprintf("%.1f chats in an hour you work, on average", average)}
	switch {
	case average < 1.5:
		look.Marking, marking.Habit = "none", "You have one chat going at a time"
	case average < 2.5:
		look.Marking, marking.Habit = "socks", "You keep about 2 chats going at once"
	default:
		look.Marking, marking.Habit = "stripes", fmt.Sprintf("You keep about %.0f chats going at once", average)
	}

	// Every agent changes code, so that counts only when it does little else.
	uses := []struct {
		wears, name, habit, proof string
		count                     int
	}{
		{"glasses", "Looking things up", "Your agent looks a lot up on the web", "%d web lookups in %d days", h.lookups},
		{"headphones", "Using helpers", "Your agent hands a lot to helpers", "%d jobs handed to helpers in %d days", h.helpers},
		{"flower", "Making pages", "Your agent makes a lot of pages", "%d pages made or updated in %d days", h.pages},
	}
	look.Wears = "cap"
	wears := receiver.PetReason{Habit: "Your agent mostly changes code", Proof: fmt.Sprintf("%d code changes in %d days", h.changes, habitDays)}
	most := h.changes / 10
	for _, use := range uses {
		if use.count > most {
			look.Wears, most = use.wears, use.count
			wears.Habit, wears.Proof = use.habit, fmt.Sprintf(use.proof, use.count, habitDays)
		}
	}
	if look.Wears == "cap" {
		wears.Bars = append(wears.Bars, receiver.PetBar{Name: "Changing code", Count: h.changes, Won: true})
	}
	for _, use := range uses {
		wears.Bars = append(wears.Bars, receiver.PetBar{Name: use.name, Count: use.count, Won: use.wears == look.Wears})
	}

	title := func(word string) string { return strings.ToUpper(word[:1]) + word[1:] }
	animal.Trait, marking.Trait, wears.Trait = title(look.Animal), title(look.Marking), title(look.Wears)
	if look.Marking == "none" {
		marking.Trait = "Plain"
	}
	return look, []receiver.PetReason{animal, marking, wears}
}

func readHabits(now time.Time) (habits, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return habits{}, err
	}
	folder := func(variable, usual string) string {
		if directory := strings.TrimSpace(os.Getenv(variable)); directory != "" {
			return directory
		}
		return filepath.Join(home, usual)
	}
	found := countHabits([]string{
		filepath.Join(folder("CLAUDE_CONFIG_DIR", ".claude"), "projects"),
		filepath.Join(folder("CODEX_HOME", ".codex"), "sessions"),
	}, now)
	if found.messages < habitMinimum {
		return found, errors.New("there are too few chats on this Mac to go by yet. Your pet keeps its random look; try again in a few days")
	}
	return found, nil
}

func countHabits(folders []string, now time.Time) habits {
	since := now.AddDate(0, 0, -habitDays)
	paths := make(chan string)
	var wait sync.WaitGroup
	var lock sync.Mutex
	total := newHabits()
	for range min(4, runtime.NumCPU()) {
		wait.Add(1)
		go func() {
			defer wait.Done()
			for path := range paths {
				if found, ok := countChat(path, since); ok {
					lock.Lock()
					total.add(found)
					lock.Unlock()
				}
			}
		}()
	}
	for _, folder := range folders {
		_ = filepath.WalkDir(folder, func(path string, entry fs.DirEntry, err error) error {
			if err != nil || !entry.Type().IsRegular() || filepath.Ext(path) != ".jsonl" {
				return nil // One that cannot be read does not count.
			}
			if info, err := entry.Info(); err == nil && info.ModTime().After(since) {
				paths <- path
			}
			return nil
		})
	}
	close(paths)
	wait.Wait()
	return total
}

// Text inside a chat has its quotes escaped, so it cannot look like these.
var (
	claudeTool = regexp.MustCompile(`"type":"tool_use","id":"[^"]*","name":"([^"]+)"`)
	codexTool  = regexp.MustCompile(`"type":"(?:function_call|custom_tool_call)",(?:"id":"[^"]*",)?(?:"status":"[^"]*",)?(?:"call_id":"[^"]*",)?"name":"([^"]+)"`)
)

func countChat(path string, since time.Time) (habits, bool) {
	file, err := os.Open(path)
	if err != nil {
		return habits{}, false
	}
	defer file.Close()
	found := newHabits()
	helper := strings.Contains(filepath.ToSlash(path), "/subagents/")
	lines := bufio.NewScanner(file)
	lines.Buffer(make([]byte, 1<<16), 64<<20) // Pictures are saved in one line.
	for lines.Scan() {
		line := lines.Bytes()
		if bytes.Contains(line, []byte(`"entrypoint":"sdk-cli"`)) || bytes.Contains(line, []byte(`"originator":"codex_exec"`)) {
			return habits{}, false // A one-shot run, such as a teammate's request.
		}
		uses := bytes.Contains(line, []byte(`"tool_use"`)) || bytes.Contains(line, []byte(`_call"`))
		asks := !helper && bytes.Contains(line, []byte(`"user"`)) && !bytes.Contains(line, []byte(`"type":"tool_result"`))
		if !uses && !asks {
			continue
		}
		var entry struct {
			Type      string    `json:"type"`
			IsMeta    bool      `json:"isMeta"`
			Timestamp time.Time `json:"timestamp"`
			Payload   struct {
				Type string `json:"type"`
				Role string `json:"role"`
			} `json:"payload"`
		}
		// An old chat that is used again has old lines too.
		if json.Unmarshal(line, &entry) != nil || entry.Timestamp.Before(since) {
			continue
		}
		for _, pattern := range []*regexp.Regexp{claudeTool, codexTool} {
			for _, match := range pattern.FindAllSubmatch(line, -1) {
				found.tool(string(match[1]))
			}
		}
		if entry.Payload.Type == "web_search_call" {
			found.lookups++
		}
		if !asks || entry.IsMeta ||
			entry.Type != "user" && !(entry.Type == "response_item" && entry.Payload.Type == "message" && entry.Payload.Role == "user") {
			continue
		}
		at := entry.Timestamp.Local()
		found.messages++
		found.hours[at.Hour()]++
		found.days[at.Format(time.DateOnly)] = struct{}{}
		hour := at.Format("2006-01-02 15")
		if found.chats[hour] == nil {
			found.chats[hour] = map[string]struct{}{path: {}}
		}
	}
	return found, true
}

func (h *habits) tool(name string) {
	switch name {
	case "Edit", "Write", "MultiEdit", "NotebookEdit", "apply_patch":
		h.changes++
	case "WebSearch", "WebFetch":
		h.lookups++
	case "Agent", "Task", "spawn_agent":
		h.helpers++
	case "Artifact":
		h.pages++
	}
}
