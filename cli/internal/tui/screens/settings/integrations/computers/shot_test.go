// Gallery states and behavior of the computers screen.
package computers

import (
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

var (
	clock  = time.Unix(1_800_000_000, 0)
	studio = protocol.MeshPeer{ID: strings.Repeat("a1", 32), Name: "studio", Online: true}
	attic  = protocol.MeshPeer{ID: strings.Repeat("b2", 32), Name: "attic"}
	asking = protocol.MeshJoin{ID: strings.Repeat("c3", 32), Name: "laptop", Code: "f380cf93"}
	self   = &protocol.MeshMachine{ID: strings.Repeat("d4", 32), Name: "desk"}

	enter = tea.KeyPressMsg{Code: tea.KeyEnter}
	down  = tea.KeyPressMsg{Code: tea.KeyDown}
	esc   = tea.KeyPressMsg{Code: tea.KeyEscape}
)

func ctrl(r rune) tea.Msg { return tea.KeyPressMsg{Code: r, Mod: tea.ModCtrl} }

func membership(pending []protocol.MeshJoin, peers ...protocol.MeshPeer) protocol.MeshMembership {
	return protocol.MeshMembership{Enabled: true, Self: self, Peers: peers, Pending: pending}
}

func opened(width, height int) Model {
	m := New(nil, func(time.Duration, func(time.Time) tea.Msg) tea.Cmd { return nil })
	m.now = func() time.Time { return clock }
	m.SetSize(width, height)
	return m
}

func (m *Model) read(found protocol.MeshMembership) {
	*m, _ = m.Update(loadedMsg{found: found, gen: m.Generation})
}

func (m *Model) press(keys ...tea.Msg) {
	for _, key := range keys {
		*m, _ = m.Update(key)
	}
}

func (m *Model) answer(msg savedMsg) {
	msg.gen = m.Generation
	*m, _ = m.Update(msg)
}

func ticket() *protocol.MeshInvitation {
	return &protocol.MeshInvitation{Ticket: "albedo1" + strings.Repeat("eyJwZWVyIjp7", 24), ExpiresAt: clock.Add(4*time.Minute + 5*time.Second).Unix()}
}

func (m *Model) View() string { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }

func shot(setup func(*Model)) func(width, height int) string {
	return func(width, height int) string {
		m := opened(width, height)
		setup(&m)
		return m.View()
	}
}

func init() {
	linked := membership(nil, studio, attic)
	tuishots.Register("computers",
		tuishots.State{Name: "loading", View: shot(func(*Model) {})},
		tuishots.State{Name: "load-failed", View: shot(func(m *Model) {
			m.press(loadedMsg{err: errors.New("daemon connection unavailable"), gen: m.Generation})
		})},
		tuishots.State{Name: "elsewhere", View: shot(func(m *Model) {
			m.press(loadedMsg{err: &daemon.APIError{StatusCode: http.StatusForbidden}, gen: m.Generation})
		})},
		tuishots.State{Name: "first", View: shot(func(m *Model) { m.read(protocol.MeshMembership{}) })},
		tuishots.State{Name: "name", View: shot(func(m *Model) { m.read(protocol.MeshMembership{}); m.press(enter) })},
		tuishots.State{Name: "join", View: shot(func(m *Model) { m.read(protocol.MeshMembership{}); m.press(down, enter) })},
		tuishots.State{Name: "ticket", View: shot(func(m *Model) { m.read(linked); m.press(enter); m.answer(savedMsg{ticket: ticket()}) })},
		tuishots.State{Name: "waiting", View: shot(func(m *Model) {
			m.read(membership(nil))
			m.press(down)
			m.answer(savedMsg{joined: &asking})
			m.read(membership(nil))
		})},
		tuishots.State{Name: "asking", View: shot(func(m *Model) { m.read(membership([]protocol.MeshJoin{asking}, studio)) })},
		tuishots.State{Name: "linked", View: shot(func(m *Model) { m.read(membership(nil, attic)); m.read(linked) })},
		tuishots.State{Name: "remove", View: shot(func(m *Model) { m.read(linked); m.press(down, down, ctrl('d')) })},
		tuishots.State{Name: "refused", View: shot(func(m *Model) {
			m.read(linked)
			m.answer(savedMsg{err: errors.New("laptop was removed; it needs a new Albedo home to link again")})
		})},
	)
}

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }

// The other computer uses the ticket and asks in the background, so its request
// takes the ticket's place without a key, ready to be linked.
func TestARequestTakesTheTicketsPlace(t *testing.T) {
	m := opened(100, 30)
	m.read(membership(nil))
	m.press(enter)
	m.answer(savedMsg{ticket: ticket()})
	if !m.showing {
		t.Fatal("the new ticket is not shown")
	}
	m.read(membership([]protocol.MeshJoin{asking}))
	if row, _ := m.HighlightedListRow(); m.showing || row.Key != asking.ID {
		t.Fatalf("showing %v with %q highlighted", m.showing, row.Key)
	}
}

func TestAJoinEndsWhenTheOtherComputerAcceptsOrDoesNot(t *testing.T) {
	for _, accepted := range []bool{true, false} {
		m := opened(100, 30)
		m.read(membership(nil))
		m.answer(savedMsg{joined: &asking})
		if accepted {
			m.read(membership(nil, protocol.MeshPeer{ID: asking.ID, Name: asking.Name, Online: true}))
		} else {
			m.now = func() time.Time { return clock.Add(waits) }
			m.read(membership(nil))
		}
		if m.joining != nil || (m.Notice == "laptop is linked.") != accepted || (m.Error == "") != accepted {
			t.Fatalf("accepted %v: joining %v, notice %q, error %q", accepted, m.joining, m.Notice, m.Error)
		}
	}
}

// Reads go on in the background, and must not clear why an action failed.
func TestARefusalOutlivesTheNextRead(t *testing.T) {
	m := opened(100, 30)
	m.read(membership(nil))
	m.press(down, enter)
	m.press(tea.PasteMsg{Content: "albedo1ticket"}, enter)
	if !m.Saving {
		t.Fatal("the pasted ticket was not sent")
	}
	m.answer(savedMsg{err: errors.New("that ticket was used, replaced or expired")})
	m.read(membership(nil))
	if m.Error == "" || m.form == nil {
		t.Fatalf("error %q, form open %v", m.Error, m.form != nil)
	}
	m.press(esc)
	if m.Error != "" {
		t.Fatalf("closing the form left %q", m.Error)
	}
}

func TestOnlyTheFirstLinkNamesThisComputer(t *testing.T) {
	m := opened(100, 30)
	m.read(protocol.MeshMembership{})
	m.press(enter)
	if m.form == nil || m.Saving {
		t.Fatal("the first ticket was made without offering a name")
	}
	m.press(esc)
	m.read(membership(nil))
	m.press(enter)
	if m.form != nil || !m.Saving {
		t.Fatal("a computer that has a name was asked for one")
	}
}
