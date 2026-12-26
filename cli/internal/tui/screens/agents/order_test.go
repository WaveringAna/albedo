package agents

// The agents canvas orders and folds an agent's siblings in the client alone:
// a daemon run cannot see which dot comes first, that a closed batch folds,
// or that the order holds still while the selection moves. The list's groups are
// the web client's too (web/scripts/tests/transcript/overview.test.mjs).

import (
	"slices"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

type orderAgent struct {
	id, parent        string
	created, activity int64 // minutes
	closed, working   bool
}

func orderNodes(agents ...orderAgent) []daemon.AgentNode {
	at := func(minute int64) *int64 {
		ms := time.Date(2026, 10, 14, 12, 0, 0, 0, time.UTC).Add(time.Duration(minute) * time.Minute).UnixMilli()
		return &ms
	}
	nodes := []daemon.AgentNode{{Session: daemon.Session{ID: "root", CreatedAt: at(0), ActivityAt: at(0)}, Name: "root"}}
	for _, a := range agents {
		parent := a.parent
		activity := a.activity
		if activity == 0 {
			activity = a.created
		}
		nodes = append(nodes, daemon.AgentNode{Session: daemon.Session{ID: a.id, CreatedAt: at(a.created), ActivityAt: at(activity)}, Parent: &parent, Name: a.id, Depth: 1, Running: a.working, Closed: a.closed})
	}
	return nodes
}

var orderFamily = []orderAgent{
	{id: "old-idle", parent: "root", created: 1, activity: 5},
	{id: "recent-idle", parent: "root", created: 2, activity: 40},
	{id: "closed", parent: "root", created: 3, activity: 50, closed: true},
	{id: "working", parent: "root", created: 4, activity: 10, working: true},
	{id: "twin-b", parent: "root", created: 6, activity: 20},
	{id: "twin-a", parent: "root", created: 6, activity: 20},
}

// orderActivity is the activity event of a session that started or stopped working.
func orderActivity(id string, running bool) daemon.AgentEvent {
	status := daemon.AgentStatus{Running: running}
	return daemon.AgentEvent{
		Type: daemon.AgentActivity, Session: id, Running: running, Status: &status,
		Cursor:   &daemon.Cursor{Generation: "order", Sequence: 1},
		Activity: &daemon.Activity{},
	}
}

// orderWorkingOldIdle is orderFamily after old-idle started working.
var orderWorkingOldIdle = func() []orderAgent {
	agents := slices.Clone(orderFamily)
	agents[0].working, agents[0].activity = true, 35
	return agents
}()

func orderModel(t *testing.T, agents ...orderAgent) Model {
	t.Helper()
	m := New(nil, "root")
	m.graph = true
	m.Gen = 1
	m.streamReady = true
	m.SetSize(200, 60)
	m, _ = m.Update(agentsSnapshotMsg{Gen: 1, Root: "root", Nodes: orderNodes(agents...)})
	return m
}

// shownUnderRoot is the order of the dots under "root", its fold by the fold's
// id and without the agents in it.
func shownUnderRoot(m Model) []string {
	const parent = "root"
	fold := m.folds[agentsFoldPrefix+parent]
	var out []string
	for _, id := range m.order {
		n, f := m.nodes[id], m.folds[id]
		switch {
		case f != nil && f.parent == parent:
			out = append(out, id)
		case n != nil && n.parent == parent && (fold == nil || !slices.Contains(fold.members, id)):
			out = append(out, id)
		}
	}
	return out
}

func TestAgentOrderWorkingThenLatestThenClosed(t *testing.T) {
	m := orderModel(t, orderFamily...)
	want := []string{"working", "recent-idle", "twin-a", "twin-b", "old-idle", "closed"}
	if got := shownUnderRoot(m); !slices.Equal(got, want) {
		t.Fatalf("order = %v, want %v", got, want)
	}
}

func TestAgentOrderBranchComesUpWithItsWorkingAgent(t *testing.T) {
	m := orderModel(t, append(slices.Clone(orderFamily), orderAgent{id: "deep", parent: "old-idle", created: 7, activity: 30, working: true})...)
	if got := shownUnderRoot(m); got[0] != "old-idle" {
		t.Fatalf("order = %v, want old-idle first", got)
	}
}

func TestAgentOrderHoldsWhileTheSelectionMoves(t *testing.T) {
	m := orderModel(t, orderFamily...)
	before := shownUnderRoot(m)
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
	selected := m.selected
	m, _ = m.Update(agentsEventsMsg{Gen: 1, Events: []daemon.AgentEvent{orderActivity("old-idle", true)}})
	if got := shownUnderRoot(m); !slices.Equal(got, before) {
		t.Fatalf("held order = %v, want %v", got, before)
	}
	if m.selected != selected {
		t.Fatalf("selection moved to %s from %s", m.selected, selected)
	}
	m, _ = m.Update(agentsSnapshotMsg{Gen: 1, Root: "root", Nodes: orderNodes(append(slices.Clone(orderWorkingOldIdle), orderAgent{id: "new", parent: "root", created: 7, activity: 30, working: true})...)})
	if got := shownUnderRoot(m); got[0] != "new" {
		t.Fatalf("a new working agent should lead a held order: %v", got)
	}
	m, _ = m.Update(agentsSettleMsg{Gen: 1, Until: m.holdUntil})
	if got := shownUnderRoot(m); got[0] != "old-idle" && got[1] != "old-idle" {
		t.Fatalf("settled order = %v, want old-idle among the working", got)
	}
	if m.selected != selected {
		t.Fatalf("settling moved the selection to %s from %s", m.selected, selected)
	}
}

func TestAgentOrderFoldsClosedLeaves(t *testing.T) {
	m := orderModel(t, append(slices.Clone(orderFamily),
		orderAgent{id: "done-a", parent: "root", created: 8, activity: 9, closed: true},
		orderAgent{id: "done-b", parent: "root", created: 9, activity: 12, closed: true})...)
	fold := agentsFoldPrefix + "root"
	want := []string{"working", "recent-idle", "twin-a", "twin-b", "old-idle", fold}
	if got := shownUnderRoot(m); !slices.Equal(got, want) {
		t.Fatalf("order = %v, want %v", got, want)
	}
	if f := m.folds[fold]; !slices.Equal(f.members, []string{"closed", "done-b", "done-a"}) {
		t.Fatalf("fold holds %v", f.members)
	}
	if slices.Contains(m.order, "closed") {
		t.Fatal("a folded agent is in the order")
	}
	m.selected = fold
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyRight})
	if !m.folds[fold].open || !slices.Contains(m.order, "done-a") || m.selected != fold {
		t.Fatalf("→ should open the fold and stay on it: open=%v order=%v selected=%s", m.folds[fold].open, m.order, m.selected)
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyLeft})
	if m.folds[fold].open {
		t.Fatal("← should fold it again")
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if !m.folds[fold].open {
		t.Fatal("enter should open it")
	}
}

