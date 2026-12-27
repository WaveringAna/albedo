// Gallery states of the /config screen; TestShotGallery/config draws them.
// Without ALBEDO_SHOT_DIR they are only built, which keeps each one buildable.
package fields

import (
	"errors"
	"slices"
	"testing"

	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/tui/screens/settings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// gallerySections are the declared settings every config state starts from:
// one extension with a saved value beside its defaults, one the daemon cannot
// read, one whose only setting is text, the daemon's own limits, one saved as
// unlimited, and outbound routes as a map and choices. The unreadable one is web search,
// so it heads the screen.
var gallerySections = []daemon.ExtensionSettingsSection{
	{
		Name:        "rolling",
		Label:       "rolling summary compaction",
		Category:    daemon.SettingContext,
		Description: "Incremental summary, recent-user recap, and verbatim conversation tail",
		Fields: []daemon.ExtensionSetting{
			{Key: "contextWindowTokens", Label: "context window", Description: "Tokens this strategy compacts against; unset follows the model's own window.", Kind: daemon.SettingInteger, Minimum: new(int64(1)), Maximum: new(int64(10_000_000))},
			{Key: "triggerPercent", Label: "trigger", Description: "Percent of the context window at which a compaction runs.", Kind: daemon.SettingInteger, Minimum: new(int64(1)), Maximum: new(int64(99)), Default: daemon.SettingValue{Number: new(int64(80))}, Saved: daemon.SettingValue{Number: new(int64(70))}},
			{Key: "tailPercent", Label: "Tail", Description: "Percent of the window kept verbatim as the newest tail.", Kind: daemon.SettingInteger, Minimum: new(int64(0)), Maximum: new(int64(99)), Default: daemon.SettingValue{Number: new(int64(25))}},
		},
	},
	{
		Name:        "exa",
		Label:       "Exa",
		Category:    daemon.SettingWebSearch,
		Description: "Search and page fetching through exa",
		Problem:     "exa triggerPercent must be a whole number from 1 to 99",
		Fields: []daemon.ExtensionSetting{
			{Key: "endpoint", Label: "endpoint", Description: "Base URL of the exa API.", Kind: daemon.SettingText, Default: daemon.SettingValue{Text: new("https://api.exa.ai")}},
		},
	},
	{
		Name:        "subagents",
		Label:       "subagents",
		Category:    daemon.SettingAgents,
		Description: "How many agents a session may keep open, and how deep they may nest.",
		Fields: []daemon.ExtensionSetting{
			{Key: "maxOpenChildren", Label: "open children", Description: "Children one session may have open at once; closing one frees its place. -1 takes the cap away.", Kind: daemon.SettingLimit, Minimum: new(int64(1)), Maximum: new(int64(1000)), Default: daemon.SettingValue{Number: new(int64(12))}, Saved: daemon.SettingValue{Number: new(int64(daemon.SettingNoLimit))}},
			{Key: "maxDepth", Label: "nesting depth", Description: "Generations of agents below a root session; its children are depth 1.", Kind: daemon.SettingLimit, Minimum: new(int64(1)), Maximum: new(int64(1000)), Default: daemon.SettingValue{Number: new(int64(3))}},
		},
	},
	{
		Name:        "network",
		Label:       "outbound network",
		Category:    daemon.SettingTools,
		Description: "Where each service connects: directly, or through a proxy.",
		Fields: []daemon.ExtensionSetting{
			{Key: "proxies", Label: "proxies", Description: "Named proxies: socks5h://host:port, socks5://host:port or http://host:port.", Kind: daemon.SettingMap, Saved: daemon.SettingValue{Map: map[string]string{"trimounts": "socks5h://127.0.0.1:1080", "lab": "http://proxy.lab.example.com:3128"}}},
			{Key: "services", Label: "services", Description: "The route each service takes.", Kind: daemon.SettingChoices, Options: []string{"direct"}, OptionsFrom: "proxies", Rows: serviceRows("discord", "colab", "mcp", "models", "anthropic-api", "antigravity", "bedrock", "claude", "codex", "exa", "github-copilot", "mistral", "openai", "opencode-go", "opencode-zen", "perplexity", "vertex"), Saved: daemon.SettingValue{Map: map[string]string{"discord": "trimounts", "codex": "direct"}}},
			{Key: "profiles", Label: "profiles", Description: "The route each provider profile's model requests take.", Kind: daemon.SettingChoices, Options: []string{"direct"}, OptionsFrom: "proxies", Rows: []protocol.DeclaredSettingRow{{Name: "claude-work", Unset: "claude"}, {Name: "codex", Unset: "codex"}}, Saved: daemon.SettingValue{Map: map[string]string{"old-work": "lab"}}},
		},
	},
}

func init() {
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	right, ctrlD := tea.KeyPressMsg{Code: tea.KeyRight}, tea.KeyPressMsg{Code: 'd', Mod: tea.ModCtrl}
	// Six rows come before the network section's: the proxies header, lab,
	// trimounts, the add row, the services header, default, discord.
	downs := func(n int, then ...tea.Msg) []tea.Msg { return append(slices.Repeat([]tea.Msg{down}, n), then...) }
	refused := func(message string, keys ...tea.Msg) func(width, height int) string {
		return func(width, height int) string {
			m := configModel(width, height, nil)
			for _, key := range keys {
				m, _ = m.Update(key)
			}
			m, _ = m.Update(configSavedMsg{Gen: m.Generation, Err: &daemon.APIError{StatusCode: 400, Code: "invalid_settings", Message: message}})
			return m.View()
		}
	}
	typed := func(text string) []tea.Msg {
		var keys []tea.Msg
		for _, r := range text {
			keys = append(keys, tea.KeyPressMsg{Code: r, Text: string(r)})
		}
		return keys
	}
	tuishots.Register("config",
		tuishots.State{Name: "list", View: configShot(nil, down)},
		tuishots.State{Name: "list-saved", View: configShot(nil, down, down)},
		tuishots.State{Name: "list-problem", View: configShot(nil)},
		tuishots.State{Name: "section-without-fields", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			sections := slices.Concat(gallerySections, []daemon.ExtensionSettingsSection{{Name: "notes", Label: "compaction notes", Category: daemon.SettingContext, Description: "Scratch notes the model keeps", Problem: "notes must be an object"}})
			m, _ = m.Update(LoadedMsg{Gen: m.Generation, Settings: daemon.ExtensionSettings{Sections: sections, ETag: `"settings-a"`}})
			return m.View()
		}},
		tuishots.State{Name: "filtering", View: configShot(nil, typed("trigger")...)},
		tuishots.State{Name: "filter-extension", View: configShot(nil, typed("exa")...)},
		tuishots.State{Name: "no-match", View: configShot(nil, typed("zzz")...)},
		tuishots.State{Name: "saving", View: configShot(func(m *Model) { m.Saving = true })},
		tuishots.State{Name: "notice", View: configShot(func(m *Model) {
			m.Notice, m.noticeWarns = "These settings changed elsewhere. Review them before saving again.", true
		})},
		tuishots.State{Name: "loading", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			return m.View()
		}},
		tuishots.State{Name: "empty", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			m, _ = m.Update(LoadedMsg{Gen: m.Generation, Settings: daemon.ExtensionSettings{ETag: `"settings-a"`}})
			return m.View()
		}},
		tuishots.State{Name: "load-failed", View: func(width, height int) string {
			m := New(nil)
			m.SetSize(width, height)
			m, _ = m.Update(LoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
		tuishots.State{Name: "form-open", View: configShot(nil, down, enter)},
		tuishots.State{Name: "form-invalid", View: configShot(nil, append([]tea.Msg{down, enter}, typed("lots")...)...)},
		tuishots.State{Name: "form-saving", View: configShot(nil, down, enter, enter)},
		tuishots.State{Name: "form-long-value", View: configShot(nil, append([]tea.Msg{enter}, typed("https://search-proxy.internal.example.com/exa/v1/team-research")...)...)},
		tuishots.State{Name: "network", View: configShot(nil, downs(6)...)},
		tuishots.State{Name: "network-choice", View: configShot(nil, downs(12)...)},
		tuishots.State{Name: "network-proxy", View: configShot(nil, downs(7)...)},
		tuishots.State{Name: "filter-network", View: configShot(nil, typed("discord")...)},
		tuishots.State{Name: "pick-saving", View: configShot(nil, downs(12, right)...)},
		tuishots.State{Name: "proxy-form", View: configShot(nil, downs(7, enter)...)},
		tuishots.State{Name: "proxy-add", View: configShot(nil, append(downs(9, enter), typed("home")...)...)},
		tuishots.State{Name: "proxy-add-taken", View: configShot(nil, append(downs(9, enter), typed("lab")...)...)},
		tuishots.State{Name: "proxy-delete", View: configShot(nil, downs(7, ctrlD)...)},
		tuishots.State{Name: "proxy-delete-refused", View: refused("services discord: trimounts is not one of direct, lab", downs(8, ctrlD, enter)...)},
		tuishots.State{Name: "proxy-form-refused", View: refused("proxy URL requires a host and a port", slices.Concat(downs(7, enter), typed("x"), []tea.Msg{enter})...)},
		tuishots.State{Name: "form-changed-elsewhere", View: func(width, height int) string {
			m := configModel(width, height, nil)
			for _, key := range []tea.Msg{down, enter, enter} {
				m, _ = m.Update(key)
			}
			m, _ = m.Update(configSavedMsg{Gen: m.Generation, Err: &daemon.APIError{StatusCode: 412, Code: "precondition_failed", Message: "These settings changed since you loaded them. Reload this settings group before applying your edits again."}})
			m, _ = m.Update(LoadedMsg{Gen: m.Generation, Settings: daemon.ExtensionSettings{Sections: gallerySections, ETag: `"settings-b"`}})
			return m.View()
		}},
		tuishots.State{Name: "form-refused", View: refused("rolling percentages must satisfy 0 < tailPercent < triggerPercent < 100", down, enter)},
		tuishots.State{Name: "terminal", View: configShot(nil, downs(36)...)},
		tuishots.State{Name: "terminal-saving", View: configShot(nil, downs(36, right)...)},
		tuishots.State{Name: "terminal-pretty", View: withNames(NamesPretty, configShot(nil, downs(36)...))},
		tuishots.State{Name: "terminal-session-filter", View: configShot(nil, downs(38)...)},
		tuishots.State{Name: "chat-display", View: chatDisplayShot("capped")},
		tuishots.State{Name: "live-output", View: chatDisplayShot("capped", down)},
		tuishots.State{Name: "live-output-pick", View: chatDisplayShot("off", down, down)},
		tuishots.State{Name: "live-output-saving", View: chatDisplayShot("capped", down, down, right)},
		tuishots.State{Name: "prometheus-filter", View: configShot(func(m *Model) {
			ui := daemon.UIPreferences{Prometheus: new(true), PrometheusStatus: "running"}
			*m, _ = m.Update(LoadedMsg{Gen: m.Generation, UI: ui, Settings: daemon.ExtensionSettings{Sections: gallerySections}})
		}, typed("prometheus")...)},
		tuishots.State{Name: "prometheus-off", View: prometheusShot(new(false), "off")},
		tuishots.State{Name: "prometheus-start", View: prometheusShot(new(true), "off")},
		tuishots.State{Name: "prometheus-running", View: prometheusShot(new(true), "running")},
		tuishots.State{Name: "prometheus-stop", View: prometheusShot(new(false), "running")},
		tuishots.State{Name: "prometheus-unconfigured", View: prometheusShot(new(true), "unconfigured")},
		tuishots.State{Name: "prometheus-invalid", View: prometheusShot(new(true), "invalid_config")},
		tuishots.State{Name: "prometheus-bind-failed", View: prometheusShot(new(true), "bind_failed")},
		tuishots.State{Name: "prometheus-unsupported", View: prometheusShot(nil, "")},
	)
}

// serviceRows are the services rows: default, which is direct while unset,
// and one per service, which takes default while unset.
func serviceRows(services ...string) []protocol.DeclaredSettingRow {
	rows := []protocol.DeclaredSettingRow{{Name: "default", Unset: "direct"}}
	for _, service := range services {
		rows = append(rows, protocol.DeclaredSettingRow{Name: service, Unset: "default"})
	}
	return rows
}

// configModel is the screen loaded with the gallery's declared settings.
func configModel(width, height int, setup func(*Model)) Model {
	m := New(nil)
	m.SetSize(width, height)
	m, _ = m.Update(LoadedMsg{Gen: m.Generation, Settings: daemon.ExtensionSettings{Sections: gallerySections, ETag: `"settings-a"`}})
	if setup != nil {
		setup(&m)
	}
	return m
}

func configShot(setup func(*Model), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := configModel(width, height, setup)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// chatDisplayShot is the chat display page with the live output shared
// settings hold.
func chatDisplayShot(liveOutput string, keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := ForDestination(nil, settings.ChatDisplay, nil, nil)
		m.SetSize(width, height)
		ui := daemon.UIPreferences{AssistantName: "Luna", LiveOutput: liveOutput, ETag: `"ui-a"`}
		m, _ = m.Update(LoadedMsg{Gen: m.Generation, UI: ui, Settings: daemon.ExtensionSettings{Sections: gallerySections, ETag: `"settings-a"`}})
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

func prometheusShot(enabled *bool, status string) func(width, height int) string {
	return func(width, height int) string {
		m := ForDestination(nil, settings.PrometheusMetrics, nil, nil)
		m.SetSize(width, height)
		ui := daemon.UIPreferences{Prometheus: enabled, PrometheusStatus: status, ETag: `"ui-a"`}
		m, _ = m.Update(LoadedMsg{Gen: m.Generation, UI: ui})
		return m.View()
	}
}

func (m *Model) View() string { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }

func withNames(names NameStyle, draw func(int, int) string) func(int, int) string {
	return func(w, h int) string {
		before := CurrentPreferences()
		defer SetPreferences(before)
		p := before
		p.Names = names
		SetPreferences(p)
		return draw(w, h)
	}
}
