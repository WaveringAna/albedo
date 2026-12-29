package meshcmd

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/attach/replica"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

func (route *Route) SavedSessions(ctx context.Context, failure error) ([]protocol.MeshReplica, error) {
	if route == nil || route.Owner == "" || ctx.Err() != nil {
		return nil, failure
	}
	if !daemon.PeerUnavailable(failure) {
		return nil, failure
	}
	result, err := daemon.Replicas(ctx, route.Local)
	if err != nil {
		return nil, errors.Join(failure, err)
	}
	saved := slices.DeleteFunc(result.Replicas, func(row protocol.MeshReplica) bool {
		return row.Owner != route.Owner || !row.ReadOnly
	})
	if len(saved) == 0 {
		return nil, fmt.Errorf("no saved sessions from %s: %w", route.Owner, failure)
	}
	return saved, nil
}

type SavedRead struct {
	protocol.MeshReplica

	Events []daemon.StreamEvent `json:"events"`
}

func (route *Route) SavedTurns(ctx context.Context, failure error, prefix string, turns int) (SavedRead, error) {
	copies, err := route.SavedSessions(ctx, failure)
	if err != nil {
		return SavedRead{}, err
	}
	matches := slices.DeleteFunc(copies, func(row protocol.MeshReplica) bool { return !strings.HasPrefix(row.Session, prefix) })
	if len(matches) != 1 || prefix == "" {
		return SavedRead{}, fmt.Errorf("%s unreachable; %d saved sessions match %q; use a full saved session ID", route.Owner, len(matches), prefix)
	}
	row := matches[0]
	events, _, err := replica.Turns(ctx, route.Local, row, -1, turns)
	return SavedRead{row, events}, err
}
