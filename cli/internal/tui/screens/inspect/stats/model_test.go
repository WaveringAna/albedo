package stats

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/rivo/uniseg"
)

func TestChronotypeReadsTheHoursSomeoneWritesIn(t *testing.T) {
	flat := func(v int64) []int64 {
		hours := make([]int64, 24)
		for i := range hours {
			hours[i] = v
		}
		return hours
	}
	with := func(hours []int64, at map[int]int64) []int64 {
		for hour, v := range at {
			hours[hour] = v
		}
		return hours
	}
	// 23 hours of 117 and one of 69 make a mean of 115, whose 60% is 69.
	atSixty, underSixty := with(flat(117), map[int]int64{12: 69}), with(flat(117), map[int]int64{12: 68})
	// 300 of 1,200 before 6am is a quarter exactly, 301 of 1,201 is more.
	quarter := with(flat(0), map[int]int64{0: 50, 4: 50, 5: 200, 15: 900})
	overQuarter := with(flat(0), map[int]int64{0: 51, 4: 50, 5: 200, 15: 900})
	for name, test := range map[string]struct {
		hours []int64
		want  archetype
	}{
		"the quietest hour exactly 60% of the mean": {atSixty, lighthouse},
		"the quietest hour under 60% of the mean":   {underSixty, nightOwl}, // six even hours before 6am are a quarter and a bit
		"busiest at 2am":                        {with(flat(1), map[int]int64{2: 40}), philosopher},
		"busiest at 4am":                        {with(flat(1), map[int]int64{4: 40}), nightOwl},
		"a quarter exactly before 6am":          {quarter, sunbeam},
		"more than a quarter before 6am":        {overQuarter, nightOwl},
		"busiest at 8am":                        {with(flat(1), map[int]int64{8: 40}), earlyBird},
		"busiest at 3pm":                        {with(flat(1), map[int]int64{15: 40}), sunbeam},
		"nothing typed, so busiest at midnight": {flat(0), earlyBird},
	} {
		if got := chronotypeOf(test.hours); got != test.want {
			t.Errorf("%s: %s, want %s", name, got.name, test.want.name)
		}
	}
}

// rhythmYear is a year counting active days, one listed day for each of
// turns from 1 November, typed on Mondays only.
func rhythmYear(active int, turns ...int64) daemon.StatsReport {
	r := daemon.StatsReport{Punchcard: make([][]int64, 7)}
	for day := range r.Punchcard {
		r.Punchcard[day] = make([]int64, 24)
	}
	r.Punchcard[0][10] = 100
	start := time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC)
	for i, n := range turns {
		r.Days = append(r.Days, daemon.StatsDay{Date: start.AddDate(0, 0, i).Format(daemon.StatsDateLayout), Turns: n})
	}
	r.Totals.ActiveDays = int64(active)
	return r
}

func repeat(n int, v int64) []int64 { return slices.Repeat([]int64{v}, n) }

func TestRhythmReadsTheShapeOfTheDays(t *testing.T) {
	name := func(r daemon.StatsReport) string {
		if rhythm, ok := rhythmOf(r); ok {
			return rhythm.name
		}
		return "none"
	}
	weekend := func(share int64) daemon.StatsReport {
		r := rhythmYear(20, repeat(20, 10)...)
		r.Punchcard[0][10], r.Punchcard[5][10], r.Punchcard[6][10] = 100-share, share/2, share-share/2
		return r
	}
	// Twenty active days: the busiest two hold 40% when they have 60 of 150.
	sprint := func(top int64) daemon.StatsReport {
		return rhythmYear(20, append([]int64{top / 2, top - top/2}, repeat(18, 5)...)...)
	}
	// Fifteen active days over twenty: 75% exactly.
	gaps := func(active int) daemon.StatsReport {
		turns := repeat(20, 0)
		for i := range active {
			turns[i*20/active] = 3
		}
		return rhythmYear(14, turns...)
	}
	for _, test := range []struct {
		report daemon.StatsReport
		name   string
		want   string
	}{
		{weekend(40), "40% on the weekend", "the weekend warrior"},
		{weekend(39), "39% on the weekend, every day alike", "the steady stream"},
		{sprint(60), "the busiest tenth holds 40% of the turns", "the sprinter"},
		{sprint(59), "the busiest tenth holds less than 40%", "the steady stream"},
		{gaps(15), "active on 75% of the days", "the steady stream"},
		{gaps(14), "active on 70% of the days", "none"},
		{rhythmYear(13, repeat(20, 10)...), "13 active days", "none"},
		{rhythmYear(14, repeat(20, 10)...), "14 active days", "the steady stream"},
	} {
		if got := name(test.report); got != test.want {
			t.Errorf("%s: %s, want %s", test.name, got, test.want)
		}
	}
}

