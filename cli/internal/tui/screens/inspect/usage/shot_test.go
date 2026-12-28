package usage

import (
	"errors"
	"net/url"
	"testing"
	"time"

	"albedo/cli/internal/terminalclient/chrome"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// usageNow is the clock every usage shot is drawn at, which the answers below
// carry: the screen labels its days by them, never by the clock it is drawn on.
var usageNow = time.Date(2026, 10, 25, 18, 0, 0, 0, time.UTC)

func usageTotals(calls, errs, in, cached, writes, out, reasoning int64) daemon.UsageDay {
	return daemon.UsageDay{Calls: calls, Errors: errs, InputTokens: in, CachedInputTokens: cached, CacheCreationTokens: writes, OutputTokens: out, ReasoningTokens: reasoning}
}

// usageOn is the day that starts then, with these totals.
func usageOn(start time.Time, day daemon.UsageDay) daemon.UsageDay {
	day.Start = start.Format(time.RFC3339)
	return day
}

// usageLine is line with these totals.
func usageLine(line daemon.UsageLine, totals daemon.UsageDay) daemon.UsageLine {
	line.Calls, line.Errors = totals.Calls, totals.Errors
	line.InputTokens, line.CachedInputTokens, line.CacheCreationTokens = totals.InputTokens, totals.CachedInputTokens, totals.CacheCreationTokens
	line.OutputTokens, line.ReasoningTokens = totals.OutputTokens, totals.ReasoningTokens
	return line
}

// usageWeek is seven days ending with usageNow's, the earlier ones lighter and
// one of them idle.
func usageWeek() daemon.UsageSummary {
	totals := []daemon.UsageDay{
		usageTotals(14, 0, 210_000, 160_000, 0, 9_400, 1_200),
		usageTotals(0, 0, 0, 0, 0, 0, 0),
		usageTotals(31, 2, 640_000, 520_000, 18_000, 22_000, 4_100),
		usageTotals(9, 0, 88_000, 60_000, 0, 3_100, 0),
		usageTotals(52, 1, 1_450_000, 1_210_000, 30_000, 61_000, 9_800),
		usageTotals(17, 0, 300_000, 240_000, 0, 12_500, 2_000),
		usageTotals(22, 1, 410_000, 330_000, 0, 15_800, 2_600),
	}
	var days []daemon.UsageDay
	for i, t := range totals {
		days = append(days, usageOn(time.Date(2026, 10, 19+i, 0, 0, 0, 0, time.UTC), t))
	}
	return daemon.UsageSummary{GeneratedAt: usageNow.Format(time.RFC3339), Days: days}
}

// usageToday is the day alone, for its total and its models, and the scopes the
// window saw.
func usageToday() daemon.UsageSummary {
	return daemon.UsageSummary{
		GeneratedAt: usageNow.Format(time.RFC3339),
		Days:        []daemon.UsageDay{usageOn(time.Date(2026, 10, 25, 0, 0, 0, 0, time.UTC), usageTotals(22, 1, 410_000, 330_000, 0, 15_800, 2_600))},
		Lines: []daemon.UsageLine{
			usageLine(daemon.UsageLine{Profile: "work", Provider: "claude", Account: new("dawn@example.com"), Model: "example-large"}, usageTotals(15, 0, 380_000, 310_000, 0, 12_000, 2_000)),
			usageLine(daemon.UsageLine{Profile: "home", Provider: "responses:https://chatgpt.com/backend-api", Model: "example-mini"}, usageTotals(7, 1, 30_000, 20_000, 0, 3_800, 600)),
		},
		Scopes: []daemon.UsageScope{
			{Provider: "claude", Account: new("dawn@example.com")},
			{Provider: "responses:https://chatgpt.com/backend-api"},
		},
	}
}

// usageHeavy is a week a busy account reaches: a billion tokens in one model, a
// cache-heavy day, and names longer than any column.
func usageHeavy() (daemon.UsageSummary, daemon.UsageSummary) {
	week := usageWeek()
	week.Days[len(week.Days)-1] = usageOn(usageNow.Truncate(24*time.Hour).AddDate(0, 0, 0), usageTotals(1_204, 3, 2_345_700_000, 2_100_000_000, 0, 41_000_000, 6_000_000))
	week.Days[len(week.Days)-2] = usageOn(usageNow.Truncate(24*time.Hour).AddDate(0, 0, -1), usageTotals(980, 0, 1_120_000_000, 990_000_000, 0, 22_000_000, 3_000_000))
	today := usageToday()
	today.Days[0] = week.Days[len(week.Days)-1]
	today.Lines = []daemon.UsageLine{
		usageLine(daemon.UsageLine{Profile: "work", Provider: "chat_completions:https://api.anthropic.com", Account: new("dawn.marchetti@example-corporation.com"), Model: "example-opus-4-5-extended-thinking-preview"}, usageTotals(1_180, 3, 2_310_000_000, 2_080_000_000, 0, 39_000_000, 5_800_000)),
		usageLine(daemon.UsageLine{Profile: "home", Provider: "chat_completions:http://127.0.0.1:57188/t/1", Model: "example-mini"}, usageTotals(24, 0, 35_700_000, 20_000_000, 0, 2_000_000, 200_000)),
	}
	return today, week
}

// usagePools is what the real ledger records: each pooled account is the uuid
// the provider minted, ollama records its own profile name, and one line of it
// records no account at all.
func usagePools() (daemon.UsageSummary, daemon.UsageSummary) {
	today := usageToday()
	today.Lines = []daemon.UsageLine{
		usageLine(daemon.UsageLine{Profile: "codex", Provider: "responses:https://chatgpt.com/backend-api", Account: new("df3eba1d-874a-4762-8d64-7e2feb475634"), Model: "example-large"}, usageTotals(12, 0, 340_000, 290_000, 0, 11_000, 1_800)),
		usageLine(daemon.UsageLine{Profile: "codex", Provider: "responses:https://chatgpt.com/backend-api", Account: new("b7e889d5-3c41-4f0a-9a6e-2d1f5b8c7a10"), Model: "example-large"}, usageTotals(6, 0, 120_000, 98_000, 0, 4_200, 700)),
		usageLine(daemon.UsageLine{Profile: "ollama", Provider: "chat_completions:https://ollama.com/v1", Model: "example-mini"}, usageTotals(3, 0, 24_000, 0, 0, 2_600, 0)),
		usageLine(daemon.UsageLine{Profile: "ollama", Provider: "chat_completions:https://ollama.com/v1", Account: new("ollama"), Model: "example-mini"}, usageTotals(1, 0, 6_000, 0, 0, 800, 0)),
	}
	return today, usageWeek()
}

func usageModel(width, height int) Model {
	m := New(nil)
	m.SetSize(width, height)
	m, _ = m.Update(usageLoadedMsg{Gen: m.Generation, Today: usageToday(), Week: usageWeek()})
	return m
}

// usageShot draws the screen after these keys, from the answers given.
func usageShotFrom(answers func() (daemon.UsageSummary, daemon.UsageSummary), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := New(nil)
		m.SetSize(width, height)
		today, week := answers()
		m, _ = m.Update(usageLoadedMsg{Gen: m.Generation, Today: today, Week: week})
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

func usageShot(keys ...tea.Msg) func(width, height int) string {
	return usageShotFrom(func() (daemon.UsageSummary, daemon.UsageSummary) { return usageToday(), usageWeek() }, keys...)
}

func init() {
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	// The rows are today's models, then the days newest first: two models, then
	// today, the 24th, the busy 23rd, and so on back to the idle 20th.
	tuishots.Register("usage",
		tuishots.State{Name: "list", View: usageShot()},
		tuishots.State{Name: "a-model", View: usageShot(down)},
		tuishots.State{Name: "a-day", View: usageShot(down, down)},
		tuishots.State{Name: "a-busy-day", View: usageShot(down, down, down, down)},
		tuishots.State{Name: "an-idle-day", View: usageShot(down, down, down, down, down, down, down)},
		tuishots.State{Name: "filtering", View: usageShot(tuishots.Typed("mini")...)},
		tuishots.State{Name: "no-match", View: usageShot(tuishots.Typed("zzz")...)},
		tuishots.State{Name: "refreshing", View: usageShot(tea.KeyPressMsg{Code: 'r', Mod: tea.ModCtrl})},
		tuishots.State{Name: "loading", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			return m.View()
		}},
		tuishots.State{Name: "first-day", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			one := daemon.UsageSummary{GeneratedAt: usageNow.Format(time.RFC3339), Days: usageToday().Days}
			m, _ = m.Update(usageLoadedMsg{Gen: m.Generation, Today: one, Week: one})
			return m.View()
		}},
		// A window with more than the busiest hundred models: the list is cut,
		// and says so rather than looking whole.
		tuishots.State{Name: "cut-lines", View: func(width, height int) string {
			m := usageModel(width, height)
			today := usageToday()
			today.LinesTruncated = true
			m, _ = m.Update(usageLoadedMsg{Gen: m.Generation, Today: today, Week: usageWeek()})
			return m.View()
		}},
		// A week a heavy account reaches: billions in one model, a cache-heavy
		// day, and names that do not fit their columns.
		tuishots.State{Name: "long-names", View: usageShotFrom(usageHeavy)},
		// The accounts the ledger really records: uuids under one profile, an
		// account named after its profile, and one with no account at all.
		tuishots.State{Name: "uuid-accounts", View: usageShotFrom(usagePools)},
		// A refresh that failed with the last good read still on screen.
		tuishots.State{Name: "failed-refresh", View: func(width, height int) string {
			m := usageModel(width, height)
			m, _ = m.Update(usageLoadedMsg{Gen: m.Generation, Err: screenstate.ReadError{Cause: &url.Error{
				Op:  "Get",
				URL: "http://127.0.0.1:4318/usage?days=1",
				Err: errors.New("dial tcp 127.0.0.1:4318: connect: connection refused"),
			}}})
			return m.View()
		}},
		tuishots.State{Name: "empty", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			m, _ = m.Update(usageLoadedMsg{Gen: m.Generation})
			return m.View()
		}},
		tuishots.State{Name: "load-failed", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			m, _ = m.Update(usageLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
	)
}

func (m *Model) View() string                        { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }
func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