func TestAgentFindOpensTheFoldOfWhatItFinds(t *testing.T) {
	m := orderModel(t, append(slices.Clone(orderFamily),
		orderAgent{id: "done-a", parent: "root", created: 8, closed: true},
		orderAgent{id: "done-b", parent: "root", created: 9, closed: true})...)
	fold := agentsFoldPrefix + "root"
	m, _ = m.Update(tea.KeyPressMsg{Code: 'f', Mod: tea.ModCtrl})
	for _, r := range "done-b" {
		m, _ = m.Update(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	if m.selected != "done-b" || !m.folds[fold].open {
		t.Fatalf("find selected %s, fold open %v", m.selected, m.folds[fold].open)
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	if m.selected != "root" || m.folds[fold].open {
		t.Fatalf("esc should go back: selected %s, fold open %v", m.selected, m.folds[fold].open)
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: 'f', Mod: tea.ModCtrl})
	for _, r := range "done-a" {
		m, _ = m.Update(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if m.selected != "done-a" || !m.folds[fold].open {
		t.Fatalf("enter should keep the agent found: selected %s, fold open %v", m.selected, m.folds[fold].open)
	}
}

// listed is the list as it is drawn, without its style.
func listed(m Model) string { return ansi.Strip(strings.Join(m.renderList(70, 40), "\n")) }

func TestListGroupsAgentsAndSessionsStarted(t *testing.T) {
	m := orderModel(t, append(slices.Clone(orderFamily), orderAgent{id: "deep", parent: "working", created: 7, activity: 30})...)
	m.graph = false
	created := time.Date(2026, 10, 14, 12, 50, 0, 0, time.UTC).UnixMilli()
	peer := func(id string, running, archived bool) daemon.StartedSession {
		return daemon.StartedSession{
			Doing: "reading " + id,
			ID:    id, Title: id, Model: "openai/gpt-6-luna", CreatedAt: &created, Archived: archived,
			Status: daemon.AgentStatus{Running: running},
		}
	}
	m, _ = m.Update(agentsStartedMsg{Gen: 1, Sessions: []daemon.StartedSession{peer("clicked", true, false), peer("shelved", false, true)}})
	want := []string{"root", "clicked", "working", "recent-idle", "deep", "twin-a", "twin-b", "old-idle", "fold:root"}
	if !slices.Equal(m.order, want) {
		t.Fatalf("order = %v, want %v", m.order, want)
	}
	drawn := listed(m)
	for _, part := range []string{"working 2", "idle 5", "▸ closed 2", "reading clicked", "gpt-6-luna", "under working"} {
		if !strings.Contains(drawn, part) {
			t.Errorf("the list lacks %q:\n%s", part, drawn)
		}
	}
	// a snapshot of the tree says nothing of the sessions outside it
	m, _ = m.Update(agentsSnapshotMsg{Gen: 1, Root: "root", Nodes: orderNodes(orderFamily...)})
	if m.nodes["clicked"] == nil {
		t.Fatal("a snapshot dropped a started session")
	}
	m, _ = m.Update(agentsStartedMsg{Gen: 1})
	if m.nodes["clicked"] != nil {
		t.Fatal("a session that is gone stayed listed")
	}
}

func TestListFoldsClosedAgentsAndClicksFindRows(t *testing.T) {
	m := orderModel(t, orderFamily...)
	m.graph = false
	m.layout()
	m.selected = "fold:root"
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if !slices.Contains(m.order, "closed") {
		t.Fatalf("enter on the fold left it folded: %v", m.order)
	}
	view := strings.Split(ansi.Strip(m.View()), "\n")
	for y, line := range view {
		if strings.Contains(line, "old-idle") {
			m, _ = m.Update(tea.MouseClickMsg{Button: tea.MouseLeft, X: 5, Y: y})
			break
		}
	}
	if m.selected != "old-idle" {
		t.Fatalf("the click picked %q", m.selected)
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: 't', Mod: tea.ModCtrl})
	if !m.graph || !strings.Contains(ansi.Strip(m.View()), "◆ you") {
		t.Fatal("ctrl+t did not draw the graph")
	}
}

func TestSessionsThatArriveBeforeTheTreeLeaveTheSelection(t *testing.T) {
	m := New(nil, "root")
	m.Gen, m.streamReady = 1, true
	m.SetSize(120, 40)
	m, _ = m.Update(agentsStartedMsg{Gen: 1, Sessions: []daemon.StartedSession{{ID: "peer", Title: "peer"}}})
	m, _ = m.Update(agentsSnapshotMsg{Gen: 1, Root: "root", Nodes: orderNodes(orderFamily...)})
	if m.selected != "root" || !slices.Contains(m.order, "peer") {
		t.Fatalf("selected %q of %v", m.selected, m.order)
	}
}
