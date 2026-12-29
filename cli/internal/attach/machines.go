package attach

import (
	"context"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/mesh"
)

// Machines reaches the computers paired with this one.
type Machines struct {
	List func(ctx context.Context) ([]mesh.Peer, error)
	Open func(ctx context.Context, id string) (*daemon.Connection, error)
}

// PairedMachines lists nothing until this home links another computer, which
// can happen while a client is open.
func PairedMachines() *Machines {
	client := mesh.Client{Home: config.HomeDir()}
	return &Machines{
		List: func(ctx context.Context) ([]mesh.Peer, error) {
			if enabled, err := client.Enabled(); err != nil || !enabled {
				return nil, err
			}
			reply, err := client.Call(ctx, mesh.Request{Op: "machines"})
			return reply.Peers, err
		},
		Open: func(ctx context.Context, id string) (*daemon.Connection, error) {
			return daemon.AttachPeer(ctx, mesh.Target{Client: client, ID: id})
		},
	}
}

// Name is what this computer calls the machine id: its paired name, or the
// start of the id when it has none.
func (m *Machines) Name(ctx context.Context, id string) string {
	if peers, err := m.List(ctx); err == nil {
		for _, peer := range peers {
			if peer.ID == id {
				return peer.Name
			}
		}
	}
	return ShortID(id)
}

// ShortID is a machine ID cut to the length albedo machines compares by eye.
func ShortID(id string) string { return id[:min(len(id), 12)] }
