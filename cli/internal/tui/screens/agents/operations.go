package agents

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

// below counts the agents under id.
func (m *Model) below(id string) int {
	count := 0
	for _, n := range m.nodes {
		for p := n.parent; p != ""; {
			if p == id {
				count++
				break
			}
			if m.nodes[p] == nil {
				break
			}
			p = m.nodes[p].parent
		}
	}
	return count
}

func (m *Model) deleteCmd(id string) tea.Cmd {
	conn, gen, name := m.Conn, m.viewGen, m.label(id, "")
	condition := daemon.SessionCondition{}
	if n := m.nodes[id]; n != nil {
		condition = daemon.SessionCondition{ETag: n.session.ETag, FamilyRevision: n.session.FamilyRevision}
	}
	return func() tea.Msg {
		res, err := daemon.DeleteSession(context.Background(), conn, id, true, condition)
		if err != nil {
			return OperationResultMsg{Gen: gen, Action: "delete " + name, Err: err}
		}
		return OperationResultMsg{Gen: gen, Notice: name + ": " + res.Message}
	}
}

func (m *Model) sendCmd(id, text string) tea.Cmd {
	conn, gen, target := m.Conn, m.viewGen, m.label(id, "agent")
	handle, err := daemon.NewSubmission(id, daemon.SubmissionRequest{Content: &text})
	if err == nil {
		m.pendingOperations[handle.ID()] = agentPendingOperation{Handle: handle, Action: "send a message to " + target, Draft: text, InFlight: true}
	}
	return func() tea.Msg {
		result := OperationResultMsg{Gen: gen, Action: "send a message to " + target, Handle: handle, Draft: text, Err: err}
		if err == nil {
			_, result.Err = daemon.SubmitOperation(context.Background(), conn, handle)
		}
		return result
	}
}

func (m *Model) spawnCmd(parent, name, task string) tea.Cmd {
	conn, gen := m.Conn, m.viewGen
	draft := "/spawn " + name + " " + task
	if name == "" || task == "" {
		return func() tea.Msg {
			return OperationResultMsg{Gen: gen, Action: "start an agent", Draft: draft, Err: errors.New("use /spawn <name> <task>")}
		}
	}
	handle, err := daemon.NewCreation(daemon.CreateSessionRequest{Kind: "child", ParentID: parent, Address: name, Name: name, Task: task})
	if err == nil {
		m.pendingOperations[handle.ID()] = agentPendingOperation{Handle: handle, Action: "start " + name, Draft: draft, InFlight: true}
	}
	return func() tea.Msg {
		result := OperationResultMsg{Gen: gen, Action: "start " + name, Notice: "spawned " + name, Handle: handle, Draft: draft, Err: err}
		if err == nil {
			_, result.Err = daemon.CreateSessionOperation(context.Background(), conn, handle)
		}
		return result
	}
}

func agentOperationTick(id string, gen int) tea.Cmd {
	return tea.Tick(300*time.Millisecond, func(time.Time) tea.Msg { return agentsOperationPollMsg{ID: id, Gen: gen} })
}

func (m *Model) resolveAgentOperation(pending agentPendingOperation) tea.Cmd {
	conn, gen := m.Conn, m.viewGen
	return func() tea.Msg {
		result := OperationResultMsg{Gen: gen, Action: pending.Action, Handle: pending.Handle, Draft: pending.Draft, Recovery: true, Notice: "Confirmed: " + pending.Action}
		if pending.Handle.IsCreation() {
			_, result.Err = daemon.ResolveCreation(context.Background(), conn, pending.Handle)
		} else {
			receipt, err := daemon.ResolveOperation(context.Background(), conn, pending.Handle)
			result.Err = err
			if err == nil {
				result.Err = receipt.Rejection()
				if receipt.Delivery != nil && *receipt.Delivery == "cancelled" {
					result.Notice = "The pending input was cancelled."
				}
			}
		}
		return result
	}
}

// askDelete asks before deleting an agent, and says what goes with it.
func (m *Model) askDelete(id string) {
	what := m.label(id, "")
	switch below := m.below(id); {
	case below == 1:
		what += " and the agent below it"
	case below > 1:
		what += fmt.Sprintf(" and the %d agents below it", below)
	}
	m.confirm.Ask("delete", id, "delete", "Their transcripts and work will also be deleted. Delete "+what+"?")
}

