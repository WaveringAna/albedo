package modelpicker

import (
	"errors"
	"net/http"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// capsAnswer is the daemon's reply to the cap change the picker is waiting on.
type capsAnswer struct{ err error }

// pickerSet is what the app does to the picker from outside, between keys.
type pickerSet func(*Picker)

// The /model picker's screenshot states, centered on the compaction window a
// model can be given for every session.
func init() {
	key := func(code rune, mod tea.KeyMod) tea.Msg { return tea.KeyPressMsg{Code: code, Mod: mod} }
	edit := key('e', tea.ModCtrl)
	enter := key(tea.KeyEnter, 0)
	down := key(tea.KeyDown, 0)
	text := func(s string) tea.Msg { return tea.KeyPressMsg{Code: tea.KeyExtended, Text: s} }
	backspaces := func(n int) []tea.Msg {
		keys := make([]tea.Msg, n)
		for i := range keys {
			keys[i] = key(tea.KeyBackspace, 0)
		}
		return keys
	}
	saved, refused := capsAnswer{}, capsAnswer{&daemon.APIError{
		StatusCode: http.StatusPreconditionFailed,
		Code:       "precondition_failed",
		Message:    "These settings changed since you loaded them. Reload this settings group before applying your edits again.",
	}}
	tab := key(tea.KeyTab, 0)
	tuishots.Register("model",
		tuishots.State{Name: "list", View: pickerShot()},
		tuishots.State{Name: "save-reasoning-confirm", View: pickerShot(key('s', tea.ModCtrl))},
		tuishots.State{Name: "effort-profile-unsupported", View: pickerShot(pickerSet(func(m *Picker) {
			m.effort = "inherit"
			m.catalogs[0].settings.Effort = new("max")
		}))},
		tuishots.State{Name: "effort-legacy", View: pickerShot(pickerSet(func(m *Picker) { m.effort = "" }))},
		tuishots.State{Name: "effort-no-control", View: pickerShot(down, pickerSet(func(m *Picker) { m.effort = "default" }))},
		tuishots.State{Name: "effort-default-known", View: pickerShot(pickerSet(func(m *Picker) { m.effort = "inherit" }))},
		tuishots.State{Name: "effort-fallback", View: pickerShot(pickerSet(func(m *Picker) {
			m.effort = "default"
			m.catalogs[0].models[0].DefaultEffortSource = "albedo"
			m.rows[0].model.DefaultEffortSource = "albedo"
		}))},
		tuishots.State{Name: "effort-model-default", View: pickerShot(pickerSet(func(m *Picker) { m.effort = "default" }))},
		tuishots.State{Name: "effort-profile-override", View: pickerShot(pickerSet(func(m *Picker) {
			m.effort = "inherit"
			m.catalogs[0].settings.Effort = new("high")
		}))},
		tuishots.State{Name: "effort-profile-bypass", View: pickerShot(pickerSet(func(m *Picker) {
			m.effort = "inherit"
			m.catalogs[0].settings.Effort = new("high")
		}), key('t', tea.ModCtrl))},
		tuishots.State{Name: "effort-unsupported", View: pickerShot(down, down)},
		tuishots.State{Name: "effort-default-unknown", View: pickerShot(down, down, pickerSet(func(m *Picker) { m.effort = "default" }))},

		tuishots.State{Name: "blue-supported", View: bluePickerShot("supported", "", "", false, "")},
		tuishots.State{Name: "blue-ineligible", View: bluePickerShot("unsupported", "", "", false, "")},
		tuishots.State{Name: "blue-unknown", View: bluePickerShot("unknown", "", "", false, "")},
		tuishots.State{Name: "blue-saved", View: bluePickerShot("supported", "daybreak_blue", "", false, "")},
		tuishots.State{Name: "blue-saved-unknown", View: bluePickerShot("unknown", "daybreak_blue", "", false, "")},
		tuishots.State{Name: "blue-filter", View: bluePickerShot("supported", "", "daybreak blue", false, "")},
		tuishots.State{Name: "blue-pending", View: bluePickerShot("supported", "", "daybreak blue", true, "")},
		tuishots.State{Name: "blue-refused", View: bluePickerShot("supported", "", "daybreak blue", false, "Daybreak Blue unavailable for selected account/model")},
		tuishots.State{Name: "compact-saved", View: pickerShot(down, down)},
		tuishots.State{Name: "compact-editing", View: pickerShot(edit)},
		tuishots.State{Name: "compact-typed", View: pickerShot(edit, text("100k"))},
		tuishots.State{Name: "compact-invalid", View: pickerShot(edit, text("2m"), enter)},
		tuishots.State{Name: "compact-garbled", View: pickerShot(edit, text("lots"), enter)},
		tuishots.State{Name: "compact-saving", View: pickerShot(edit, text("100k"), enter)},
		tuishots.State{Name: "compact-chosen", View: pickerShot(edit, text("100k"), enter, saved)},
		tuishots.State{Name: "compact-refused", View: pickerShot(edit, text("100k"), enter, refused)},
		tuishots.State{Name: "compact-edit-saved", View: pickerShot(down, down, edit)},
		tuishots.State{Name: "compact-cleared", View: pickerShot(append([]tea.Msg{down, down, edit}, append(backspaces(4), enter, saved)...)...)},
		tuishots.State{Name: "compact-no-window", View: pickerShot(down, down, down)},
		tuishots.State{Name: "cap-default", View: pickerShot(down, down, down, down)},
		tuishots.State{Name: "cap-saving", View: pickerShot(down, down, down, down, tab)},
		tuishots.State{Name: "cap-raised", View: pickerShot(down, down, down, down, tab, saved)},
		tuishots.State{Name: "filtering", View: pickerShot(text("mini"))},
		tuishots.State{Name: "no-match", View: pickerShot(text("zzz"))},
		tuishots.State{Name: "catalogs-loading", View: func(width, height int) string {
			m := newPicker(nil, pickerProfiles, "gpt-5", "work", "high", NamesIDs)
			defer m.Close()
			m.SetSize(width, height)
			return m.View()
		}},
		tuishots.State{Name: "pretty", View: pickerShotWith(NamesPretty)},
		tuishots.State{Name: "pretty-filter", View: pickerShotWith(NamesPretty, text("codex"))},
		tuishots.State{Name: "lowercase", View: pickerShotWith(NamesLowercase)},
		tuishots.State{Name: "switching", View: pickerShot(down, enter, pickerSet(func(m *Picker) { m.switching = true }))},
		tuishots.State{Name: "switch-failed", View: pickerShot(down, enter, pickerSet(func(m *Picker) {
			m.errMsg = chrome.OperationError(errors.New("the daemon could not reach the provider"), "Model settings error: ", "Model settings may have changed. Check them before trying again.")
		}))},
	)
}

func bluePickerShot(status, saved, query string, pending bool, failure string) func(int, int) string {
	return func(width, height int) string {
		m := newPicker(nil, pickerProfiles, "gpt-5-codex", "codex", "high", NamesIDs)
		defer m.Close()
		m.sessionID, m.cyberAccess = "shot-session", saved
		m.SetSize(width, height)
		m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.generation, Profile: "codex", Models: []daemon.Model{
			{ID: "gpt-5-codex", CyberStatus: status, CyberDetail: "Selected account could not be verified; retry when connected.", Efforts: reasoning, Context: 272000},
		}})
		m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.generation, Profile: "work", Models: []daemon.Model{{ID: "gpt-5", CyberStatus: "unsupported", Efforts: reasoning, Context: 400000}}})
		m.search.SetValue(query)
		m.refilter(true)
		m.switching, m.errMsg = pending, failure
		return m.View()
	}
}

