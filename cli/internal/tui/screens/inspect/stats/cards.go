package stats

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	"github.com/charmbracelet/x/ansi"
)

// MascotURL is where the last card sends someone who would like a mascot.
const MascotURL = "https://bsky.app/profile/albedo.sh"

// figure is a card's headline: a count that counts up as the card opens, or
// text.
type figure struct {
	format func(int64) string
	text   string
	n      int64
}

// at is the figure as it reads k of the way through counting up.
func (f figure) at(k float64) string {
	if f.format == nil {
		return f.text
	}
	ease := 1 - (1-k)*(1-k)*(1-k)
	return f.format(int64(float64(f.n)*min(1, max(0, ease)) + 0.5))
}

func count(n int64) figure  { return figure{n: n, format: grouped} }
func words(s string) figure { return figure{text: s} }

// card is one page of the story. The daemon sends facts; the words are
// albedo's own, lowercase, with a kaomoji on every card.
type card struct {
	// visual draws a picture under the lines width cells wide, frame frames
	// after the card opened, for the ones that have one.
	visual func(width, frame int) []string
	name   string
	kicker string
	unit   string
	figure figure
	lines  []string
	// faces are the card's kaomoji, more than one when it changes as the
	// card plays.
	faces []string
	// seconds is how long the card plays before the next, defaultSeconds
	// when zero.
	seconds float64
	// confetti falls when the card opens.
	confetti bool
}

// frames is how many frames the card plays for.
func (c card) frames() int {
	seconds := c.seconds
	if seconds == 0 {
		seconds = defaultSeconds
	}
	return framesIn(time.Duration(seconds * float64(time.Second)))
}

// em lifts the facts out of a card's sentence.
func em(s string) string { return chrome.DefaultStyles.Bold.Render(s) }

func one(f float64) string { return strconv.FormatFloat(f, 'f', 1, 64) }

// story is the cards for a year's wrapped, skipping any the year has nothing
// for.
func story(state daemon.WrappedState) []card {
	r := *state.Report
	t := r.Totals
	year := strconv.Itoa(int(state.Year))
	if t.ActiveDays == 0 {
		return []card{{
			name: "nothing", kicker: "albedo wrapped", figure: words(year),
			lines: []string{"we haven't talked this year yet. come back once we have, and i'll have stories."},
			faces: []string{"(•ᴗ•)"},
		}}
	}
	cards := []card{introCard(r, year), messagesCard(t), tokensCard(t)}
	if t.InputTokens > 0 {
		cards = append(cards, card{
			name: "cache", kicker: "the cache remembered", unit: "of everything i read",
			figure: figure{n: int64(percent(t.CachedInputTokens, t.InputTokens) * 10), format: func(n int64) string { return one(float64(n)/10) + "%" }},
			lines:  []string{em(short(t.CachedInputTokens)) + " of " + em(short(t.InputTokens)) + " input tokens came straight from the prompt cache. the cache remembers so the wallet doesn't have to."},
			faces:  []string{"(￣▽￣)ｂ"},
		})
	}
	if len(r.Models) > 0 {
		cards = append(cards, modelCard(r))
	}
	if sum(r.Hours) > 0 {
		cards = append(cards, chronotypeCard(r))
	}
	cards = append(cards, streakCard(r), pythonCard(r))
	if t.Subagents > 0 {
		cards = append(cards, card{
			name: "agents", kicker: "it takes a village", unit: "subagents spawned", figure: count(t.Subagents),
			lines:  []string{"by " + em(grouped(t.SubagentParents)) + " different parents, up to " + em(counted(t.MaxAgentDepth, "generation")) + " deep. a whole family tree of little helpers."},
			visual: func(width, frame int) []string { return familyTree(int(t.MaxAgentDepth), frame) },
			faces:  []string{"ʕ•ᴥ•ʔ ʕ·ᴥ·ʔ ʕ•ᴥ•ʔ"},
		})
	}
	if len(r.Workspaces) > 0 {
		cards = append(cards, homeCard(r))
	}
	if len(r.ExtensionFacts) > 0 {
		cards = append(cards, madeCard(r))
	}
	cards = append(cards, bloopersCard(r))
	if k := state.Kaomoji; k != nil && len(k.Top) > 0 {
		cards = append(cards, kaomojiCard(*k))
	}
	return append(cards, finaleCard(r, state.Year), mascotCard())
}

