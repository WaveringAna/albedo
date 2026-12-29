// Package machines lists and opens sessions on the computers paired with this one.
package machines

import (
	"context"
	"slices"
	"time"

	"albedo/cli/internal/attach"
	"albedo/cli/internal/attach/replica"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/mesh"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/tui/screens/pickers/folder/transfer"
	"albedo/cli/internal/tui/screens/pickers/sessions"

	tea "charm.land/bubbletea/v2"
)

// answerWithin bounds one machine's listing. Each is asked on its own, so a
// slow one holds back only its own rows.
const answerWithin = 30 * time.Second

// savedTurns is how many turns of a session one preview read brings.
const savedTurns = 16

// Directory is what the start screen knows of the paired machines. Without a
// source it lists none.
type Directory struct {
	source *attach.Machines
	conns  map[string]*daemon.Connection
	listed []sessions.Machine
	saved  []protocol.MeshReplica
	// listing dates the last request for the machines, and opening the last
	// one for a session on one of them.
	listing, opening int
}

type peersMsg struct {
	err    error
	peers  []mesh.Peer
	saved  []protocol.MeshReplica
	filter daemon.SessionFilter
	gen    int
	pins   bool
}

type sessionsMsg struct {
	err      error
	conn     *daemon.Connection
	id       string
	sessions []daemon.Session
	gen      int
}

// OpenedMsg is a machine's daemon reached for one of its sessions, or for a
// new one when Fresh.
type OpenedMsg struct {
	Name   string
	Result transfer.AttachmentResult
	gen    int
	Fresh  bool
}

func New(source *attach.Machines) Directory {
	return Directory{source: source, conns: map[string]*daemon.Connection{}}
}

// Load lists the machines, their sessions under filter, and the copies saved
// on this one, whose daemon is local.
func (d *Directory) Load(local *daemon.Connection, filter daemon.SessionFilter, pins bool) tea.Cmd {
	if d.source == nil {
		return nil
	}
	d.listing++
	gen, source := d.listing, d.source
	return func() tea.Msg {
		ctx, cancel := context.WithTimeout(context.Background(), answerWithin)
		defer cancel()
		peers, err := source.List(ctx)
		if err != nil || len(peers) == 0 {
			return peersMsg{gen: gen, err: err}
		}
		// Without the copies the machines that answer still list.
		saved, _ := daemon.Replicas(ctx, local)
		return peersMsg{gen: gen, peers: peers, saved: saved.Replicas, filter: filter, pins: pins}
	}
}

// Update takes the answers to Load into the list.
func (d *Directory) Update(list *sessions.Viewer, msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case peersMsg:
		return d.peersListed(list, msg), true
	case sessionsMsg:
		d.answered(list, msg)
		return list.PreviewCmd(), true
	}
	return nil, false
}

func (d *Directory) peersListed(list *sessions.Viewer, msg peersMsg) tea.Cmd {
	if msg.gen != d.listing {
		return nil
	}
	if msg.err != nil {
		list.SetProblem("Could not list your other computers: " + chrome.SingleLine(msg.err.Error()))
		return nil
	}
	known := d.listed
	d.listed, d.saved = nil, msg.saved
	var cmds []tea.Cmd
	for _, peer := range msg.peers {
		machine := sessions.Machine{ID: peer.ID, Name: peer.Name, Online: peer.Online}
		if !peer.Online {
			machine.Saved = d.savedFrom(peer.ID)
			delete(d.conns, peer.ID)
		} else {
			// Keep the last rows while it is asked again.
			if i := slices.IndexFunc(known, func(old sessions.Machine) bool { return old.ID == peer.ID }); i >= 0 {
				machine.Sessions = known[i].Sessions
			}
			cmds = append(cmds, d.ask(msg, peer.ID))
		}
		d.listed = append(d.listed, machine)
	}
	list.SetMachines(d.listed)
	return tea.Batch(append(cmds, list.PreviewCmd())...)
}