func (m *Model) key(msg tea.KeyPressMsg) tea.Cmd {
	s, empty := msg.String(), m.input.Value() == ""
	if m.rename.Active() {
		return m.rename.Key(msg)
	}
	if m.confirm.Asking() {
		return m.confirmKey(msg)
	}
	if m.find.active() {
		return m.findKey(msg)
	}
	// On a fold, enter opens or closes it, → opens and ← closes.
	if f := m.folds[m.selected]; f != nil && empty && (s == "enter" || s == "right" && !f.open || s == "left" && f.open) {
		m.expanded[f.parent] = !f.open
		m.layout()
		return m.hold()
	}
	return m.dispatchKey(msg, s, empty)
}

func (m *Model) confirmKey(msg tea.KeyPressMsg) tea.Cmd {
	id := m.confirm.Target
	if m.confirm.Key(msg) {
		m.confirm.Dismiss()
		m.say("deleting " + m.label(id, "") + "…")
		return m.deleteCmd(id)
	}
	if !m.confirm.Asking() {
		m.say("kept")
	}
	return nil
}

func cycleDirection(key string, empty bool) int {
	switch key {
	case "tab":
		return 1
	case "shift+tab":
		return -1
	}
	if !empty {
		return 0
	}
	switch key {
	case "right", "down":
		return 1
	case "left", "up":
		return -1
	default:
		return 0
	}
}

func (m *Model) dispatchKey(msg tea.KeyPressMsg, key string, empty bool) tea.Cmd {
	if direction := cycleDirection(key, empty); direction != 0 {
		m.cycle(direction)
		return tea.Batch(m.hold(), m.seedCmd())
	}
	switch key {
	case "ctrl+f":
		return m.openFind()
	case "ctrl+t":
		m.graph = !m.graph
		m.layout()
		return nil
	case "ctrl+l":
		return m.restartStream()
	case "ctrl+r":
		m.openSelectedRename()
		return nil
	case "ctrl+x":
		m.requestSelectedDelete()
		return nil
	case "esc", "ctrl+c", "ctrl+o":
		if !empty && key == "esc" {
			m.input.SetValue("")
			return nil
		}
		return func() tea.Msg { return DoneMsg{} }
	case "enter":
		return m.submitKey()
	}
	var cmd tea.Cmd
	m.input, cmd = m.input.Update(msg)
	return cmd
}

func (m *Model) openSelectedRename() {
	if n := m.nodes[m.selected]; n != nil && n.id != agentsYou {
		m.rename.Open(n.id, n.name, "name this agent", n.session.ETag)
	}
}

func (m *Model) requestSelectedDelete() {
	switch n := m.nodes[m.selected]; {
	case n == nil || n.id == agentsYou:
	case n.id == m.SessionID:
		m.say("this is the session you opened the view from. Delete it from the session browser.")
	default:
		m.askDelete(n.id)
	}
}

func (m *Model) submitKey() tea.Cmd {
	n := m.nodes[m.selected]
	if n == nil {
		if m.folds[m.selected] != nil {
			m.say("pick one of the closed agents to message it; enter with no message shows them")
		}
		return nil
	}
	text := strings.TrimSpace(m.input.Value())
	if text == "" {
		if n.session.ID == "" {
			n.session = daemon.Session{ID: n.id, Title: n.name, Model: n.model}
		}
		sess := n.session
		return func() tea.Msg { return AttachMsg{Session: sess} }
	}
	m.input.SetValue("")
	if rest, ok := strings.CutPrefix(text, "/spawn "); ok {
		name, task, _ := strings.Cut(strings.TrimSpace(rest), " ")
		return m.spawnCmd(n.id, name, strings.TrimSpace(task))
	}
	return m.sendCmd(n.id, text)
}

// renameBlank is what an agent is called once its given name is cleared.
func renameBlank(n *agentNode) string {
	return cmp.Or(n.address, "its latest message's title")
}

func (m *Model) say(text string) {
	m.notice = text
	m.noticeT = 3
}

func (m *Model) cycle(d int) {
	if n := len(m.order); n > 0 {
		i := max(0, slices.Index(m.order, m.selected))
		m.selected = m.order[(i+d+n)%n]
	}
}
