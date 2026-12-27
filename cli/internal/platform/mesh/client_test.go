// A test supervisor can coalesce the dial reply and the first stream bytes
// or exceed the line limit deliberately. Neither occurs on a healthy daemon.
package mesh_test

import (
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"albedo/cli/internal/platform/mesh"
	"albedo/cli/internal/testutil/testwire"
)

func TestDialKeepsBufferedBytesAndRejectsFailures(t *testing.T) {
	for _, tc := range []struct{ line, want string }{
		{"{\"ok\":true}\nfirst", "first"},
		{"{\"ok\":false,\"error\":\"revoked\"}\nfirst", ""},
		{strings.Repeat(" ", mesh.MaxLine) + "{\"ok\":true}\nfirst", ""},
	} {
		t.Run(tc.want, func(t *testing.T) {
			client := testwire.MeshControl(t, func(_ mesh.Request, c net.Conn) { _, _ = io.WriteString(c, tc.line) })
			peer := mesh.Target{Client: client, ID: testwire.PeerID}
			conn, err := peer.Dial(t.Context(), "tcp", "ignored")
			if tc.want == "" {
				if err == nil || conn != nil {
					t.Fatalf("invalid reply opened a stream: %v", err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = conn.Close() }()
			data, err := io.ReadAll(conn)
			if err != nil || string(data) != tc.want {
				t.Fatalf("got %q, %v", data, err)
			}
		})
	}
}

func TestSetupRejectsUnprotectedState(t *testing.T) {
	home := t.TempDir()
	client := mesh.Client{Home: home}
	if err := os.Chmod(home, 0o755); err != nil { //nolint:gosec // G302: the client must reject a public home directory
		t.Fatal(err)
	}
	if client.Enable(mesh.Setup{}) == nil {
		t.Fatal("made a mesh in a public home")
	}
	home = t.TempDir()
	client = mesh.Client{Home: home}
	elsewhere := t.TempDir()
	if err := os.Symlink(elsewhere, filepath.Join(home, "mesh")); err != nil {
		t.Fatal(err)
	}
	if client.Enable(mesh.Setup{}) == nil {
		t.Fatal("followed mesh symlink")
	}
}
