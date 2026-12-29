package sessions

import (
	"slices"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient/widgets"

	tea "charm.land/bubbletea/v2"
)

func shownIDs(m *Viewer) []string {
	ids := make([]string, len(m.order))
	for i, s := range m.order {
		ids[i] = s.ID
	}
	return ids
}

// Rows from every machine sort together by activity, a session both daemons
// know keeps this daemon's row, and copies stay apart from what can be opened.
func TestMachinesMergeIntoOneList(t *testing.T) {
	now := time.Date(2026, 9, 23, 12, 0, 0, 0, time.Local)
	at := func(minutes int) *int64 { return new(now.Add(-time.Duration(minutes) * time.Minute).Unix()) }
	m := viewerAt(now)
	m.SetSessions([]daemon.Session{{ID: "a", LastAssistantAt: at(1)}, {ID: "moved", LastAssistantAt: at(3)}}, nil)
	m.SetMachines([]Machine{
		{ID: "desk", Name: "desk", Online: true, Sessions: []daemon.Session{{ID: "b", LastAssistantAt: at(2)}, {ID: "moved", LastAssistantAt: at(0)}}},
		{ID: "fern", Name: "fern", Saved: []protocol.MeshReplica{{Session: "c", Owner: "fern", SyncedAt: *at(0)}}},
	})
	m.Init()
	if got := shownIDs(&m); !slices.Equal(got, []string{"a", "b", "moved", "c"}) {
		t.Fatalf("listed %v", got)
	}
	if _, elsewhere := m.PlaceOf("moved"); elsewhere {
		t.Fatal("the moved session lost the row that says where it went")
	}
	if _, ok := m.NewOn("new@fern"); !ok || slices.ContainsFunc(m.Items, func(item widgets.PickerItem) bool { return item.ID == "new@fern" }) {
		t.Fatal("a machine that is off must not offer a new session")
	}
	m.SetSessions([]daemon.Session{{ID: "a", LastAssistantAt: at(1)}}, nil)
	if _, elsewhere := m.PlaceOf("b"); !elsewhere {
		t.Fatal("a refresh of this daemon's list dropped the other machines")
	}
}

// Changes go to the daemon that owns the row, so they are not offered on
// another machine's session, and a copy opens only for reading.
func TestAnotherMachinesRowsAreNotChangedHere(t *testing.T) {
	m := sessionsModel(120, 30, paired)
	for _, id := range []string{"desk1", "fern1"} {
		for _, key := range []rune{'a', 's', 'r'} {
			m.focus(id)
			next, cmd := m.Update(tea.KeyPressMsg{Code: key, Mod: tea.ModCtrl})
			if m = next; cmd != nil && cmd() != nil || m.Saving || m.rename.Active() || m.status == "" {
				t.Fatalf("ctrl+%c on %s was not refused", key, id)
			}
		}
	}
	m.focus("fern1")
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if m.reading != "fern1" {
		t.Fatal("enter did not open the saved copy")
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	if item, _ := m.Highlighted(); m.reading != "" || item.ID != "fern1" {
		t.Fatal("escape must return to the row")
	}
	// The owner answers again while its copy is open.
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	m.SetMachines([]Machine{{ID: "fern", Name: "fern", Online: true, Sessions: []daemon.Session{{ID: "fern1"}}}})
	if m.reading != "" {
		t.Fatal("the copy stayed open over the live session")
	}
}
