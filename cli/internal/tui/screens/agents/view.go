// Package agents implements the interactive agent tree and its subscriptions.
package agents

import (
	"cmp"
	"context"
	"errors"
	"net/http"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	"charm.land/bubbles/v2/textinput"
	tea "charm.land/bubbletea/v2"
)

// The orchestrator view: everything the active session's tree started, listed by
// how it is getting on, or with ctrl+t every agent of the tree as a dot, drawn
// in terminal cells. In that graph running agents jam on their output rate, and mail
// travels the edges as a packet of blocks. The daemon's agents stream feeds
// it; the selected agent's tail sits beside it, and what you type goes to
// that agent as you.

type DoneMsg struct{}

// AttachMsg opens the agent's session in the chat screen.
type AttachMsg struct{ Session daemon.Session }

type agentsSnapshotMsg struct {
	Err   error
	Root  string
	Nodes []daemon.AgentNode
	Gen   int
}

type agentsEventsMsg struct {
	Events []daemon.AgentEvent
	Gen    int
}

type agentsStreamClosedMsg struct {
	Err error
	Gen int
}
type agentsSnapshotRetryMsg struct{ Gen int }

// agentsSeedMsg is an agent's recent history, so its tail starts from where
// it is rather than empty.
type agentsSeedMsg struct {
	Session  *daemon.Session
	ID       string
	Items    []daemon.PreviewItem
	Snapshot int
	Gen      int
}
type agentsSeedErrMsg struct {
	Err      error
	ID       string
	Snapshot int
	Gen      int
}

type agentsFrameMsg struct{ Gen int }

// agentsSettleMsg ends the hold that started at Until, unless a later key renewed it.
type agentsSettleMsg struct {
	Until time.Time
	Gen   int
}
type OperationResultMsg struct {
	Err      error
	Handle   *daemon.OperationHandle
	Draft    string
	Action   string
	Notice   string
	Gen      int
	Recovery bool
}
type agentsOperationPollMsg struct {
	ID  string
	Gen int
}
type agentPendingOperation struct {
	Handle        *daemon.OperationHandle
	Action, Draft string
	Expired       bool
	InFlight      bool
}
type agentsReconnectMsg struct{ Gen int }

type agentsGenMsg interface{ gen() int }

func (m agentsSnapshotRetryMsg) gen() int { return m.Gen }
func (m agentsSnapshotMsg) gen() int      { return m.Gen }
func (m agentsSeedMsg) gen() int          { return m.Gen }
func (m agentsSeedErrMsg) gen() int       { return m.Gen }
func (m agentsEventsMsg) gen() int        { return m.Gen }
func (m agentsStreamClosedMsg) gen() int  { return m.Gen }
func (m agentsReconnectMsg) gen() int     { return m.Gen }
func (m agentsFrameMsg) gen() int         { return m.Gen }
func (m agentsSettleMsg) gen() int        { return m.Gen }
func (m agentsStartedMsg) gen() int       { return m.Gen }
func (m agentsStartedPollMsg) gen() int   { return m.Gen }

type agentMail struct {
	who      string
	kind     string
	incoming bool
}

type agentNode struct {
	session                        daemon.Session
	cursor                         *daemon.Cursor
	usage                          *daemon.Usage // the provider's report of its latest call, once its session was read
	latestInput, latestAnswer      string
	currentRequest, latestProgress string
	id, parent, name, model        string
	fold                           string // the fold it is in, open or not
	address                        string // how its family mails it; a rename leaves it
	progressByCallID               map[string]*daemon.ToolProgress
	progressOrder                  []string
	previewCallID                  string
	mail                           []agentMail
	tail                           agentTail
	preview                        agentTail
	revision                       uint64
	hue                            chrome.RGB
	rate                           float64
	flash                          float64
	phase                          float64
	createdAt, activityAt          int64 // unix milliseconds; activityAt is a turn's start or end
	depth                          int
	outputBytes                    int // UTF-8 bytes the agent has written, as the daemon counted them
	x, y                           int
	lineKind                       tailKind
	running, closed                bool
	peer                           bool // reached by mail, outside the tree
	started                        bool // a session of its own that this one started
	blocked                        string
	doing                          string // a started session's newest progress; an agent's comes with its events
	seeded                         bool
}

// What a tail line is, which decides how it is drawn.
type tailKind byte