func (d *Directory) savedFrom(owner string) []protocol.MeshReplica {
	return slices.DeleteFunc(slices.Clone(d.saved), func(row protocol.MeshReplica) bool {
		return row.Owner != owner || !row.ReadOnly
	})
}

func (d *Directory) ask(asked peersMsg, id string) tea.Cmd {
	source, conn := d.source, d.conns[id]
	return func() tea.Msg {
		ctx, cancel := context.WithTimeout(context.Background(), answerWithin)
		defer cancel()
		var err error
		if conn == nil {
			if conn, err = source.Open(ctx, id); err != nil {
				return sessionsMsg{gen: asked.gen, id: id, err: err}
			}
		}
		rows, err := daemon.ListSessionsUnder(ctx, conn, asked.filter, asked.pins)
		return sessionsMsg{gen: asked.gen, id: id, conn: conn, sessions: rows, err: err}
	}
}

func (d *Directory) answered(list *sessions.Viewer, msg sessionsMsg) {
	i := slices.IndexFunc(d.listed, func(machine sessions.Machine) bool { return machine.ID == msg.id })
	if msg.gen != d.listing || i < 0 {
		return
	}
	machine := &d.listed[i]
	if msg.err == nil {
		d.conns[msg.id], machine.Sessions = msg.conn, msg.sessions
		list.SetMachines(d.listed)
		return
	}
	delete(d.conns, msg.id)
	machine.Online, machine.Sessions, machine.Saved = false, nil, d.savedFrom(msg.id)
	list.SetMachines(d.listed)
	if name := chrome.SingleLine(machine.Name); daemon.PeerUnavailable(msg.err) {
		list.SetStatus(name + " did not answer")
	} else {
		list.SetProblem("Could not list " + name + ": " + chrome.SingleLine(msg.err.Error()))
	}
}

// Preview reads a row's page from the machine it is on, or from the copy of it
// saved on this one.
func (d *Directory) Preview(local *daemon.Connection) sessions.PlaceReader {
	return func(place sessions.Place, id, older string) func() (*daemon.HistoryPage, error) {
		conn := d.conns[place.ID]
		return func() (*daemon.HistoryPage, error) {
			if place.Saved != nil {
				return replica.Page(context.Background(), local, *place.Saved, older, savedTurns)
			}
			return daemon.NewChatClient(conn, id).HistoryWindow(context.Background(), older, savedTurns)
		}
	}
}

// Open reaches the machine a chosen row names. It does nothing for a row that
// names none.
func (d *Directory) Open(local *daemon.Connection, list *sessions.Viewer, row string) tea.Cmd {
	session := row
	place, ok := list.PlaceOf(row)
	if machine, fresh := list.NewOn(row); fresh {
		place, session, ok = sessions.Place{ID: machine.ID, Name: machine.Name}, "", true
	}
	if !ok || place.Saved != nil || d.source == nil {
		return nil
	}
	d.opening++
	gen, source := d.opening, d.source
	list.SetStatus("opening " + chrome.SingleLine(place.Name) + "…")
	open := transfer.Attach(local, func(ctx context.Context, host, _ string) (*attach.Attachment, error) {
		conn, err := source.Open(ctx, place.ID)
		if err != nil {
			return nil, err
		}
		return &attach.Attachment{Host: host, Conn: conn}, nil
	}, transfer.AttachmentTarget{Host: "iroh://" + place.ID, Session: session})
	return func() tea.Msg {
		result, _ := open().(transfer.AttachmentResult)
		return OpenedMsg{Name: place.Name, Result: result, gen: gen, Fresh: session == ""}
	}
}

// Accept reports whether msg is the machine to show now. It closes one the
// user has left, and says in the list why another could not be opened.
func (d *Directory) Accept(list *sessions.Viewer, msg OpenedMsg, waiting bool) bool {
	switch {
	case msg.gen != d.opening || !waiting:
		msg.Result.Attachment.Close()
		return false
	case msg.Result.Err != nil:
		list.SetProblem("Could not open " + chrome.SingleLine(msg.Name) + ": " + chrome.SingleLine(msg.Result.Err.Error()))
		return false
	}
	list.SetStatus("")
	return true
}