func TestTheConductorStartsAsManyAgentsAsSessions(t *testing.T) {
	for _, test := range []struct {
		sessions, subagents int64
		want                bool
	}{
		{20, 10, true},
		{20, 9, false},
		{1, 1, true},
		{0, 0, false},
	} {
		r := daemon.StatsReport{Totals: daemon.StatsTotals{Sessions: test.sessions, Subagents: test.subagents}}
		if got := slices.Contains(badges(r), conductor); got != test.want {
			t.Errorf("%d subagents of %d sessions: conductor %v, want %v", test.subagents, test.sessions, got, test.want)
		}
	}
}

// What one person's daemon counted of 2026 earns a lighthouse, a steady
// stream and a conductor; the web client pins the same numbers.
func TestARealYearEarnsItsArchetypes(t *testing.T) {
	var r daemon.StatsReport
	if err := json.Unmarshal(testutil.ReadFile(t, "testdata/archetypes-2026.json"), &r); err != nil {
		t.Fatal(err)
	}
	if got := chronotypeOf(r.Hours); got != lighthouse {
		t.Errorf("chronotype %s, want the lighthouse", got.name)
	}
	if got := badgeNames(badges(r)); got != "the steady stream · the conductor" {
		t.Errorf("badges %q", got)
	}
}

func TestStoryLeavesOutWhatTheYearHadNoneOf(t *testing.T) {
	names := func(cards []card) string {
		var out []string
		for _, c := range cards {
			out = append(out, c.name)
		}
		return strings.Join(out, " ")
	}
	full := fixtureWrapped()
	if got, want := names(story(full)), "intro messages tokens cache model chronotype streak python agents home made bloopers kaomoji finale mascot"; got != want {
		t.Fatalf("cards %q, want %q", got, want)
	}
	sparse := fixtureWrapped()
	sparse.Report.Totals.Subagents, sparse.Report.Totals.InputTokens = 0, 0
	sparse.Report.Models, sparse.Report.Workspaces, sparse.Report.ExtensionFacts = nil, nil, nil
	sparse.Kaomoji = nil
	if got, want := names(story(sparse)), "intro messages tokens chronotype streak python bloopers finale mascot"; got != want {
		t.Fatalf("cards %q, want %q", got, want)
	}
}

// player is the fixture's story with its first card open.
func player() Player {
	p := PlayerFor(nil, fixtureWrapped())
	p.SetSize(100, 30)
	return p
}

func press(p Player, key tea.KeyPressMsg) (Player, tea.Msg) {
	p, cmd := p.Update(key)
	if cmd == nil {
		return p, nil
	}
	return p, cmd()
}

func TestPlayerPlaysEachCardThenWaitsOnTheLast(t *testing.T) {
	p := player()
	tick := func(n int) {
		for range n {
			p, _ = p.Update(frameMsg{Gen: p.Generation})
		}
	}
	tick(framesIn(6e9) - 1)
	if p.at != 0 {
		t.Fatal("the intro moved on before it played")
	}
	tick(1)
	if p.at != 1 || p.frame != 0 {
		t.Fatalf("the intro did not hand over to the next card: at %d frame %d", p.at, p.frame)
	}
	p, _ = press(p, tea.KeyPressMsg{Code: 'p', Text: "p"})
	tick(1000)
	if p.at != 1 {
		t.Fatal("a paused card moved on")
	}
	p, _ = press(p, tea.KeyPressMsg{Code: 'p', Text: "p"})
	p.show(len(p.cards) - 1)
	tick(1000)
	if p.at != len(p.cards)-1 {
		t.Fatal("the last card moved on")
	}
	// A tick from a player that closed and opened again is not this one's.
	before := p.clock
	p, cmd := p.Update(frameMsg{Gen: p.Generation - 1})
	if p.clock != before || cmd != nil {
		t.Fatal("a stale frame moved the player")
	}
}

