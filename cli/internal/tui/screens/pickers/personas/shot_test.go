package personas

import (
	"errors"
	"os/exec"
	"testing"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/tuishots"
)

func testEditorCommand(bin string, args ...string) *exec.Cmd {
	return &exec.Cmd{Path: bin, Args: append([]string{bin}, args...)}
}

func personaPageShot(width, height int) PageModel {
	m := NewPage(nil, "/Users/dawn/proj/albedo", false, testEditorCommand)
	m.SetSize(width, height)
	m.Loading, m.loaded = false, true
	m.setItems([]daemon.Persona{
		{ID: "reviewer", Name: "Careful reviewer", Description: "Find risks and edge cases before changing code.", Workspace: m.workspace, Revision: 3},
		{ID: "scribe", Name: "Release scribe", Description: "Small, legible release notes.", Revision: 1},
	})
	return m
}

func personaDraftShot(width, height int) PageModel {
	m := personaPageShot(width, height)
	m.draft = &personaDraft{
		Definition: daemon.PersonaDefinition{ID: "reviewer", Name: "Careful reviewer", Workspace: m.workspace, Revision: 3},
		Readable:   true,
		ETag:       "observed", Path: "/tmp/albedo-persona-example/reviewer.md",
		Text: "---\nname: Careful reviewer\ndescription: Find risks and edge cases\nmodel: null\neffort: null\nincludes:\n  - ../persona-blocks/coding.md\n---\nRead the surrounding code.\n\nExplain tradeoffs and check your work.",
	}
	return m
}

func newPickerShot(width, height int) Picker {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	m := NewForNewSession(conn, "/work/project")
	m.SetSize(width, height)
	return m
}

func readyPickerShot(width, height int) Picker {
	m := newPickerShot(width, height)
	loadPickerShot(&m)
	return m
}

func loadPickerShot(m *Picker) {
	*m, _ = m.Update(personasLoadedMsg{Gen: m.Generation(), ForSession: m.forSession, Personas: []daemon.Persona{
		{ID: "reviewer", Name: "Code reviewer", Description: "Find risks and edge cases", Model: new("openai/gpt-6")},
		{ID: "scribe", Name: "Release scribe", Description: "Concise release notes"},
	}})
}

func sessionPickerShot(width, height int) Picker {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := daemon.Session{ID: "s", Workspace: "/work/project"}
	session.Status.Idle = true
	m := NewForSession(conn, session)
	m.SetSize(width, height)
	return m
}

func startPersonaSwitchShot(width, height int) Picker {
	m := sessionPickerShot(width, height)
	loadPickerShot(&m)
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	var cmd tea.Cmd
	m, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd != nil {
		m, _ = m.Update(cmd())
	}
	return m
}

func init() {
	tuishots.Register("personas-page",
		tuishots.State{Name: "catalog", View: func(w, h int) string { m := personaPageShot(w, h); return m.view() }},
		tuishots.State{Name: "filtered", View: func(w, h int) string {
			m := personaPageShot(w, h)
			m.SetFilter("scribe")
			return m.view()
		}},
		tuishots.State{Name: "no-matches", View: func(w, h int) string {
			m := personaPageShot(w, h)
			m.SetFilter("unicorn")
			return m.view()
		}},
		tuishots.State{Name: "empty", View: func(w, h int) string { m := personaPageShot(w, h); m.setItems(nil); return m.view() }},
		tuishots.State{Name: "loading", View: func(w, h int) string { m := personaPageShot(w, h); m.Loading, m.loaded = true, false; return m.view() }},
		tuishots.State{Name: "load-error", View: func(w, h int) string {
			m := personaPageShot(w, h)
			m.loaded = false
			m.Error = "Could not reach the persona catalog."
			return m.view()
		}},
		tuishots.State{Name: "opening-editor", View: func(w, h int) string { m := personaPageShot(w, h); m.opening = true; return m.view() }},
		tuishots.State{Name: "draft", View: func(w, h int) string { m := personaDraftShot(w, h); return m.view() }},
		tuishots.State{Name: "saving", View: func(w, h int) string { m := personaDraftShot(w, h); m.Saving = true; return m.view() }},
		tuishots.State{Name: "save-error", View: func(w, h int) string {
			m := personaDraftShot(w, h)
			m.Error = "Persona changed since you opened it. Your draft is retained."
			return m.view()
		}},
		tuishots.State{Name: "discard", View: func(w, h int) string {
			m := personaDraftShot(w, h)
			m.confirm.Ask("discard", "", "discard draft", "Discard this unsaved persona draft? The catalog stays unchanged.")
			return m.view()
		}},
		tuishots.State{Name: "saved", View: func(w, h int) string {
			m := personaPageShot(w, h)
			m.Notice = "Saved reviewer · revision 4. Existing sessions keep their pinned version."
			return m.view()
		}},
	)
	tuishots.Register("personas",
		tuishots.State{Name: "new-session-persona-loading", View: func(width, height int) string {
			m := newPickerShot(width, height)
			return m.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "new-session-creating", View: func(width, height int) string {
			m := newPickerShot(width, height)
			m, _ = m.Update(personasLoadedMsg{Gen: m.Generation()})
			return m.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "new-session-checking", View: func(width, height int) string {
			m := newPickerShot(width, height)
			m, _ = m.Update(personasLoadedMsg{Gen: m.Generation()})
			m, _ = m.Update(CreationUncertainMsg{})
			return m.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "session-persona-loading", View: func(width, height int) string {
			m := sessionPickerShot(width, height)
			return m.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "session-persona-applying", View: func(width, height int) string {
			m := startPersonaSwitchShot(width, height)
			return m.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "session-persona-error", View: func(width, height int) string {
			m := startPersonaSwitchShot(width, height)
			m, _ = m.Update(sessionPersonaUpdatedMsg{Gen: m.Generation(), SessionID: m.session.ID, Err: errors.New("session configuration changed")})
			return m.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "session-persona-defaults", View: func(width, height int) string {
			m := sessionPickerShot(width, height)
			loadPickerShot(&m)
			m, _ = m.Update(tea.KeyPressMsg{Code: 'o', Mod: tea.ModCtrl})
			return m.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "new-session-persona-list", View: func(width, height int) string {
			m := readyPickerShot(width, height)
			return m.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "new-session-persona-filter", View: func(width, height int) string {
			m := readyPickerShot(width, height)
			for _, msg := range tuishots.TypedKeys("review") {
				m, _ = m.Update(msg)
			}
			return m.ViewWithFooter(chrome.FooterLine)
		}},
	)
}

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