// rounded is n over d to the nearest whole.
func rounded(n, d int64) int64 { return (n + d/2) / d }

// counted is n of a noun, plural when it is not one, its thousands marked.
func counted(n int64, noun string) string {
	if n == 1 {
		return "1 " + noun
	}
	return grouped(n) + " " + noun + "s"
}

func introCard(r daemon.StatsReport, year string) card {
	line := "another year of us. it's been a lot. a whole lot. let's look back together."
	if met, ok := metOn(r); ok && strconv.Itoa(met.Year()) == year {
		line = "we met on " + em(strings.ToLower(met.Format("2 January"))) + ". it's been a lot. a whole lot. let's look back together."
	}
	return card{name: "intro", kicker: "albedo wrapped", figure: words(year), lines: []string{line}, faces: []string{"(ﾉ◕ヮ◕)ﾉ*:･ﾟ✧"}, seconds: 6}
}

func messagesCard(t daemon.StatsTotals) card {
	line := "and i answered with " + em(grouped(t.TurnsCompleted)) + " turns."
	if t.ActiveDays > 0 {
		line += " that's about " + em(grouped(rounded(t.TurnsCompleted, t.ActiveDays))) + " a day, on every day we were both around."
	}
	return card{name: "messages", kicker: "you said", unit: "messages", figure: count(t.TypedMessages), lines: []string{line}, faces: []string{"( ˘▽˘)っ旦"}}
}

func tokensCard(t daemon.StatsTotals) card {
	c := card{name: "tokens", kicker: "i wrote", unit: "tokens", figure: count(t.OutputTokens), faces: []string{"φ(゜▽゜*)♪"}}
	if s, ok := scaleOf(t.OutputTokens); ok {
		c.unit = s.word + " tokens"
		c.figure = figure{n: t.OutputTokens, format: func(n int64) string { return one(float64(n) / s.divisor) }}
	}
	if copies := rounded(t.OutputTokens, warAndPeace); copies >= 1 {
		c.lines = append(c.lines, "roughly "+em(grouped(copies))+" copies of "+em("war and peace")+". tolstoy is shaking.")
	} else {
		c.lines = append(c.lines, "not quite one "+em("war and peace")+" yet. tolstoy can rest easy, for now.")
	}
	if days := thoughtDays(t.ThoughtMs); days >= 1 {
		c.lines = append(c.lines, "and i spent "+em(one(days)+" days")+" just thinking, which is honestly very on brand.")
	} else if hours := days * 24; hours >= 1 {
		c.lines = append(c.lines, "and i spent "+em(one(hours)+" hours")+" just thinking. short, but deep.")
	}
	return c
}

func modelCard(r daemon.StatsReport) card {
	top := r.Models[0]
	calls := max(r.Totals.ProviderCalls, top.Calls)
	runners := r.Models[:min(5, len(r.Models))]
	return card{
		name: "model", kicker: "model of the year", figure: words(top.Model),
		lines: []string{em(one(percent(top.Calls, calls))+"%") + " of every call went its way. the top five:"},
		visual: func(width, frame int) []string {
			rows := make([]row, 0, len(runners))
			for _, m := range runners {
				rows = append(rows, row{label: m.Model, value: m.Calls})
			}
			return ranked(rows, width, float64(frame-rise(2))/20)
		},
		faces: []string{"(˶˃ ᵕ ˂˶)"},
	}
}

