package replica

import (
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/testwire"
)

// Paging back through a copy must read every turn once: a row lost or repeated
// between pages would show a conversation that never happened.
func TestPagesCoverTheCopyWithoutOverlap(t *testing.T) {
	const items, session = 90, "019c1234-5678-7000-8000-000000000001"
	saved := protocol.MeshReplica{Session: session, Owner: testwire.PeerID, ReadOnly: true, SyncedAt: 1, HighWater: items, Count: new(int64(items))}
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		offset, _ := strconv.Atoi(r.URL.Query().Get("offset"))
		var rows []string
		for i := offset; i < min(items, offset+20); i++ {
			kind := "assistant"
			if i%2 == 0 {
				kind = "user"
			}
			rows = append(rows, fmt.Sprintf(`{"id":"%d","position":%d,"kind":%q,"content":[{"kind":"text","text":"row %d"}]}`, i, i+1, kind, i))
		}
		page := map[string]any{"session": saved.Session, "owner": saved.Owner, "read_only": true, "name": "", "synced_at": 1, "high_water": items, "count": items, "next": nil, "items": json.RawMessage("[" + strings.Join(rows, ",") + "]")}
		if next := offset + len(rows); next < items {
			page["next"] = next
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(page)
	}))
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	var asked []string
	for older := ""; ; {
		page, err := Page(t.Context(), conn, saved, older, 16)
		if err != nil {
			t.Fatal(err)
		}
		var users []string
		for _, event := range page.Events {
			if event.Type == "user" {
				users = append(users, event.Text)
			}
		}
		asked = slices.Concat(users, asked)
		if older = page.Older; older == "" {
			break
		}
	}
	if len(asked) != items/2 || asked[0] != "row 0" || asked[len(asked)-1] != "row 88" {
		t.Fatalf("read %d turns: %v", len(asked), asked)
	}
}
