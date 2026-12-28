package transfer

import (
	"cmp"
	"context"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/tui/screens/pickers/folder"
)

// cdPreflightMsg is the daemon's answer to whether the session can move to
// target, the folder as the daemon named it.
type cdPreflightMsg struct {
	Err       error
	Preflight daemon.TransferPreflight
	Target    string
	Gen       int64
}

type AnimationTick struct{ generation int64 }

type cdPollMsg struct{ Gen int64 }

// cdMoveMsg is the move as the daemon last reported it.
type cdMoveMsg struct {
	Err  error
	Move daemon.Move
	Gen  int64
}

// cdFinishedMsg is the move after an attempt to finish it.
type cdFinishedMsg struct {
	Err  error
	Move daemon.Move
	Gen  int64
}

// Open starts checking a destination before the user decides what to move.
func Open(conn *daemon.Connection, id, target string, retry *folder.Retry) (*Question, tea.Cmd) {
	q := newCDQuestion(id, target, retry)
	gen := q.gen
	cmd := func() tea.Msg {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		resolved := target
		if host, path := daemon.SplitLocation(target); host == "" || !strings.HasPrefix(path, "/") {
			list, err := daemon.ListFolders(ctx, conn, target)
			if err != nil {
				return cdPreflightMsg{Gen: gen, Target: target, Err: err}
			}
			resolved = list.Path
			if h, _ := daemon.SplitLocation(resolved); h == "" {
				h, _, _ = folder.SplitHost(target)
				resolved = h + ":" + list.Path
			}
		}
		preflight, err := daemon.PreflightTransfer(ctx, conn, id, resolved)
		return cdPreflightMsg{Gen: gen, Target: resolved, Preflight: preflight, Err: err}
	}
	return q, tea.Batch(cmd, tick(gen))
}

// Reopen re-reads a move awaiting its checklist.
func Reopen(conn *daemon.Connection, id string, pending *daemon.SessionMovePending) (*Question, tea.Cmd) {
	q := newChecklistQuestion(id, pending)
	return q, tea.Batch(q.readMove(conn), tick(q.gen))
}

func tick(gen int64) tea.Cmd {
	return tea.Tick(chrome.FaceInterval, func(time.Time) tea.Msg { return AnimationTick{generation: gen} })
}

func (q *Question) startMove(conn *daemon.Connection) tea.Cmd {
	resume, err := q.start()
	if err != nil {
		return nil
	}
	if resume {
		return tea.Batch(q.readMove(conn), tick(q.gen))
	}
	session, target, gen, id, profiles := q.sessionID, q.target, q.gen, q.transferID, q.profiles
	return tea.Batch(func() tea.Msg {
		move, err := daemon.MoveToDaemon(context.Background(), conn, session, id, target, profiles)
		return cdMoveMsg{Gen: gen, Move: move, Err: err}
	}, tick(gen))
}

func (q *Question) readMove(conn *daemon.Connection) tea.Cmd {
	id, gen := q.transferID, q.gen
	return func() tea.Msg {
		move, err := daemon.GetTransfer(context.Background(), conn, id)
		return cdMoveMsg{Gen: gen, Move: move, Err: err}
	}
}

func (q *Question) finishMove(conn *daemon.Connection) tea.Cmd {
	q.startFinishing()
	id, gen := q.transferID, q.gen
	return tea.Batch(func() tea.Msg {
		move, err := daemon.FinishTransfer(context.Background(), conn, id)
		return cdFinishedMsg{Gen: gen, Move: move, Err: err}
	}, tick(gen))
}

// Close releases the modal; Hide keeps the move running in the background.
type (
	Close struct{}
	Hide  struct{}
)

// KernelMove requests moving only the session kernel.
type KernelMove struct {
	Session, Target string
	Retry           *folder.Retry
}

// Checklist asks the workspace to persist the pending transfer on its session.
type Checklist struct {
	Session string
	Pending daemon.SessionMovePending
}

// Arrival names the active session on the destination daemon.
type Arrival struct {
	Session, Transfer, Target, Host, Home, Destination string
	Retry                                              *folder.Retry
}

// Handle updates the question and returns a workspace action when the result
// changes a session or needs to replace the active screen.
func (q *Question) Handle(conn *daemon.Connection, msg tea.Msg) (tea.Cmd, tea.Msg, bool) {
	switch msg := msg.(type) {
	case cdPreflightMsg:
		q.acceptPreflight(msg)
		return nil, nil, true
	case AnimationTick:
		if q.advanceFrame(msg.generation) {
			return tick(q.gen), nil, true
		}
		return nil, nil, true
	case cdPollMsg:
		if q.accepts(msg.Gen, cdMoving) {
			return q.readMove(conn), nil, true
		}
		return nil, nil, true
	case cdMoveMsg:
		if q.accepts(msg.Gen, cdMoving) {
			cmd, action := q.moveProgressed(msg.Move, msg.Err)
			return cmd, action, true
		}
		return nil, nil, true
	case cdFinishedMsg:
		if q.accepts(msg.Gen, cdFinishing) && q.finishResult(msg.Err) {
			cmd, action := q.moveProgressed(msg.Move, nil)
			return cmd, action, true
		}
		return nil, nil, true
	}
	return q.handleInput(conn, msg)
}

func (q *Question) handleInput(conn *daemon.Connection, msg tea.Msg) (tea.Cmd, tea.Msg, bool) {
	choice, handled := q.input(msg)
	if !handled {
		return nil, nil, false
	}
	switch choice {
	case cdClose, cdLater:
		return nil, Close{}, true
	case cdHide:
		return nil, Hide{}, true
	case cdChooseNo:
		return nil, KernelMove{Session: q.sessionID, Target: q.target, Retry: q.retry}, true
	case cdChooseYes:
		return q.startMove(conn), nil, true
	case cdFinish:
		return q.finishMove(conn), nil, true
	case cdNothing:
	}
	return nil, nil, true
}

func (q *Question) moveProgressed(move daemon.Move, err error) (tea.Cmd, tea.Msg) {
	q.progressed(move, err)
	if err != nil {
		return nil, nil
	}
	switch move.State {
	case "checklist":
		return nil, Checklist{Session: q.sessionID, Pending: daemon.SessionMovePending{TransferID: q.transferID, Host: q.host()}}
	case "failed":
		return nil, nil
	case "active":
		home := chrome.Text(move.TargetHome)
		if home == "" && q.preflight != nil {
			home = chrome.Text(q.preflight.TargetDaemon.Home)
		}
		return nil, Arrival{Session: q.sessionID, Transfer: q.transferID, Target: q.target, Host: q.host(), Home: home, Destination: cmp.Or(chrome.Text(move.TargetSessionID), q.sessionID), Retry: q.retry}
	}
	gen := q.gen
	return tea.Tick(500*time.Millisecond, func(time.Time) tea.Msg { return cdPollMsg{Gen: gen} }), nil
}

// LostState describes the data the destination could not restore.
func (q *Question) LostState() []string {
	if q == nil {
		return nil
	}
	return q.move.Lost
}