const (
	tailText     tailKind = iota // the agent's reply, as it streams
	tailThinking                 // reasoning, faint
	tailCode                     // a tool call's code as the model writes it
	tailOutput                   // what a tool printed
	tailMeta                     // ▸ tool, ← letter, » progress, ✕ error
)

type tailLine struct {
	text string
	kind tailKind
}

type Model struct {
	last                    time.Time
	holdUntil               time.Time
	err                     error
	streamCtx               context.Context
	pendingOperations       map[string]agentPendingOperation
	bufferedActivity        map[string]daemon.AgentEvent
	heat                    map[string]float64
	events                  chan tea.Msg
	cancel                  context.CancelFunc
	Conn                    *daemon.Connection
	nodes                   map[string]*agentNode
	folds                   map[string]*agentFold // by fold id, rebuilt by layout
	expanded                map[string]bool       // parents whose closed agents are shown
	held                    map[string]agentRank  // the ranks the order holds to
	SessionID               string
	root                    string
	selected                string
	notice                  string
	confirm                 chrome.Confirm // the delete waiting for enter; esc keeps the agent
	seenMail                []string
	packets                 []agentPacket
	floats                  []agentFloat
	order                   []string
	nodeTargets             []nodeTarget
	input                   textinput.Model
	rename                  chrome.RenameField
	find                    agentFind
	tailCache               agentTailCache
	graphHeight, tailOffset int
	snapshotRevision        int
	Width                   int
	clock                   float64
	Height                  int
	Gen                     int
	viewGen                 int // User operation outcomes survive stream replacement.
	noticeT                 float64
	streamReady             bool
	snapshotInFlight        bool
	snapshotDirty           bool
	graph                   bool // draws the tree and its mail in place of the list
	ticking                 bool // a frame tick is in flight
}

const (
	agentsYou     = "you"
	agentsFrame   = 120 * time.Millisecond
	agentsSlotW   = 16
	agentsLevelGp = 2
	// agentsHold is how long the order holds still after the selection moves.
	agentsHold       = 3 * time.Second
	agentsFoldPrefix = "fold:"
)

// agentFold is the one dot a parent's closed leaf agents fold into.
type agentFold struct {
	id, parent string
	members    []string
	x, y       int
	open       bool
}

var agentsBars = []rune("▁▂▃▄▅▆▇█")

func New(conn *daemon.Connection, sessionID string) Model {
	input := chrome.NewField()
	input.CharLimit = 4000
	input.Focus()
	return Model{
		Conn:              conn,
		pendingOperations: map[string]agentPendingOperation{},
		SessionID:         sessionID,
		nodes:             map[string]*agentNode{},
		folds:             map[string]*agentFold{},
		expanded:          map[string]bool{},
		heat:              map[string]float64{},
		selected:          sessionID,
		input:             input,
		last:              time.Now(),
	}
}

// Reopen rebuilds the tree while preserving the draft and outstanding sends.
// Keep both generations monotonic so queued messages from the old tree expire.
func (m *Model) Reopen(conn *daemon.Connection, sessionID string) {
	m.Close()
	next := New(conn, sessionID)
	next.Gen, next.viewGen = m.Gen, m.viewGen
	if m.pendingOperations != nil {
		next.pendingOperations = m.pendingOperations
	}
	next.input.SetValue(m.input.Value())
	next.graph = m.graph
	*m = next
}

func (m *Model) SetSize(w, h int) {
	m.Width = w
	m.Height = h
	m.layout()
	m.refreshTail()
}

func (m *Model) Init() tea.Cmd {
	m.viewGen++
	m.Gen++
	m.ticking = true
	cmds := []tea.Cmd{m.startStream(m.Gen), m.startedCmd(), m.frameCmd(m.Gen), textinput.Blink}
	for id, pending := range m.pendingOperations {
		if !pending.Expired && !pending.InFlight {
			cmds = append(cmds, agentOperationTick(id, m.viewGen))
		}
	}
	return tea.Batch(cmds...)
}

func (m *Model) frameCmd(gen int) tea.Cmd {
	return tea.Tick(agentsFrame, func(time.Time) tea.Msg { return agentsFrameMsg{Gen: gen} })
}

// Update handles msg, then starts the frame tick again if something began to
// move while it was stopped.
func (m *Model) Update(msg tea.Msg) (Model, tea.Cmd) {
	previous := m.selected
	cmd := m.update(msg)
	if m.selected != previous {
		m.tailOffset = 0
	}
	m.refreshTail()
	if m.ticking || !m.moving() {
		return *m, cmd
	}
	m.ticking, m.last = true, time.Now()
	return *m, tea.Batch(cmd, m.frameCmd(m.Gen))
}