func pickerShot(keys ...tea.Msg) func(int, int) string {
	return pickerShotWith(NamesIDs, keys...)
}

func pickerShotWith(names NameStyle, keys ...tea.Msg) func(int, int) string {
	return func(width, height int) string {
		m := newPicker(nil, pickerProfiles, "gpt-5", "work", "high", names)
		defer m.Close()
		m.SetSize(width, height)
		m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.generation, Profile: "work", Models: []daemon.Model{
			{ID: "gpt-4.1", Listed: true, Context: 1_047_576, Output: 32_768, Input: []string{"text", "image"}},
			{ID: "gpt-5", Label: "GPT-5", DefaultEffort: "medium", Listed: true, Efforts: reasoning, Context: 400_000, Output: 128_000, Input: []string{"text", "image"}},
			{ID: "o4-mini", Listed: true, Efforts: []string{"low", "medium"}, Context: 200_000, CompactAt: 150_000, Output: 100_000, Input: []string{"text"}},
			{ID: "mystery-1", Listed: true},
		}})
		m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.generation, Profile: "codex", Models: []daemon.Model{
			{ID: "gpt-5-codex", Label: "GPT-5 Codex", Listed: true, Efforts: []string{"minimal", "low", "medium", "high"}, Context: 272_000, MaxContext: 872_000},
		}})
		for _, k := range keys {
			if set, ok := k.(pickerSet); ok {
				set(&m)
				continue
			}
			if answer, ok := k.(capsAnswer); ok {
				m, _ = m.Update(CapsSavedMsg{Generation: m.generation, ETag: "saved", Err: answer.err})
				continue
			}
			m, _ = m.Update(k)
		}
		return m.View()
	}
}

func (m *Picker) View() string                       { return m.Page().Render(m.width, m.height, chrome.PageChrome()) }
func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
