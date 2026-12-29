package quota

import (
	"errors"
	"fmt"
	"math"
	"testing"
	"time"

	"albedo/cli/internal/terminalclient/chrome"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// quotaNow is the clock every quota shot is drawn at, in UTC so the pictures
// do not depend on the machine.
var quotaNow = time.Date(2026, 10, 9, 12, 0, 0, 0, time.UTC)

func quotaReading(provider, account, id, label string, percent float64, window string, seconds int64, resetsIn, seenAgo time.Duration) daemon.QuotaObservation {
	resets := quotaNow.Add(resetsIn).Format(time.RFC3339)
	return daemon.QuotaObservation{
		Provider: provider, AccountID: account, LimitID: id, Label: label,
		UsedPercent: &percent, WindowLabel: &window, WindowSeconds: &seconds,
		ResetsAt: &resets, Status: "ok", Source: "poll",
		ObservedAt: quotaNow.Add(-seenAgo).Format(time.RFC3339),
	}
}

func quotaFixture() []daemon.QuotaObservation {
	plan := "Max 5x"
	five := quotaReading("anthropic", "dawn@example.com", "five_hour", "5 hour", 62, "5 hour", 5*3600, 2*time.Hour+14*time.Minute, 4*time.Minute)
	five.Plan = &plan
	week := quotaReading("anthropic", "dawn@example.com", "seven_day", "7 day", 23, "7 day", 7*24*3600, 4*24*time.Hour+3*time.Hour, 4*time.Minute)
	week.Plan = &plan
	hyper := quotaReading("hyper", "charm-hyper", "primary", "Primary", 85, "1 hour", 3600, 21*time.Minute, time.Minute)
	codex := quotaReading("openai-codex", "dawn-chatgpt", "primary", "5 hour", 97, "5 hour", 5*3600, 38*time.Minute, 2*time.Minute)
	stale := quotaReading("google-antigravity", "dawn@gmail.com", "gemini", "Gemini", 41, "1 day", 24*3600, 20*time.Hour, 3*time.Hour)
	broken := daemon.QuotaObservation{
		Provider: "deepseek", AccountID: "deepseek", LimitID: "balance", Label: "Balance",
		Status: "error", Source: "poll", ObservedAt: quotaNow.Add(-6 * time.Minute).Format(time.RFC3339),
		Error: &protocol.SafeReason{Code: "quota_failed", Detail: "the provider answered 401: the API key was rejected"},
	}
	copilotPlan := "business"
	copilotText := "26843 credits used"
	copilotResets := quotaNow.Add(2*24*time.Hour + 15*time.Hour).Format(time.RFC3339)
	copilot := daemon.QuotaObservation{
		Provider: "github-copilot", AccountID: "karitham", LimitID: "premium_interactions", Label: "Premium interactions",
		Plan: &copilotPlan, UsedText: &copilotText, ResetsAt: &copilotResets, Status: "ok", Source: "poll",
		ObservedAt: quotaNow.Add(-time.Minute).Format(time.RFC3339),
	}
	staleText := copilot
	staleText.AccountID = "stale-co"
	staleText.ObservedAt = quotaNow.Add(-3 * time.Hour).Format(time.RFC3339)
	return []daemon.QuotaObservation{five, week, hyper, codex, stale, broken, copilot, staleText}
}

// quotaTrailFixture is a limit's readings every ten minutes over its trail:
// in each window the percent climbs from nothing toward that window's peak
// and falls back at the reset. The newest window ends at the reading itself.
func quotaTrailFixture(r daemon.QuotaObservation) []quotaPoint {
	window := float64(*r.WindowSeconds) * float64(time.Second)
	resets, _ := resetOf(r)
	seen, _ := parseStamp(r.ObservedAt)
	// windowsBack counts whole windows between at and the one the reset closes.
	phase := func(at time.Time) (back int, progress float64) {
		x := float64(resets.Sub(at)) / window
		return int(math.Floor(x)), 1 - (x - math.Floor(x))
	}
	_, now := phase(seen)
	peaks := []float64{0, 71, 44, 88, 52, 36, 64, 79}
	var points []quotaPoint
	for at := seen.Add(-quotaTrailSpan(r)); !at.After(seen); at = at.Add(10 * time.Minute) {
		back, progress := phase(at)
		peak := peaks[back%len(peaks)]
		if back == 0 {
			peak = *r.UsedPercent / max(now, 0.05)
		}
		points = append(points, quotaPoint{At: at, Percent: min(100, peak*progress)})
	}
	return points
}

func quotaModel(width, height int) Model {
	m := New(nil)
	m.SetSize(width, height)
	m, _ = m.Update(quotaLoadedMsg{Gen: m.Generation, At: quotaNow, Readings: quotaFixture()})
	return m
}

// quotaWithTrails is a screen whose limits have all had their history read.
func quotaWithTrails(width, height int) Model {
	m := quotaModel(width, height)
	for _, r := range m.readings {
		if r.UsedPercent != nil {
			m, _ = m.Update(quotaHistoryMsg{Gen: m.Generation, Key: quotaKey(r), Points: quotaTrailFixture(r)})
		}
		if _, text, known := usedOf(r); known && text != "" {
			m, _ = m.Update(quotaHistoryMsg{Gen: m.Generation, Key: quotaKey(r), Counts: quotaCountFixture(r)})
		}
	}
	return m
}

// quotaCountFixture is a text limit's counts over its trail: a credit count
// climbing since the last reset, ending at the reading itself.
func quotaCountFixture(r daemon.QuotaObservation) []quotaCount {
	seen, _ := parseStamp(r.ObservedAt)
	var counts []quotaCount
	for i, n := range []int{24100, 25510, 26843} {
		at := seen.Add(-time.Duration(2-i) * 10 * time.Minute)
		counts = append(counts, quotaCount{At: at, Text: fmt.Sprintf("%d credits used", n)})
	}
	return counts
}

func quotaShot(model func(width, height int) Model, keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := model(width, height)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// quotaSingleFixture is one account whose short window began ten minutes ago
// with nothing used yet, and whose week is all used.
func quotaSingleFixture(account string) []daemon.QuotaObservation {
	plan := "Pro"
	fresh := quotaReading("openai-codex", account, "primary", "5 hour", 0, "5 hour", 5*3600, 4*time.Hour+50*time.Minute, time.Minute)
	spent := quotaReading("openai-codex", account, "secondary", "7 day", 100, "7 day", 7*24*3600, 2*24*time.Hour+6*time.Hour, time.Minute)
	fresh.Plan, spent.Plan = &plan, &plan
	return []daemon.QuotaObservation{fresh, spent}
}

// quotaReadings is a screen showing these readings, every trail read.
func quotaReadings(readings []daemon.QuotaObservation) func(width, height int) Model {
	return func(width, height int) Model {
		m := New(nil)
		m.SetSize(width, height)
		m, _ = m.Update(quotaLoadedMsg{Gen: m.Generation, At: quotaNow, Readings: readings})
		for _, r := range m.readings {
			m, _ = m.Update(quotaHistoryMsg{Gen: m.Generation, Key: quotaKey(r), Points: quotaTrailFixture(r)})
		}
		return m
	}
}

// quotaFocused is a screen with the cursor on one limit, by key: row order
// follows the daemon's, so counting key presses would silently retarget a
// shot whenever a fixture gains a row.
func quotaFocused(model func(width, height int) Model, key string) func(width, height int) string {
	return func(width, height int) string {
		m := model(width, height)
		m.FocusKey(key)
		return m.View()
	}
}

func init() {
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	single := quotaReadings(quotaSingleFixture("dawn-chatgpt"))
	tuishots.Register("quota",
		tuishots.State{Name: "list", View: quotaShot(quotaWithTrails)},
		tuishots.State{Name: "warm", View: quotaFocused(quotaWithTrails, "hyper/charm-hyper/primary")},
		tuishots.State{Name: "hot", View: quotaFocused(quotaWithTrails, "openai-codex/dawn-chatgpt/primary")},
		tuishots.State{Name: "stale", View: quotaFocused(quotaWithTrails, "google-antigravity/dawn@gmail.com/gemini")},
		tuishots.State{Name: "failed", View: quotaFocused(quotaWithTrails, "deepseek/deepseek/balance")},
		tuishots.State{Name: "history-loading", View: quotaShot(quotaModel)},
		tuishots.State{Name: "text-limit", View: quotaFocused(quotaWithTrails, "github-copilot/karitham/premium_interactions")},
		tuishots.State{Name: "text-fresh", View: quotaFocused(quotaModel, "github-copilot/karitham/premium_interactions")},
		tuishots.State{Name: "text-stale", View: quotaFocused(quotaWithTrails, "github-copilot/stale-co/premium_interactions")},
		tuishots.State{Name: "filtering", View: quotaShot(quotaWithTrails, tuishots.Typed("hyper")...)},
		tuishots.State{Name: "no-match", View: quotaShot(quotaWithTrails, tuishots.Typed("zzz")...)},
		tuishots.State{Name: "history-failed", View: func(width, height int) string {
			m := quotaModel(width, height)
			r, _ := m.current()
			m, _ = m.Update(quotaHistoryMsg{Gen: m.Generation, Key: quotaKey(r), Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
		tuishots.State{Name: "refreshing", View: quotaShot(quotaWithTrails, down, tea.KeyPressMsg{Code: 'r', Mod: tea.ModCtrl})},
		tuishots.State{Name: "single-group", View: quotaShot(single)},
		tuishots.State{Name: "limit-spent", View: quotaShot(single, down)},
		tuishots.State{Name: "long-account", View: quotaShot(quotaReadings(quotaSingleFixture("dawn.mayer+albedo-quota@research-team.workspace.example.com")))},
		tuishots.State{Name: "loading", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			return m.View()
		}},
		tuishots.State{Name: "empty", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			m, _ = m.Update(quotaLoadedMsg{Gen: m.Generation, At: quotaNow})
			return m.View()
		}},
		tuishots.State{Name: "load-failed", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			m, _ = m.Update(quotaLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
	)
}

func (m *Model) View() string                        { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }
func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