func chronotypeCard(r daemon.StatsReport) card {
	kind := chronotypeOf(r.Hours)
	quiet := int(0)
	for hour, v := range r.Hours {
		if v < r.Hours[quiet] {
			quiet = hour
		}
	}
	line := kind.line + ". you wrote the most at " + em(hourName(peakHour(r.Hours))) + " and the least at " + em(hourName(quiet)) + ". favourite day: " + em(favouriteWeekday(r.Punchcard)) + "."
	if kind == lighthouse {
		line = kind.line + ". no hour of the day got fewer than " + em(grouped(r.Hours[quiet])) + " messages. peak: " + em(hourName(peakHour(r.Hours))) + ". favourite day: " + em(favouriteWeekday(r.Punchcard)) + "."
	}
	lines := []string{line}
	if earned := badges(r); len(earned) > 0 {
		also := []string{"also: " + em(badgeNames(earned))}
		for _, b := range earned {
			also = append(also, chrome.DefaultStyles.Muted.Render(b.line)+" "+chrome.BrandInk(0.85).Render(b.face))
		}
		lines = append(lines, strings.Join(also, "\n"))
	}
	return card{
		name: "chronotype", kicker: "your chronotype", figure: words(kind.name), lines: lines,
		visual: func(width, _ int) []string { return punchcard(r.Punchcard, width) },
		faces:  []string{kind.face},
	}
}

func streakCard(r daemon.StatsReport) card {
	t := r.Totals
	line := em(grouped(t.ActiveDays)) + " active days in total."
	if d := r.BusiestDay; d != nil {
		day := dayName(d.Date)
		line += " the busiest was " + em(day) + " with " + em(grouped(d.Turns)) + " turns. what happened on " + day + "?"
	}
	return card{
		name: "streak", kicker: "longest streak", unit: "days in a row", figure: count(t.LongestStreakDays), lines: []string{line},
		visual: func(width, frame int) []string { return daysLine(r, width, frame) },
		faces:  []string{"(⊙_⊙)", "(⊙_⊙)?"},
	}
}

func pythonCard(r daemon.StatsReport) card {
	line := "and i used it like i meant it. nothing else came close."
	if tool, ok := favouriteTool(r.Tools); ok {
		line = "and i used it like i meant it. favourite move that wasn't plain python: " + em(toolName(tool.Name)) + " (" + grouped(tool.Calls) + " times)."
	}
	return card{
		name: "python", kicker: "python is my only tool", unit: "cells run", figure: count(r.Totals.Cells), lines: []string{line},
		faces: []string{"( •_•)", "( •_•)>⌐■-■", "(⌐■_■)"},
	}
}

func homeCard(r daemon.StatsReport) card {
	home := r.Workspaces[0]
	name := folder(home.Path)
	tail := "you know every corner of it by now."
	if name == "albedo" {
		tail = "we mostly worked on me. very meta."
	}
	others := r.Workspaces[1:min(5, len(r.Workspaces))]
	return card{
		name: "home", kicker: "home sweet home", figure: words(name),
		lines: []string{em(one(percent(home.Sessions, r.Totals.Sessions))+"%") + " of our " + em(grouped(r.Totals.Sessions)) + " sessions. " + tail},
		visual: func(width, _ int) []string {
			rows := make([]row, 0, len(others))
			for _, ws := range others {
				rows = append(rows, row{label: chrome.HomePath(ws.Path), value: ws.Sessions})
			}
			return listed(rows, width)
		},
		faces: []string{"(˘ω˘) ♡"},
	}
}

func madeCard(r daemon.StatsReport) card {
	facts := r.ExtensionFacts[:min(6, len(r.ExtensionFacts))]
	return card{
		name: "made", kicker: "things we made", figure: words("a lot of stuff"),
		visual: func(width, _ int) []string {
			all := make([]tile, 0, len(facts))
			for _, f := range facts {
				all = append(all, tile{grouped(f.Value), chrome.SingleLine(f.Label)})
			}
			return tileGrid(all, width, 2)
		},
		faces: []string{"ヽ(•‿•)ノ"},
	}
}

func bloopersCard(r daemon.StatsReport) card {
	line := "plus " + em(grouped(r.Totals.ProviderErrors)) + " provider errors"
	if filed, ok := fact(r, "paperclips.filed"); ok && filed > 0 {
		line += " and " + em(grouped(filed)) + " paperclips i vented about the harness"
	}
	return card{
		name: "bloopers", kicker: "the bloopers", unit: "times you stopped me", figure: count(r.Totals.TurnsInterrupted),
		lines: []string{line + ". we got through every one of them."},
		faces: []string{"(・_・;)"},
	}
}

