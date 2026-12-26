package agents

import (
	"errors"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

func overflowNode(id, name string) daemon.AgentNode {
	var parent *string
	if id != "root" {
		root := "root"
		parent = &root
	}
	return daemon.AgentNode{Session: daemon.Session{ID: id}, Name: name, Parent: parent}
}

// A lost collection feed (overflow) cannot be patched with later events: the
// view must drop every fragment it drew, take the next snapshot's membership
// whole, and keep what the person was typing.
func TestAgentsOverflowDropsStaleFragmentsAndTakesTheNextMembership(t *testing.T) {
	m := New(nil, "root")
	m.Init()
	m, _ = m.Update(agentsSnapshotMsg{Gen: m.Gen, Root: "root", Nodes: []daemon.AgentNode{overflowNode("root", "root"), overflowNode("removed", "removed"), overflowNode("kept", "old-name")}})
	stale := protocol.Activity{Lines: []struct {
		Kind string `json:"kind"`
		Text string `json:"text"`
	}{{Kind: "assistant", Text: "OLD_PARTIAL_TEXT"}}}
	m, _ = m.Update(agentsEventsMsg{Gen: m.Gen, Events: []daemon.AgentEvent{{Type: daemon.AgentActivity, Session: "root", Running: true, Activity: &stale}}})
	if m.nodes["root"].tail.count == 0 {
		t.Fatal("the fixture's activity drew nothing to go stale")
	}
	m.input.SetValue("draft survives refresh")
	before := m.Gen

	m, _ = m.Update(agentsEventsMsg{Gen: m.Gen, Events: []daemon.AgentEvent{{Type: daemon.AgentOverflow}}})
	if m.Gen == before {
		t.Fatal("overflow kept the lost stream's generation")
	}
	for id, n := range m.nodes {
		if n.tail.count != 0 || n.preview.count != 0 || n.progressByCallID != nil {
			t.Fatalf("overflow kept %s's stale fragments", id)
		}
	}
	// a batch from the lost stream no longer applies
	m, _ = m.Update(agentsEventsMsg{Gen: before, Events: []daemon.AgentEvent{{Type: daemon.AgentActivity, Session: "root", Activity: &stale}}})
	if m.nodes["root"].tail.count != 0 {
		t.Fatal("a batch from the lost stream applied after the overflow")
	}

	m, _ = m.Update(agentsSnapshotMsg{Gen: m.Gen, Root: "root", Nodes: []daemon.AgentNode{overflowNode("root", "root"), overflowNode("kept", "renamed"), overflowNode("new", "new-agent")}})
	if m.nodes["removed"] != nil || m.nodes["kept"] == nil || m.nodes["kept"].name != "renamed" || m.nodes["new"] == nil {
		t.Fatalf("the refreshed membership is wrong: %v", m.nodes)
	}
	if m.input.Value() != "draft survives refresh" {
		t.Fatalf("refresh discarded the draft: %q", m.input.Value())
	}
}

func TestReopenKeepsDraftAndResolvesOnlyRetainedOperations(t *testing.T) {
	m := New(nil, "root")
	m.Init()
	m.input.SetValue("unfinished draft")
	m.sendCmd("child", "sent before leaving")
	if len(m.pendingOperations) != 1 {
		t.Fatal("missing pending send")
	}
	streamGen, viewGen := m.Gen, m.viewGen
	m.Reopen(nil, "root")
	m.Init()
	if m.input.Value() != "unfinished draft" || len(m.pendingOperations) != 1 {
		t.Fatal("reopening dropped the draft or pending send")
	}
	m, _ = m.Update(agentsSnapshotMsg{Gen: streamGen, Err: errors.New("obsolete snapshot")})
	m, _ = m.Update(OperationResultMsg{Gen: viewGen, Notice: "obsolete action"})
	if m.err != nil || m.notice != "" {
		t.Fatalf("reopened view accepted stale messages: %v, %q", m.err, m.notice)
	}
	for _, pending := range m.pendingOperations {
		m, _ = m.Update(OperationResultMsg{Gen: viewGen, Handle: pending.Handle, Notice: "sent"})
	}
	if len(m.pendingOperations) != 0 || m.notice != "sent" || m.input.Value() != "unfinished draft" {
		t.Fatal("late send result did not reconcile with the reopened view")
	}
}

// The tail shows a reply as plain text, so a session link reads as the name.
func TestTailNamesLinkedSessions(t *testing.T) {
	rows := drawTail(tailLine{kind: tailText, text: "- [scout](session:0a1b-2c): the linker error"}, 60, 5)
	if len(rows) != 1 || rows[0] != "- scout: the linker error" {
		t.Fatalf("tail drew %q", rows)
	}
}
