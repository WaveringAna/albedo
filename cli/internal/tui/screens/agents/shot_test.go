package agents

import (
	"errors"
	"testing"
	"time"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// agentsShotModel is agentsFixture's tree without a *testing.T, for the gallery.
func agentsShotModel(width, height int) Model {
	m := New(nil, "lead")
	m.graph = true
	m.Gen = 1
	m.streamReady = true
	m.SetSize(width, height)
	lead, coder := "lead", "coder"
	m, _ = m.Update(agentsSnapshotMsg{Gen: 1, Root: "lead", Nodes: []daemon.AgentNode{
		{Session: daemon.Session{ID: "lead", Title: "lead", Model: "gpt-6-luna"}, Name: "lead", Running: true},
		{Session: daemon.Session{ID: "scout", Model: "gpt-6-luna"}, Parent: &lead, Name: "scout", Depth: 1},
		{Session: daemon.Session{ID: "coder", Model: "gpt-6-luna"}, Parent: &lead, Name: "coder", Depth: 1, Running: true},
		{Session: daemon.Session{ID: "tests", Model: "gpt-6-luna"}, Parent: &coder, Name: "tests", Depth: 2},
	}})
	return m
}

// agentsFamilyShot is a family with working, idle and closed agents: four
// closed leaves under lead and two under coder fold, then keys are pressed.
func agentsFamilyShot(selected string, keys ...tea.KeyPressMsg) func(width, height int) string {
	return agentsFamily(true, selected, keys...)
}

// agentsListShot is the same family as the list draws it, with two sessions of
// their own the lead started.
func agentsListShot(selected string, keys ...tea.KeyPressMsg) func(width, height int) string {
	return agentsFamily(false, selected, keys...)
}

func agentsFamily(graph bool, selected string, keys ...tea.KeyPressMsg) func(width, height int) string {
	return func(width, height int) string {
		m := New(nil, "lead")
		m.graph = graph
		m.Gen = 1
		m.streamReady = true
		m.SetSize(width, height)
		at := func(minute int) *int64 {
			ms := int64(1_792_000_000_000 + minute*60_000)
			return &ms
		}
		node := func(id, parent string, minute int, running, closed bool) daemon.AgentNode {
			n := daemon.AgentNode{Session: daemon.Session{ID: id, Model: "gpt-5.6-luna", CreatedAt: at(minute), ActivityAt: at(minute + 5)}, Name: id, Depth: 1, Running: running, Closed: closed}
			switch parent {
			case "":
				n.Depth = 0
			case "coder":
				n.Depth = 2
			}
			if parent != "" {
				n.Parent = &parent
			}
			return n
		}
		m, _ = m.Update(agentsSnapshotMsg{Gen: 1, Root: "lead", Nodes: []daemon.AgentNode{
			node("lead", "", 0, true, false),
			node("scout", "lead", 1, false, false),
			node("coder", "lead", 2, true, false),
			node("review", "lead", 3, false, false),
			node("audit", "lead", 4, false, true),
			node("bench", "lead", 5, false, true),
			node("docs", "lead", 6, false, true),
			node("lint", "lead", 7, false, true),
			node("tests", "coder", 8, true, false),
			node("fixture", "coder", 9, false, true),
			node("probe", "coder", 10, false, true),
		}})
		if !graph {
			m, _ = m.Update(agentsStartedMsg{Gen: 1, Sessions: []daemon.StartedSession{
				{Doing: "nix flake check", ID: "macos", Title: "fix the macos build", Model: "anthropic/claude-opus-5", CreatedAt: at(11), ActivityAt: at(20), Status: daemon.AgentStatus{Running: true}},
				{ID: "trace", Title: "rebuild the trace export", Model: "gpt-6-luna", CreatedAt: at(12), ActivityAt: at(18), Status: daemon.AgentStatus{BlockingReason: "waiting for a sign-in"}},
			}})
		}
		m.selected = selected
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// findKeys opens the find and types text.
func findKeys(text string) []tea.KeyPressMsg {
	keys := []tea.KeyPressMsg{{Code: 'f', Mod: tea.ModCtrl}}
	for _, r := range text {
		keys = append(keys, tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	return keys
}

// agentsDeleteShot opens the delete question on an agent, then presses keys.
func agentsDeleteShot(id string, keys ...tea.KeyPressMsg) func(width, height int) string {
	return func(width, height int) string {
		m := agentsShotModel(width, height)
		m.selected = id
		_ = m.key(tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl})
		for _, key := range keys {
			_ = m.key(key)
		}
		return m.View()
	}
}

// agentsShot draws the tree after setup.
func agentsShot(setup func(*Model)) func(width, height int) string {
	return func(width, height int) string {
		m := agentsShotModel(width, height)
		setup(&m)
		return m.View()
	}
}

// agentsBare is the view before its first snapshot, after msgs.
func agentsBare(msgs ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := New(nil, "lead")
		m.Gen = 1
		m.streamReady = true
		m.SetSize(width, height)
		for _, msg := range msgs {
			m, _ = m.Update(msg)
		}
		return m.View()
	}
}

func init() {
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	tuishots.Register("agents",
		tuishots.State{Name: "list", View: agentsListShot("macos")},
		tuishots.State{Name: "list-closed", View: agentsListShot(agentsFoldPrefix+"lead", enter)},
		tuishots.State{Name: "list-find", View: agentsListShot("macos", findKeys("bench")...)},
		tuishots.State{Name: "graph", View: agentsShot(func(m *Model) { m.selected = "coder" })},
		tuishots.State{Name: "graph-activity", View: agentsShot(func(m *Model) {
			m.selected = "coder"
			m.apply(daemon.AgentEvent{Type: "mail", From: "lead", To: "coder", Kind: "message", Bytes: 3000})
			m.apply(daemon.AgentEvent{Type: "mail", From: "coder", To: "lead", Kind: "message", Bytes: 420})
			for id, written := range map[string]int{"lead": 48_000, "coder": 12_345, "tests": 880} {
				m.nodes[id].outputBytes = written
			}
			m.nodes["coder"].usage = &daemon.Usage{PromptTokens: new(int64(48_200)), CompletionTokens: new(int64(1_200))}
			// Let the packets leave and one arrive, so their weights show.
			m.last = time.Unix(1_700_000_000, 0)
			for range 3 {
				m.step(m.last.Add(150 * time.Millisecond))
			}
		})},
		tuishots.State{Name: "family-folded", View: agentsFamilyShot("coder")},
		tuishots.State{Name: "fold-selected", View: agentsFamilyShot(agentsFoldPrefix + "lead")},
		tuishots.State{Name: "fold-expanded", View: agentsFamilyShot(agentsFoldPrefix+"lead", tea.KeyPressMsg{Code: tea.KeyRight})},
		tuishots.State{Name: "find-folded", View: agentsFamilyShot("coder", findKeys("bench")...)},
		tuishots.State{Name: "find-none", View: agentsFamilyShot("coder", findKeys("zzz")...)},
		tuishots.State{Name: "root-selected", View: agentsShot(func(m *Model) { m.selected = "lead" })},
		tuishots.State{Name: "no-agents", View: agentsBare(agentsSnapshotMsg{Gen: 1, Root: "lead", Nodes: []daemon.AgentNode{
			{Session: daemon.Session{ID: "lead", Title: "lead", Model: "gpt-6-luna"}, Name: "lead"},
		}})},
		tuishots.State{Name: "loading", View: agentsBare()},
		tuishots.State{Name: "load-failed", View: agentsBare(agentsSnapshotMsg{Gen: 1, Err: errors.New("daemon connection unavailable")})},
		tuishots.State{Name: "delete-confirm", View: agentsDeleteShot("coder")},
		tuishots.State{Name: "delete-leaf-confirm", View: agentsDeleteShot("scout")},
		tuishots.State{Name: "delete-kept", View: agentsDeleteShot("coder", tea.KeyPressMsg{Code: tea.KeyEscape})},
		tuishots.State{Name: "deleting", View: agentsDeleteShot("coder", enter)},
		tuishots.State{Name: "delete-failed", View: func(width, height int) string {
			m := agentsShotModel(width, height)
			m.selected = "coder"
			_ = m.key(tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl})
			_ = m.key(enter)
			m, _ = m.Update(OperationResultMsg{Gen: m.viewGen, Action: "delete coder", Err: errors.New("coder changed since the view loaded it")})
			return m.View()
		}},
	)
}

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
