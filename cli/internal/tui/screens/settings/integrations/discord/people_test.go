package discord

import (
	"testing"

	tea "charm.land/bubbletea/v2"
)

// A person's switches change from their row: ctrl+t flips instructions and
// space flips DMs, each shown at once and saved; the last switch on stays on,
// because taking both away is removing them.
func TestPersonSwitchesToggleFromTheirRow(t *testing.T) {
	m := discordOpenModel(120, 30)
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	m, cmd := m.Update(tea.KeyPressMsg{Code: 't', Mod: tea.ModCtrl})
	if niri := m.DMs.Allowed[0]; !niri.Dm || !niri.Instructions || cmd == nil || !m.Saving {
		t.Fatalf("ctrl+t: %+v saving=%v cmd=%v", niri, m.Saving, cmd != nil)
	}
	if galleryDMs.Allowed[0].Instructions {
		t.Fatal("the toggle changed the loaded list in place")
	}

	m = discordOpenModel(120, 30)
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	m, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeySpace, Text: " "})
	if niri := m.DMs.Allowed[0]; !niri.Dm || cmd != nil || m.Error == "" || m.Saving {
		t.Fatalf("space on the last switch: %+v error=%q saving=%v", niri, m.Error, m.Saving)
	}
}