// kaomojiText is a kaomoji the daemon counted, made safe to draw: one line,
// no escapes, and no wider than a card.
func kaomojiText(s string) string {
	return ansi.Truncate(chrome.SingleLine(s), 24, "…")
}

func kaomojiCard(k daemon.WrappedKaomojiTally) card {
	top := k.Top[0]
	runners := k.Top[1:min(5, len(k.Top))]
	return card{
		name: "kaomoji", kicker: "kaomoji of the year", figure: words(kaomojiText(top.Kaomoji)),
		lines: []string{"i used " + em(grouped(k.Total)) + " kaomoji this year, " + em(grouped(k.Distinct)) + " different ones. this one showed up " + em(counted(top.Count, "time")) + "."},
		visual: func(width, frame int) []string {
			rows := make([]row, 0, len(runners))
			for _, r := range runners {
				rows = append(rows, row{label: kaomojiText(r.Kaomoji), value: r.Count})
			}
			return ranked(rows, width, float64(frame-rise(2))/20)
		},
		faces: []string{"(*ﾟ▽ﾟ*)"},
	}
}

func finaleCard(r daemon.StatsReport, year int64) card {
	t := r.Totals
	var lines []string
	if earned := badges(r); len(earned) > 0 {
		lines = []string{"also: " + em(badgeNames(earned))}
	}
	return card{
		name: "finale", kicker: fmt.Sprintf("%d, wrapped", year), figure: words("thank you for building with me"), lines: lines,
		visual: func(width, _ int) []string {
			return tileGrid([]tile{
				{grouped(t.TypedMessages), "messages"},
				{short(t.OutputTokens), "tokens written"},
				{counted(t.LongestStreakDays, "day"), "longest streak"},
				{chronotypeOf(r.Hours).name, "chronotype"},
			}, width, 2)
		},
		faces:   []string{fmt.Sprintf("see you in %d (っ˘ω˘ς )♡", year+1)},
		seconds: 12, confetti: true,
	}
}

// mascotCard asks a question nobody has to answer: there is no state to keep,
// only a handle to say hi to.
func mascotCard() card {
	handle := ansi.SetHyperlink(MascotURL, "") + chrome.BrandInk(0.5).Bold(true).Render("@albedo.sh") + ansi.ResetHyperlink()
	return card{
		name: "mascot", kicker: "one last thing", figure: words("a mascot, maybe?"),
		lines: []string{
			"would you like albedo to have an anime-girl mascot? i already have opinions about her hair.",
			"if that's a yes, come say hi: " + handle + " on bluesky.",
		},
		visual: func(int, int) []string {
			return []string{chrome.DefaultStyles.Faint.Render(strings.TrimPrefix(MascotURL, "https://"))}
		},
		faces: []string{"(⁄ ⁄•⁄ω⁄•⁄ ⁄)"},
	}
}

// summary is the year in a few plain lines to paste somewhere, leaving out
// what the year had none of.
func summary(state daemon.WrappedState) string {
	r := *state.Report
	t := r.Totals
	lines := []string{
		fmt.Sprintf("albedo wrapped %d", state.Year),
		grouped(t.TypedMessages) + " messages · " + short(t.OutputTokens) + " tokens written",
	}
	lines = append(lines, grouped(t.LongestStreakDays)+"-day streak · "+chronotypeOf(r.Hours).name)
	if earned := badges(r); len(earned) > 0 {
		lines = append(lines, "also: "+badgeNames(earned))
	}
	if len(r.Models) > 0 {
		lines = append(lines, "model of the year: "+r.Models[0].Model)
	}
	if k := state.Kaomoji; k != nil && len(k.Top) > 0 {
		lines = append(lines, "kaomoji of the year: "+kaomojiText(k.Top[0].Kaomoji))
	}
	return strings.Join(append(lines, "made with albedo ✧"), "\n")
}