func TestPlayerKeysMoveThroughTheStoryAndOutOfIt(t *testing.T) {
	p := player()
	p, _ = press(p, tea.KeyPressMsg{Code: tea.KeyRight})
	p, _ = press(p, tea.KeyPressMsg{Code: tea.KeySpace, Text: " "})
	if p.at != 2 {
		t.Fatalf("→ and space reached card %d, want 2", p.at)
	}
	p, _ = press(p, tea.KeyPressMsg{Code: tea.KeyLeft})
	if p.at != 1 {
		t.Fatalf("← reached card %d, want 1", p.at)
	}
	if _, msg := press(p, tea.KeyPressMsg{Code: 's', Text: "s"}); msg != nil {
		t.Fatal("s opened /stats before the story ended")
	}
	p.show(len(p.cards) - 2)
	if _, msg := press(p, tea.KeyPressMsg{Code: 's', Text: "s"}); msg != (OpenStatsMsg{Year: 2026}) {
		t.Fatalf("s on the finale sent %#v", msg)
	}
	p, _ = press(p, tea.KeyPressMsg{Code: tea.KeyEnter})
	if p.at != len(p.cards)-1 {
		t.Fatal("enter on the finale did not show the last card")
	}
	if _, msg := press(p, tea.KeyPressMsg{Code: tea.KeyEnter}); msg != (OpenStatsMsg{Year: 2026}) {
		t.Fatalf("enter on the last card sent %#v", msg)
	}
	if p, _ = press(p, tea.KeyPressMsg{Code: 'r', Text: "r"}); p.at != 0 {
		t.Fatal("r on the last card did not replay")
	}
	for _, key := range []tea.KeyPressMsg{{Code: tea.KeyEscape}, {Code: 'q', Text: "q"}} {
		if _, msg := press(p, key); msg != (CloseMsg{}) {
			t.Fatalf("%s sent %#v, want the player closed", key, msg)
		}
	}
}

func TestPlayerWaitsForAYearStillCountedAndPlaysAnOlderSnapshot(t *testing.T) {
	p := NewPlayer(nil, 2026)
	p.SetSize(100, 30)
	counting := fixtureWrapped()
	counting.Status, counting.Report, counting.Kaomoji = daemon.WrappedComputing, nil, nil
	p, cmd := p.Update(wrappedLoadedMsg{Gen: p.Generation, State: counting})
	if p.playing() || !p.waiting() || cmd == nil {
		t.Fatal("a year still counted did not wait and ask again")
	}
	if !strings.Contains(ansi.Strip(p.ViewWithFooter(footerOf)), "gathering your 2026") {
		t.Fatal("the wait is not on screen")
	}
	older := fixtureWrapped()
	older.Status = daemon.WrappedComputing
	p = NewPlayer(nil, 2026)
	p, _ = p.Update(wrappedLoadedMsg{Gen: p.Generation, State: older})
	if !p.playing() {
		t.Fatal("the previous snapshot was not played while the daemon counts again")
	}
}

// countingWrapped is the fixture's year while the daemon counts it for the
// first time, done of 200 rows through phase.
func countingWrapped(phase string, done int64) daemon.WrappedState {
	state := fixtureWrapped()
	state.Status, state.Report, state.Kaomoji = daemon.WrappedComputing, nil, nil
	state.Progress = &daemon.WrappedProgress{Phase: phase, Done: done, Total: 200}
	return state
}

