package agents

import (
	"hash/fnv"
	"math"
	"slices"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
)

// node finds or makes the dot for a session.
func (m *Model) node(id, name string) *agentNode {
	if n, ok := m.nodes[id]; ok {
		if name != "" {
			n.name = name
		}
		return n
	}
	if name == "" {
		name = shortID(id)
	}
	n := &agentNode{id: id, name: name, hue: hueFor(id), phase: float64(hashOf(id)%628) / 100}
	m.nodes[id] = n
	return n
}

func shortID(id string) string {
	return id[:min(len(id), 8)]
}

func hashOf(s string) uint32 {
	h := fnv.New32a()
	_, _ = h.Write([]byte(s))
	return h.Sum32()
}

func hueFor(id string) chrome.RGB {
	hues := chrome.AgentColors().Hues
	n := len(hues)
	if n <= 0 || n > math.MaxUint32 {
		return chrome.RGB{}
	}
	return hues[hashOf(id)%uint32(n)]
}

// apply folds one bus event into the view; true when the tree changed shape.
func (m *Model) apply(event daemon.AgentEvent) bool {
	switch event.Type {
	case daemon.AgentMail:
		m.applyMail(event)
		return false
	case daemon.AgentActivity:
		return m.applyActivity(event)
	case daemon.AgentReady, daemon.AgentReset, daemon.AgentOverflow, daemon.AgentInvalidate:
		return false
	default:
		return false
	}
}

func (m *Model) applyMail(event daemon.AgentEvent) {
	if event.MailID != "" {
		if slices.Contains(m.seenMail, event.MailID) {
			return
		}
		m.seenMail = capped(append(m.seenMail, event.MailID), 256)
	}
	from, to := event.From, event.To
	fromName := event.FromName
	changed := false
	ensure := func(nodeID, name string) {
		if _, ok := m.nodes[nodeID]; !ok {
			m.node(nodeID, name).peer = true
			changed = true
		}
	}
	ensure(to, "")
	source := agentsYou
	if from != "" {
		ensure(from, fromName)
		source = from
	}
	if changed {
		m.layout()
	}
	bytes, label := event.Bytes, event.Kind
	addMail := func(nodeID string, incoming bool, who string) {
		if n := m.nodes[nodeID]; n != nil {
			n.mail = capped(append(n.mail, agentMail{incoming: incoming, who: who, kind: label}), 12)
		}
	}
	addMail(to, true, m.label(source, fromName))
	addMail(source, false, m.label(to, ""))
	m.send(source, to, max(1, bytes))
}

func (m *Model) applyActivity(event daemon.AgentEvent) (reshaped bool) {
	id := event.Session
	n, ok := m.nodes[id]
	if !ok {
		return false
	}
	// A turn starting or ending, or an agent closing, moves it among its siblings.
	wasRunning, wasClosed := n.running, n.closed
	defer func() {
		if n.running != wasRunning {
			n.activityAt = time.Now().UnixMilli()
		}
		reshaped = reshaped || n.running != wasRunning || n.closed != wasClosed
	}()
	if event.Activity == nil {
		return false
	}
	if event.Cursor != nil && n.cursor != nil && event.Cursor.Generation == n.cursor.Generation && event.Cursor.Sequence <= n.cursor.Sequence {
		return false
	}
	m.applyActivityState(n, event)
	m.applyActivityLines(n, event)
	m.applyActivityPackets(n, id, event.Activity)
	n.revision++
	return false
}

func (m *Model) applyActivityState(n *agentNode, event daemon.AgentEvent) {
	n.currentRequest, n.latestProgress = "", ""
	if event.Activity.CurrentRequest != nil {
		n.currentRequest = event.Activity.CurrentRequest.Text
	}
	if event.Activity.LatestProgress != nil {
		n.latestProgress = *event.Activity.LatestProgress
	}
	n.cursor = event.Cursor
	n.running = event.Running
	if event.Status != nil {
		n.session.Status = *event.Status
	}
	delta := max(0, int(event.Activity.OutputUTF8Bytes)-n.outputBytes)
	n.rate += float64(delta)
	n.outputBytes = int(event.Activity.OutputUTF8Bytes)
}

func (m *Model) applyActivityLines(n *agentNode, event daemon.AgentEvent) {
	n.tail, n.preview = agentTail{}, agentTail{}
	n.lineKind = tailText
	n.progressByCallID = nil
	n.progressOrder = nil
	n.previewCallID = ""
	for _, line := range event.Activity.Lines {
		kind := tailText
		switch line.Kind {
		case "thinking":
			kind = tailThinking
		case "tool", "input", "note", "error":
			kind = tailMeta
		}
		n.tail.push(tailLine{kind: kind, text: line.Text})
	}
	for i := range event.CurrentProgress {
		progress := event.CurrentProgress[i]
		m.rememberProgress(n, &progress)
		if progress.Phase == "generating" {
			n.preview.setCode(progress.Preview)
			n.previewCallID = progress.CallID
			n.lineKind = tailCode
		}
	}
}

func (m *Model) applyActivityPackets(n *agentNode, id string, activity *daemon.Activity) {
	if input := activity.LatestInput; input != nil && input.InputID != n.latestInput {
		if n.latestInput != "" && daemon.InputSource(input.Source).FromPerson() {
			m.send(agentsYou, id, max(1, int(input.Bytes)))
		}
		n.latestInput = input.InputID
	}
	if answer := activity.LatestAnswer; answer != nil && answer.MessageID != n.latestAnswer {
		if n.latestAnswer != "" && n.parent == "" && !n.peer {
			m.send(id, agentsYou, max(1, int(answer.Bytes)))
		}
		n.latestAnswer = answer.MessageID
	}
}

func (m *Model) rememberProgress(node *agentNode, progress *daemon.ToolProgress) {
	if node.progressByCallID == nil {
		node.progressByCallID = make(map[string]*daemon.ToolProgress)
	}
	if _, exists := node.progressByCallID[progress.CallID]; exists {
		node.progressOrder = slices.DeleteFunc(node.progressOrder, func(callID string) bool { return callID == progress.CallID })
	}
	node.progressByCallID[progress.CallID] = progress
	node.progressOrder = append(node.progressOrder, progress.CallID)
}

// capped keeps only the newest keep entries of a growing slice.
func capped[S ~[]E, E string | agentMail](list S, keep int) S {
	if len(list) > keep {
		return list[len(list)-keep:]
	}
	return list
}
