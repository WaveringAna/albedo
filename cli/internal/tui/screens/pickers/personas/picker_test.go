// The persona picker over the catalogue it asked for: replies and choices
// from a picker opened earlier must not reach the one on screen, and an
// unavailable or absent catalogue must not strand the person.
package personas

import (
	"net/http"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"
)

func personaCatalogFixture() []daemon.Persona {
	return []daemon.Persona{{ID: "reviewer", Name: "Careful Reviewer", Revision: 1}, {ID: "scribe", Name: "Scribe", Revision: 1}}
}

func TestPersonaPickerTakesOnlyItsCurrentCatalogAndChoice(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := newPickerShot(100, 30)
		gens := []int{m.Generation()}
		reopenings := rapid.IntRange(1, 3).Draw(t, "reopenings")
		for range reopenings {
			// A choice the previous picker queued arrives while the new one loads.
			var cmd tea.Cmd
			m, cmd = m.Update(pickerSelectedMsg{ID: "reviewer", Gen: gens[len(gens)-1]})
			if cmd != nil {
				t.Fatal("a choice reached a picker still loading")
			}
			m, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
			if cmd == nil {
				t.Fatal("escape while loading did not cancel")
			}
			if _, ok := cmd().(CancelMsg); !ok {
				t.Fatal("escape did not emit CancelMsg")
			}
			m = newPickerShot(100, 30)
			gens = append(gens, m.Generation())
		}
		current := gens[len(gens)-1]
		stale := gens[:len(gens)-1]
		for _, gen := range stale {
			if rapid.Bool().Draw(t, "stale catalogue arrives") {
				m, _ = m.Update(personasLoadedMsg{Gen: gen, Personas: personaCatalogFixture()})
			}
		}
		if !m.loading {
			t.Fatalf("an old catalogue settled the current picker: loading %v", m.loading)
		}
		m, _ = m.Update(personasLoadedMsg{Gen: current, Personas: personaCatalogFixture()})
		if m.loading {
			t.Fatal("the current catalogue did not load")
		}
		old := rapid.SampledFrom(stale).Draw(t, "old choice")
		var cmd tea.Cmd
		m, cmd = m.Update(pickerSelectedMsg{ID: "reviewer", Gen: old})
		if cmd != nil || m.closed {
			t.Fatal("a choice from an earlier picker started a session")
		}
		m, cmd = m.Update(pickerSelectedMsg{ID: "reviewer", Gen: current})
		if cmd == nil || !m.Creating() {
			t.Fatal("the current choice did not start a session")
		}
		msg, ok := cmd().(NewSessionMsg)
		if !ok || msg.PersonaID != "reviewer" || msg.Gen != current {
			t.Fatalf("unexpected choice result %#v", msg)
		}
	})
}

// A catalogue that cannot be read leaves the picker for the screen it came
// from, so a session list or chat stays usable.
func TestPersonaCatalogFailureLeavesThePicker(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		forSession := rapid.Bool().Draw(t, "for session")
		var m Picker
		if forSession {
			m = sessionPickerShot(100, 30)
		} else {
			m = newPickerShot(100, 30)
		}
		var cmd tea.Cmd
		m, cmd = m.Update(personasLoadedMsg{Gen: m.Generation(), ForSession: forSession, Err: &daemon.APIError{StatusCode: http.StatusServiceUnavailable}})
		if m.loading || !m.closed || cmd == nil {
			t.Fatalf("failed catalogue left picker active: loading=%v closed=%v cmd=%v", m.loading, m.closed, cmd != nil)
		}
		failed, ok := cmd().(LoadFailedMsg)
		if !ok || failed.ForSession != forSession || failed.Gen != m.Generation() || failed.Err == nil {
			t.Fatalf("unexpected failure message %#v", failed)
		}
	})
}