func (m *Model) updateStream(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case agentsSnapshotMsg:
		return m.handleSnapshot(msg), true
	case agentsSeedMsg:
		m.handleSeed(msg)
		return nil, true
	case agentsSeedErrMsg:
		m.handleSeedErr(msg)
		return nil, true
	case agentsEventsMsg:
		return m.handleEvents(msg), true
	case agentsStreamClosedMsg:
		return m.handleStreamClosed(msg), true
	case agentsReconnectMsg:
		return m.restartStream(), true
	case agentsSnapshotRetryMsg:
		return m.handleSnapshotRetry(), true
	case agentsStartedMsg:
		return m.handleStarted(msg), true
	case agentsStartedPollMsg:
		return m.startedCmd(), true
	default:
		return nil, false
	}
}

func (m *Model) handleSnapshotRetry() tea.Cmd {
	if !m.streamReady || m.snapshotInFlight {
		return nil
	}
	m.snapshotInFlight = true
	return m.snapshotCmd(m.Gen)
}

func (m *Model) handleSettle(msg agentsSettleMsg) {
	if msg.Until.Equal(m.holdUntil) {
		m.holdUntil = time.Time{}
		m.layout()
	}
}

func (m *Model) handleFrame() tea.Cmd {
	m.step(time.Now())
	if m.ticking = m.moving(); !m.ticking {
		return nil
	}
	return m.frameCmd(m.Gen)
}

func (m *Model) handleOperationPoll(msg agentsOperationPollMsg) tea.Cmd {
	pending, ok := m.pendingOperations[msg.ID]
	if !ok || pending.Expired || msg.Gen != m.viewGen {
		return nil
	}
	return m.resolveAgentOperation(pending)
}

func (m *Model) update(msg tea.Msg) tea.Cmd {
	if g, ok := msg.(agentsGenMsg); ok && g.gen() != m.Gen {
		return nil
	}
	if cmd, handled := m.updateStream(msg); handled {
		return cmd
	}
	switch msg := msg.(type) {
	case agentsSettleMsg:
		m.handleSettle(msg)
		return nil
	case agentsFrameMsg:
		return m.handleFrame()
	case agentsOperationPollMsg:
		return m.handleOperationPoll(msg)
	case OperationResultMsg:
		return m.handleOperationResult(msg)
	case chrome.SessionRenamedMsg:
		m.handleSessionRenamed(msg)
		return nil
	case tea.MouseClickMsg:
		return m.handleMouseClick(msg)
	case tea.MouseWheelMsg:
		return m.handleMouseWheel(msg)
	case tea.KeyPressMsg:
		return m.key(msg)
	}
	var cmd tea.Cmd
	m.input, cmd = m.input.Update(msg)
	return cmd
}

func (m *Model) handleSnapshot(msg agentsSnapshotMsg) tea.Cmd {
	m.snapshotInFlight = false
	if msg.Err != nil {
		m.snapshotDirty = false
		m.err = msg.Err
		m.say("Could not refresh agents; retrying: " + msg.Err.Error())
		gen := m.Gen
		return tea.Tick(time.Second, func(time.Time) tea.Msg { return agentsSnapshotRetryMsg{Gen: gen} })
	}
	if m.snapshotDirty {
		m.snapshotDirty = false
		m.snapshotInFlight = true
		return m.snapshotCmd(m.Gen)
	}
	m.err, m.root = nil, msg.Root
	m.snapshotRevision++
	previous := m.nodes
	m.nodes = make(map[string]*agentNode, len(msg.Nodes))
	for _, wire := range msg.Nodes {
		if n := previous[wire.Session.ID]; n != nil {
			m.nodes[wire.Session.ID] = n
		}
		n := m.node(wire.Session.ID, wire.Name)
		n.name = wire.Name
		n.parent, n.address = "", ""
		n.seeded = false
		n.session = wire.Session
		n.cursor = nil
		m.apply(daemon.AgentEvent{Type: daemon.AgentActivity, Session: wire.Session.ID, Cursor: wire.Cursor, Activity: &wire.Activity, CurrentProgress: wire.CurrentProgress, Running: wire.Running})
		n.model = wire.Session.Model
		n.createdAt, n.activityAt = millis(wire.Session.CreatedAt), millis(wire.Session.ActivityAt)
		n.depth = wire.Depth
		n.running = wire.Running
		n.closed = wire.Closed
		n.blocked = wire.Session.Status.BlockingReason
		n.peer, n.started = false, false
		if wire.Address != nil {
			n.address = *wire.Address
		}
		if wire.Parent != nil {
			n.parent = *wire.Parent
		}
	}
	m.keepStarted(previous)
	if m.nodes[m.selected] == nil {
		m.selected = m.root
	}
	if m.nodes[m.confirm.Target] == nil {
		m.confirm.Dismiss()
	}
	if m.nodes[m.rename.ID] == nil {
		m.rename = chrome.RenameField{}
	}
	for _, event := range m.bufferedActivity {
		m.apply(event)
	}
	m.bufferedActivity = nil
	m.layout()
	return m.seedCmd()
}

