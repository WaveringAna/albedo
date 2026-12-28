package page

import (
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"
)

// A slash shortcut runs its page's action, so an action the page asks to
// confirm, such as removal, waits for the answer: Escape drops it without an
// effect, and Enter runs it. Other actions run at once.
func TestPageShortcutConfirmsWhatThePageConfirms(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		doc := pagesDoc()
		action := rapid.SampledFrom(doc.Actions).Draw(t, "action")
		accept := rapid.Bool().Draw(t, "accept")
		m := pagesModel(100, 30, doc)
		m.Busy = true
		row := doc.Rows[rapid.IntRange(0, len(doc.Rows)-1).Draw(t, "row")]
		prepared := &daemon.PreparedPageAction{Page: pagesDoc(), Request: daemon.PageActionRequest{Action: action, Row: &row}}
		m, cmd := m.Update(pageShortcutPreparedMsg{Prepared: prepared, Gen: m.Generation})
		if action.Confirmation == nil {
			if cmd == nil || !m.Busy {
				t.Fatalf("%s did not run at once", action.ID)
			}
			return
		}
		if cmd != nil || m.CurrentAction == nil || m.CurrentAction.ID != action.ID || m.Busy {
			t.Fatalf("%s ran before it was confirmed", action.ID)
		}
		if !accept {
			m, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
			if cmd != nil || m.CurrentAction != nil || m.Busy {
				t.Fatalf("Escape kept or ran %s", action.ID)
			}
			return
		}
		m, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
		if cmd == nil || !m.Busy {
			t.Fatalf("Enter did not run the confirmed %s", action.ID)
		}
	})
}
