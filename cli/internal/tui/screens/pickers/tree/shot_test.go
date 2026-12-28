package tree

import (
	"errors"
	"testing"

	"albedo/cli/internal/terminalclient/chrome"

	"albedo/cli/internal/daemon/protocol"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// shotTyped is the key presses that type text into a filter.
func treeModel(width, height int) Model {
	m := New(nil, "s")
	m.SetSize(width, height)
	m, _ = m.Update(treeLoadedMsg{Gen: m.Generation, Items: []protocol.Checkpoint{
		{CheckpointID: "a", TurnType: "user", Preview: protocol.Preview{Text: "add a retry to the webhook sender"}},
		{CheckpointID: "b", TurnType: "assistant", Preview: protocol.Preview{Text: "I'll look at the sender first, then the queue it drains into."}},
		{CheckpointID: "c", TurnType: "user", Preview: protocol.Preview{Text: "also the tests"}},
		{CheckpointID: "d", TurnType: "assistant", Preview: protocol.Preview{Text: "done: retry with backoff, three attempts, tests pass"}},
		{CheckpointID: "e", TurnType: "user", Preview: protocol.Preview{Text: "ship it"}},
	}})
	return m
}

func treeShot(keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := treeModel(width, height)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

func init() {
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	branch := tea.KeyPressMsg{Code: 'g', Mod: tea.ModCtrl}
	tuishots.Register("tree",
		tuishots.State{Name: "list", View: treeShot(down)},
		tuishots.State{Name: "filtering", View: treeShot(tuishots.Typed("retry")...)},
		tuishots.State{Name: "no-match", View: treeShot(tuishots.Typed("zzz")...)},
		tuishots.State{Name: "confirm-rewind", View: treeShot(enter)},
		tuishots.State{Name: "confirm-summary", View: treeShot(tea.KeyPressMsg{Code: 's', Mod: tea.ModCtrl})},
		tuishots.State{Name: "confirm-branch", View: treeShot(branch)},
		tuishots.State{Name: "branching", View: treeShot(branch, enter)},
		tuishots.State{Name: "branch-failed", View: func(width, height int) string {
			m := treeModel(width, height)
			m, _ = m.Update(branch)
			m, _ = m.Update(enter)
			m, _ = m.Update(treeForkedMsg{Gen: m.Generation, Err: errors.New("the daemon refused the branch")})
			return m.View()
		}},
		tuishots.State{Name: "loading", View: func(width, height int) string {
			m := New(nil, "s")
			m.SetSize(width, height)
			return m.View()
		}},
		tuishots.State{Name: "empty", View: func(width, height int) string {
			m := New(nil, "s")
			m.SetSize(width, height)
			m, _ = m.Update(treeLoadedMsg{Gen: m.Generation})
			return m.View()
		}},
		tuishots.State{Name: "load-failed", View: func(width, height int) string {
			m := New(nil, "s")
			m.SetSize(width, height)
			m, _ = m.Update(treeLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
	)
}

func (m *Model) View() string                        { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }
func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
