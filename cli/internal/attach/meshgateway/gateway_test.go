// A synthetic redirect tests which headers cross the proxy in both directions.
package meshgateway

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"albedo/cli/internal/testutil/testwire"
)

func TestPeerRecoveryRoutes(t *testing.T) {
	const saved = "server/mesh/replicas/" + testwire.PeerID + "/session"
	for _, test := range []struct {
		method, path string
		allow        bool
	}{
		{"GET", saved, true},
		{"GET", "server/mesh/replicas", true},
		{"PUT", "server/mesh/replication/session", true},
		{"POST", "server/mesh/handoff", true},
		{"GET", saved + "/extra", false},
		{"DELETE", saved, false},
		{"POST", "server/mesh/checkpoints/abc", false},
		{"GET", "server/mesh/replicas/invalid/session", false},
	} {
		if serverRoute(test.method, test.path) != test.allow {
			t.Errorf("unexpected routing for %s %s", test.method, test.path)
		}
	}
}

func TestPeerStreamPaths(t *testing.T) {
	r := httptest.NewRequestWithContext(t.Context(), http.MethodGet, "/", nil)
	r.Header.Set("Upgrade", "websocket")
	for _, route := range []string{"events", "terminals/abc", "extensions/browser/view/session/browser"} {
		if !peerAPI(r, route) {
			t.Errorf("refused stream %q", route)
		}
	}
	for _, route := range []string{"terminals/", "terminals/a/b", "extensions/browser/view/session", "server/iroh", "mesh/machines", "extensions/browser/view/s/b/x"} {
		if peerAPI(r, route) {
			t.Errorf("allowed stream %q", route)
		}
	}
}

func TestProxyFiltersHeaders(t *testing.T) {
	peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.RequestURI() != "/sessions?scope=roots" || r.Header.Get("If-None-Match") != "etag" {
			t.Errorf("lost route or condition: %+v", r)
		}
		for _, header := range []string{"Cookie", "Authorization", "Origin", "Referer", "X-Albedo-Iroh-Stream", "X-Internal"} {
			if r.Header.Get(header) != "" {
				t.Errorf("forwarded %s", header)
			}
		}
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Set-Cookie", "albedo_web=other")
		w.Header().Set("Location", "/api/sessions")
		w.WriteHeader(http.StatusTemporaryRedirect)
	}))
	t.Cleanup(peer.Close)
	testwire.MeshPeer(t, peer.Listener.Addr().String())
	const path = "/mesh/homes/" + testwire.PeerID + "/sessions"
	r := httptest.NewRequestWithContext(t.Context(), http.MethodGet, "/api"+path+"?scope=roots", nil)
	r.Header.Set("Cookie", "albedo_web=local")
	r.Header.Set("Origin", "http://127.0.0.1:4317")
	r.Header.Set("If-None-Match", "etag")
	for _, header := range []string{"Authorization", "Referer", "X-Albedo-Iroh-Stream", "X-Internal"} {
		r.Header.Set(header, "local")
	}
	response := httptest.NewRecorder()
	Forward(response, r, path, func(_ http.ResponseWriter, status int, code, detail string) {
		t.Errorf("%d %s: %s", status, code, detail)
	})
	if response.Code != http.StatusTemporaryRedirect {
		t.Fatalf("%d: %s", response.Code, response.Body)
	}
	for _, name := range []string{"Set-Cookie", "Location", "Access-Control-Allow-Origin"} {
		if response.Header().Get(name) != "" {
			t.Errorf("forwarded response %s", name)
		}
	}
}