// The waiting card says what the daemon is doing and how far it has got. A
// count that moves is waited for however long it takes; one that stops gives
// up after the usual tries.
func TestPlayerSaysHowFarTheCountHasGot(t *testing.T) {
	p := NewPlayer(nil, 2026)
	p.SetSize(100, 30)
	p, _ = p.Update(wrappedLoadedMsg{Gen: p.Generation, State: countingWrapped(daemon.ProgressGathering, 126)})
	view := ansi.Strip(p.ViewWithFooter(footerOf))
	for _, want := range []string{"reading older history for the hourly counts", "63%", "gathering · 63%"} {
		if !strings.Contains(view, want) {
			t.Fatalf("the waiting card does not say %q:\n%s", want, view)
		}
	}
	if strings.Contains(view, "esc to skip") {
		t.Fatal("a replay offers to skip what the greeting skips")
	}
	p, _ = p.Update(wrappedLoadedMsg{Gen: p.Generation, State: countingWrapped(daemon.ProgressCounting, 50)})
	if view := ansi.Strip(p.ViewWithFooter(footerOf)); !strings.Contains(view, "counting kaomoji in 2026's messages") || !strings.Contains(view, "25%") {
		t.Fatalf("the counting phase is not on screen:\n%s", view)
	}

	p.polls = pollLimit
	p, cmd := p.Update(wrappedLoadedMsg{Gen: p.Generation, State: countingWrapped(daemon.ProgressCounting, 51)})
	if cmd == nil || p.Error != "" {
		t.Fatal("a count that moved was given up on")
	}
	p.polls = pollLimit
	p, cmd = p.Update(wrappedLoadedMsg{Gen: p.Generation, State: countingWrapped(daemon.ProgressCounting, 51)})
	if cmd != nil || p.Error == "" {
		t.Fatal("a count that stopped was asked for forever")
	}
}

// The greeting's waiting card asks again by itself, offers to skip, and once
// the year is ready plays it and marks it seen.
func TestGreetingWaitsThenPlaysTheStory(t *testing.T) {
	var scheduled int
	p := GreetingFor(nil, countingWrapped(daemon.ProgressGathering, 10), func(time.Duration, func(time.Time) tea.Msg) tea.Cmd {
		scheduled++
		return func() tea.Msg { return nil }
	})
	p.SetSize(100, 30)
	p.Init()
	if scheduled != 1 {
		t.Fatal("the greeting's waiting card did not ask again")
	}
	if view := ansi.Strip(p.ViewWithFooter(footerOf)); !strings.Contains(view, "esc to skip") {
		t.Fatalf("the greeting's waiting card does not offer to skip:\n%s", view)
	}
	p, cmd := p.Update(wrappedLoadedMsg{Gen: p.Generation, State: fixtureWrapped()})
	if !p.Played() || cmd == nil || !p.state.Seen {
		t.Fatal("the ready year did not play and get marked seen")
	}
}

// footerOf draws a footer without recording where its hints are.
func footerOf(width int, hints []chrome.Hint, status string, urgent bool) string {
	return status
}

// Every kaomoji a card draws is measured the same by the terminal width
// functions and holds no mark that combines with the cell before it, so a
// card never misaligns; one the daemon counted is drawn without escapes.
func TestKaomojiMeasureTheSameEverywhere(t *testing.T) {
	var faces []string
	for _, c := range story(fixtureWrapped()) {
		faces = append(faces, c.faces...)
	}
	for _, kind := range []archetype{lighthouse, philosopher, nightOwl, earlyBird, sunbeam, weekendWarrior, sprinter, steadyStream, conductor} {
		faces = append(faces, kind.face)
	}
	p := NewPlayer(nil, 2026)
	faces = append(faces, p.pause().faces...)
	p.state = new(countingWrapped(daemon.ProgressCounting, 1))
	faces = append(faces, p.pause().faces...)
	p.Error = "failed"
	faces = append(faces, p.pause().faces...)
	for _, face := range faces {
		if a, u := ansi.StringWidth(face), uniseg.StringWidth(face); a != u || a > cardWidth {
			t.Errorf("%q is %d cells to ansi and %d to uniseg", face, a, u)
		}
		for _, r := range face {
			if unicode.Is(unicode.Mn, r) || unicode.IsControl(r) {
				t.Errorf("%q holds %U, which combines or controls", face, r)
			}
		}
	}
	if got := kaomojiText("(\x1b[31m•\x1b[0mᴗ•)\n"); strings.ContainsAny(got, "\x1b\n") {
		t.Errorf("a counted kaomoji kept its escapes: %q", got)
	}
}

// The last card links the handle for terminals that follow OSC 8 and still
// reads as the handle where they do not.
func TestMascotCardLinksTheHandle(t *testing.T) {
	text := strings.Join(mascotCard().lines, "\n")
	if !strings.Contains(text, ansi.SetHyperlink(MascotURL, "")) || !strings.Contains(ansi.Strip(text), "@albedo.sh on bluesky") {
		t.Fatalf("the handle is not a readable link: %q", text)
	}
}

