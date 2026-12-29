package transfer

import (
	"cmp"
	"context"
	"fmt"
	"time"

	"albedo/cli/internal/attach"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
)

// AttachmentTarget is where to attach. Without a Session the view opens on
// that daemon's own list.
type AttachmentTarget struct {
	Host, Home, Session, Transfer, Draft string
}

// AttachmentResult is an attach to a moved session's new daemon, opened or not.
type AttachmentResult struct {
	Err        error
	Attachment *attach.Attachment
	Settings   daemon.Settings
	Draft      string
	Home       string
	Host       string
	Session    daemon.Session
	Sessions   []daemon.Session
}

// attachDeadline bounds the whole attach: ssh, forward and first reads.
const attachDeadline = 60 * time.Second

// Attach forwards a port to host's daemon and reads what the attached
// view opens with. home is that daemon's albedo home there, read from the
// transfer when it is not known.
func Attach(conn *daemon.Connection, open func(context.Context, string, string) (*attach.Attachment, error), target AttachmentTarget) tea.Cmd {
	if open == nil {
		open = func(ctx context.Context, host, home string) (*attach.Attachment, error) {
			return attach.Open(ctx, host, home, attach.Options{})
		}
	}
	return func() tea.Msg {
		host, home, sessionID, transferID := target.Host, target.Home, target.Session, target.Transfer
		ctx, cancel := context.WithTimeout(context.Background(), attachDeadline)
		defer cancel()
		if home == "" && transferID != "" {
			if move, err := daemon.GetTransfer(ctx, conn, transferID); err == nil {
				home, sessionID = chrome.Text(move.TargetHome), cmp.Or(chrome.Text(move.TargetSessionID), sessionID)
			}
		}
		result := AttachmentResult{Host: host, Home: home, Draft: target.Draft}
		a, err := open(ctx, host, home)
		if err != nil {
			result.Err = err
			return result
		}
		if sessionID != "" {
			result.Session, err = daemon.GetSession(ctx, a.Conn, sessionID)
		}
		if err == nil {
			result.Sessions, err = daemon.ListSessions(ctx, a.Conn)
		}
		if err == nil {
			result.Settings, err = daemon.GetSettings(ctx, a.Conn)
		}
		if err != nil {
			a.Close()
			result.Err = fmt.Errorf("the daemon on %s answered, but: %w", host, err)
			return result
		}
		result.Attachment = a
		return result
	}
}