func (m *Model) handleSeed(msg agentsSeedMsg) {
	if msg.Snapshot != m.snapshotRevision {
		return
	}
	n := m.nodes[msg.ID]
	if n == nil {
		return
	}
	var seeded agentTail
	for _, item := range msg.Items {
		switch item.Type {
		case "user", "tool":
			prefix := "← "
			if item.Type == "tool" {
				prefix = "▸ "
			}
			seeded.push(tailLine{kind: tailMeta, text: prefix + chrome.FirstLine(item.Preview)})
		default:
			for line := range strings.SplitSeq(item.Preview, "\n") {
				seeded.push(tailLine{kind: tailText, text: line})
			}
		}
	}
	if msg.Session == nil || msg.Session.Cursor == nil || n.cursor == nil || msg.Session.Cursor.Generation == n.cursor.Generation && msg.Session.Cursor.Sequence >= n.cursor.Sequence {
		n.tail = seeded
		if msg.Session != nil {
			n.session = *msg.Session
			n.cursor = msg.Session.Cursor
			n.usage = msg.Session.LastUsage()
		}
	}
	n.revision++
}

func (m *Model) handleSeedErr(msg agentsSeedErrMsg) {
	if msg.Snapshot != m.snapshotRevision {
		return
	}
	// The seed died; unseed its node so the next selection tries again.
	if n := m.nodes[msg.ID]; n != nil {
		n.seeded = false
		m.say("Could not load recent messages for " + m.label(msg.ID, "this agent") + ". Select it again to retry: " + msg.Err.Error())
	}
}

func (m *Model) handleEvents(msg agentsEventsMsg) tea.Cmd {
	if len(msg.Events) == 1 && msg.Events[0].Type == daemon.AgentOverflow {
		return m.restartStream()
	}
	var snapshot tea.Cmd
	if !m.streamReady {
		m.streamReady = true
		m.snapshotInFlight = true
		snapshot = m.snapshotCmd(m.Gen)
	}
	relayout := false
	for _, event := range msg.Events {
		if m.snapshotInFlight && event.Type == daemon.AgentInvalidate {
			m.snapshotDirty = true
		}
		if event.Type == daemon.AgentActivity && m.snapshotInFlight {
			if m.bufferedActivity == nil {
				m.bufferedActivity = map[string]daemon.AgentEvent{}
			}
			m.bufferedActivity[event.Session] = event
		}
		if event.Type == daemon.AgentInvalidate && !m.snapshotInFlight {
			m.snapshotInFlight = true
			snapshot = m.snapshotCmd(m.Gen)
		}
		relayout = m.apply(event) || relayout
	}
	if relayout {
		m.layout()
	}
	return tea.Batch(snapshot, waitAgents(m.events, m.Gen))
}

func (m *Model) handleStreamClosed(msg agentsStreamClosedMsg) tea.Cmd {
	if msg.Err != nil {
		m.err = msg.Err
		m.say("Agent stream failed; ctrl+l retries: " + msg.Err.Error())
		if failure, ok := errors.AsType[*daemon.StreamError](msg.Err); ok && failure.Kind != daemon.StreamTransient {
			m.stopStream()
			m.ticking = false
			return nil
		}
	}
	gen := m.Gen
	return tea.Tick(time.Second, func(time.Time) tea.Msg { return agentsReconnectMsg{Gen: gen} })
}

