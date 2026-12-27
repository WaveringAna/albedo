package testwire

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"albedo/cli/internal/platform/mesh"
)

const PeerID = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

// MeshControl serves one control command per connection.
func MeshControl[T any](t *testing.T, handle func(T, net.Conn)) mesh.Client {
	t.Helper()
	//nolint:usetesting // t.TempDir can exceed the Unix socket path limit.
	dir, err := os.MkdirTemp("/tmp", "albedo-mesh-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	t.Setenv("ALBEDO_HOME", dir)
	client := mesh.Client{Home: dir}
	if err = client.Enable(mesh.Setup{Name: "local", Relay: "local"}); err != nil {
		t.Fatal(err)
	}
	listener, err := (&net.ListenConfig{}).Listen(t.Context(), "unix", filepath.Join(dir, "mesh", "control.sock"))
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			conn, acceptErr := listener.Accept()
			if acceptErr != nil {
				return
			}
			_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
			line, readErr := bufio.NewReader(conn).ReadBytes('\n')
			var req T
			if readErr != nil || json.Unmarshal(line, &req) != nil {
				t.Errorf("invalid control command: %q %v", line, readErr)
			} else {
				handle(req, conn)
			}
			_ = conn.Close()
		}
	}()
	t.Cleanup(func() { _ = listener.Close(); <-done })
	return client
}

// MeshPeer forwards dials to the test daemon, rejecting aliases after resolution.
func MeshPeer(t *testing.T, address string) {
	t.Helper()
	MeshControl(t, func(req mesh.Request, conn net.Conn) {
		if req.Op == "machines" {
			_, _ = fmt.Fprintf(conn, `{"ok":true,"self":{"id":"%064d","name":"local"},"peers":[{"name":"box","id":"%s","online":true}],"pending":[{"name":"pending","code":"private"}]}`+"\n", 0, PeerID)
			return
		}
		if req != (mesh.Request{Op: "dial", Name: PeerID, Service: "api"}) {
			t.Errorf("unexpected dial %+v", req)
			return
		}
		target, err := (&net.Dialer{}).DialContext(t.Context(), "tcp", address)
		if err != nil {
			t.Error(err)
			return
		}
		_ = target.SetDeadline(time.Now().Add(10 * time.Second))
		_, _ = io.WriteString(conn, "{\"ok\":true}\n")
		done := make(chan struct{})
		go func() {
			_, _ = io.Copy(target, conn)
			_ = target.Close()
			close(done)
		}()
		_, _ = io.Copy(conn, target)
		_ = conn.Close()
		<-done
	})
}