// A daemon without the personas extension answers 404: that is an empty
// catalogue, so New creates an ordinary session. Any other refusal is an
// error the picker reports.
func TestPersonaCatalogAbsenceIsEmptyAndOtherRefusalsAreErrors(t *testing.T) {
	for _, tc := range []struct {
		status int
		failed bool
	}{{http.StatusNotFound, false}, {http.StatusServiceUnavailable, true}} {
		conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
			testwire.WriteProblem(w, tc.status, "catalog_unavailable", "persona catalogue unavailable")
		})
		msg, ok := listPersonasCmd(conn, "/work", 7, false)().(personasLoadedMsg)
		if !ok || (msg.Err != nil) != tc.failed || len(msg.Personas) != 0 || msg.Gen != 7 {
			t.Fatalf("status %d answered %+v", tc.status, msg)
		}
	}
	m := newPickerShot(100, 30)
	var cmd tea.Cmd
	m, cmd = m.Update(personasLoadedMsg{Gen: m.Generation()})
	if m.loading || !m.Creating() || cmd == nil {
		t.Fatalf("an empty catalogue did not start a session: loading=%v creating=%v", m.loading, m.creating)
	}
	create, ok := cmd().(NewSessionMsg)
	if !ok || create.PersonaID != "" || create.Workspace != "/work/project" {
		t.Fatalf("empty catalogue emitted %#v", create)
	}
}

// Typing filters the session picker; only ctrl+o turns persona defaults on
// and off.
func TestPersonaPickerDefaultsToggleIsOnlyCtrlO(t *testing.T) {
	m := sessionPickerShot(100, 30)
	loadPickerShot(&m)
	m, _ = m.Update(tea.KeyPressMsg{Code: 'd', Text: "d"})
	if m.defaults || m.search.Value() != "d" {
		t.Fatalf("d set defaults %v and filter %q", m.defaults, m.search.Value())
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: 'o', Mod: tea.ModCtrl})
	if !m.defaults {
		t.Fatal("ctrl+o did not turn defaults on")
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: 'o', Mod: tea.ModCtrl})
	if m.defaults {
		t.Fatal("ctrl+o did not turn defaults off")
	}
}

func TestPersonaPickerUsesClientFooter(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		width := rapid.IntRange(20, 160).Draw(t, "width")
		m := Picker{
			width:      width,
			height:     10,
			search:     newSearchInput(width),
			loading:    rapid.Bool().Draw(t, "loading"),
			forSession: rapid.Bool().Draw(t, "session"),
			defaults:   rapid.Bool().Draw(t, "defaults"),
			changing:   rapid.Bool().Draw(t, "changing"),
		}
		calls := 0
		frame := m.ViewWithFooter(func(w int, hints []chrome.Hint, _ string, _ bool) string {
			calls++
			if w != width {
				t.Fatalf("footer width %d, want %d", w, width)
			}
			keys := make(map[string]bool)
			for _, hint := range hints {
				keys[hint.Key] = true
			}
			if keys["ctrl+c"] != m.changing || keys["esc"] == m.changing {
				t.Fatal("incorrect pending/cancel shortcuts")
			}
			if want := m.forSession && !m.changing && !m.loading; keys["ctrl+o"] != want {
				t.Fatal("defaults toggle missing or exposed while pending")
			}
			return "client-rendered-footer"
		})
		if calls != 1 || !strings.HasSuffix(frame, "client-rendered-footer") {
			t.Fatalf("rendered footer %d times in %q", calls, frame)
		}
		if m.forSession && !m.loading && !m.changing {
			defaults := "off"
			if m.defaults {
				defaults = "on"
			}
			if !strings.Contains(m.ViewWithFooter(chrome.FooterLine), "defaults: "+defaults) {
				t.Fatal("compact footer hid the defaults selection")
			}
		}
	})
}

func TestPersonaPickerShortcuts(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		width := rapid.IntRange(40, 160).Draw(t, "width")
		m := newPickerShot(width, 24)
		m.loading = rapid.Bool().Draw(t, "loading")
		m.forSession = rapid.Bool().Draw(t, "session")
		m.changing = rapid.Bool().Draw(t, "changing")
		var collected []chrome.Hint
		m.Keys(width, func(_ int, hints []chrome.Hint, _ string, _ bool) string {
			collected = hints
			return ""
		})
		menu := chrome.NewShortcutMenu(collected, 0, 0, width, 24)
		frame := menu.Render(m.ViewWithFooter(chrome.FooterLine), width, 24)
		want := "cancel"
		if m.changing {
			want = "quit"
		}
		if !strings.Contains(frame, want) {
			t.Fatalf("persona %s action missing from shortcuts", want)
		}
		if m.forSession && !m.loading && !m.changing && !strings.Contains(frame, "ctrl+o") {
			t.Fatal("persona defaults action missing from shortcuts")
		}
	})
}