func (m *Model) handleOperationResult(msg OperationResultMsg) tea.Cmd {
	if msg.Gen != m.viewGen {
		if msg.Handle == nil {
			return nil
		}
		if _, retained := m.pendingOperations[msg.Handle.ID()]; !retained {
			return nil
		}
	}
	if msg.Err == nil {
		if msg.Handle != nil {
			delete(m.pendingOperations, msg.Handle.ID())
		}
		if msg.Notice != "" {
			m.say(msg.Notice)
		}
		return nil
	}
	return m.handleOperationError(msg)
}

func isPermanentOperationRejection(err error, expired, uncertain bool) bool {
	if expired || uncertain {
		return false
	}
	api, ok := errors.AsType[*daemon.APIError](err)
	return ok && api.StatusCode >= 400 && api.StatusCode < 500 && api.StatusCode != http.StatusNotFound
}

func (m *Model) handleRecoverableOperationError(msg OperationResultMsg, uncertain bool) tea.Cmd {
	if m.pendingOperations == nil {
		m.pendingOperations = map[string]agentPendingOperation{}
	}
	pending := agentPendingOperation{Handle: msg.Handle, Action: msg.Action, Draft: msg.Draft, Expired: daemon.IsOperationExpired(msg.Err)}
	if isPermanentOperationRejection(msg.Err, pending.Expired, uncertain) {
		delete(m.pendingOperations, msg.Handle.ID())
		if m.input.Value() == "" {
			m.input.SetValue(msg.Draft)
		}
		m.say(msg.Err.Error())
		return nil
	}
	m.pendingOperations[msg.Handle.ID()] = pending
	m.say(chrome.OperationError(msg.Err, "Could not "+msg.Action+": ", "The outcome for "+msg.Handle.ID()+" remains unresolved."))
	if pending.Expired {
		return nil
	}
	return agentOperationTick(msg.Handle.ID(), m.viewGen)
}

func (m *Model) handleOperationError(msg OperationResultMsg) tea.Cmd {
	_, uncertain := errors.AsType[*daemon.UncertainOutcomeError](msg.Err)
	if msg.Handle != nil && (uncertain || msg.Recovery) {
		return m.handleRecoverableOperationError(msg, uncertain)
	}
	if msg.Draft != "" && m.input.Value() == "" {
		m.input.SetValue(msg.Draft)
	}
	if msg.Handle != nil {
		delete(m.pendingOperations, msg.Handle.ID())
	}
	m.say(chrome.OperationError(msg.Err, "Could not "+msg.Action+": ", "The request may have gone through. Refresh before trying again."))
	return nil
}

func (m *Model) handleSessionRenamed(msg chrome.SessionRenamedMsg) {
	switch {
	case msg.Err != nil:
		m.say(chrome.OperationError(msg.Err, "Could not rename the session. Try again: ", "The session name may have changed. Refresh before trying again."))
	case msg.Name == "":
		m.say("name cleared")
	default:
		m.say("renamed to " + msg.Name)
	}
}

func (m *Model) handleMouseClick(msg tea.MouseClickMsg) tea.Cmd {
	if msg.Button != tea.MouseLeft || m.confirm.Asking() || m.rename.Active() || m.find.active() {
		return nil
	}
	if id := m.nodeAt(msg.X, msg.Y); id != "" {
		m.selected = id
		return tea.Batch(m.hold(), m.seedCmd())
	}
	return nil
}

func (m *Model) handleMouseWheel(msg tea.MouseWheelMsg) tea.Cmd {
	if m.confirm.Asking() || m.rename.Active() {
		return nil
	}
	d := 1
	if msg.Button == tea.MouseWheelUp {
		d = -1
	} else if msg.Button != tea.MouseWheelDown {
		return nil
	}
	graph, detail := terminalui.GraphColumns(m.Width)
	if detail > 0 && msg.X > graph+1 && msg.Y > 0 && msg.Y <= m.graphHeight {
		m.tailOffset = min(max(0, len(m.tailCache.rows)-max(0, m.graphHeight-len(m.paneHeader()))), max(0, m.tailOffset-3*d))
		return nil
	}
	key := tea.KeyDown
	if d < 0 {
		key = tea.KeyUp
	}
	return m.key(tea.KeyPressMsg{Code: key})
}

func (m *Model) label(id, fallback string) string {
	if id == agentsYou {
		return agentsYou
	}
	if n := m.nodes[id]; n != nil {
		return n.name
	}
	return cmp.Or(fallback, shortID(id))
}