func TestStatsKeepsEachScopesReadAndDropsStaleReplies(t *testing.T) {
	m := New(nil, 2026)
	m.SetSize(100, 30)
	year := fixtureReport()
	m, _ = m.Update(statsLoadedMsg{Gen: m.Generation, Year: 2026, Report: year})
	stale := m.Generation
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
	if m.year != allTime || cmd == nil || !m.Loading {
		t.Fatal("tab did not read all time")
	}
	m, _ = m.Update(statsLoadedMsg{Gen: stale, Year: 2026, Report: daemon.StatsReport{}})
	if _, ok := m.report(); ok {
		t.Fatal("a reply for the year was taken as all time")
	}
	m, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
	if report, ok := m.report(); cmd != nil || !ok || report.Totals.Sessions != year.Totals.Sessions || m.Loading {
		t.Fatal("switching back did not show the year read before at once")
	}
}

// While the daemon still gathers its counts, /stats says how far it has got
// and reads the scope again until they are whole; a switch away stops it.
func TestStatsSaysItIsStillGatheringUntilTheCountsAreWhole(t *testing.T) {
	m := New(nil, 2026)
	m.SetSize(100, 30)
	partial := fixtureReport()
	partial.Progress = &daemon.WrappedProgress{Phase: daemon.ProgressGathering, Done: 63, Total: 100}
	m, cmd := m.Update(statsLoadedMsg{Gen: m.Generation, Year: 2026, Report: partial})
	if cmd == nil {
		t.Fatal("a partial report was not read again")
	}
	if view := ansi.Strip(m.View()); !strings.Contains(view, "still gathering older history · 63%") {
		t.Fatalf("the partial report does not say so:\n%s", view)
	}
	if _, cmd = m.Update(refreshMsg{Gen: m.Generation, Year: 2026}); cmd == nil {
		t.Fatal("the refresh did not read the year again")
	}
	m, cmd = m.Update(statsLoadedMsg{Gen: m.Generation, Year: 2026, Report: fixtureReport()})
	if cmd != nil || strings.Contains(ansi.Strip(m.View()), "still gathering") {
		t.Fatal("a whole report still says it is gathering or reads again")
	}
	stale := m.Generation
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
	if _, cmd = m.Update(refreshMsg{Gen: stale, Year: 2026}); cmd != nil {
		t.Fatal("a refresh for a scope switched away from read again")
	}
}

// The last two cards copy the year as plain lines and say so; the others
// copy nothing.
func TestTheEndingCopiesASummaryOfTheYear(t *testing.T) {
	p := player()
	if _, cmd := p.Update(tea.KeyPressMsg{Code: 'c', Text: "c"}); cmd != nil {
		t.Fatal("c copied from the middle of the story")
	}
	p.show(len(p.cards) - 2)
	p, cmd := p.Update(tea.KeyPressMsg{Code: 'c', Text: "c"})
	if cmd == nil || !strings.Contains(p.footer(footerOf, 100), "copied ♡") {
		t.Fatal("c on the finale did not copy and say so")
	}
	want := strings.Join([]string{
		"albedo wrapped 2026",
		"7,207 messages · 99.6m tokens written",
		"59-day streak · the lighthouse",
		"also: the steady stream · the conductor",
		"model of the year: claude-opus-5-5",
		"kaomoji of the year: (˶ᵔ ᵕ ᵔ˶)",
		"made with albedo ✧",
	}, "\n")
	if got := summary(*p.state); got != want {
		t.Fatalf("summary\n%s\nwant\n%s", got, want)
	}
	quiet := fixtureWrapped()
	quiet.Report.Models, quiet.Kaomoji = nil, nil
	if got := summary(quiet); strings.Contains(got, "of the year") {
		t.Fatalf("a year without models or kaomoji names one:\n%s", got)
	}
	for range framesIn(copiedFor) {
		p, _ = p.Update(frameMsg{Gen: p.Generation})
	}
	if strings.Contains(p.footer(footerOf, 100), "copied") {
		t.Fatal("the footer kept saying copied")
	}
}
