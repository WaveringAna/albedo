package webui

import (
	"bufio"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"
)

// These cover the boundary that keeps the daemon token out of the browser;
// the e2e suites drive the daemon through the CLI and never load this page.

type fakeUpstream struct {
	snapshot  daemon.ConnectionSnapshot
	refreshes atomic.Int32
}

func (f *fakeUpstream) Snapshot() daemon.ConnectionSnapshot { return f.snapshot }
func (f *fakeUpstream) Follow(context.Context) error {
	f.refreshes.Add(1)
	return nil
}

func newServer(t *testing.T, daemonHandler http.HandlerFunc) (*Server, *fakeUpstream) {
	t.Helper()
	t.Setenv("ALBEDO_HOME", t.TempDir())
	dist := t.TempDir()
	if err := os.WriteFile(filepath.Join(dist, "index.html"), []byte("<!doctype html>"), 0o600); err != nil {
		t.Fatal(err)
	}
	upstream := &fakeUpstream{snapshot: daemon.ConnectionSnapshot{Token: "secret"}}
	if daemonHandler != nil {
		backend := httptest.NewServer(daemonHandler)
		t.Cleanup(backend.Close)
		upstream.snapshot.Port = backend.Listener.Addr().(*net.TCPAddr).Port
	}
	server, err := New(dist, upstream, NewAccess(), false)
	if err != nil {
		t.Fatal(err)
	}
	return server, upstream
}

func request(method, target, cookie string) *http.Request {
	r := httptest.NewRequestWithContext(context.Background(), method, "http://127.0.0.1:4317"+target, nil)
	if cookie != "" {
		r.Header.Add("Cookie", cookieName+"="+cookie)
	}
	return r
}

// refuseOrigins checks that the server answers each browser Origin on host
// with 403.
func refuseOrigins(t *testing.T, server *Server, host string, origins map[string]string) {
	t.Helper()
	for name, origin := range origins {
		t.Run(name, func(t *testing.T) {
			call := request(http.MethodPost, "/api/sessions", server.key)
			call.Host = host
			call.Header.Set("Origin", origin)
			response := httptest.NewRecorder()
			server.ServeHTTP(response, call)
			if response.Code != http.StatusForbidden {
				t.Errorf("Origin %q on Host %q answered %d, want 403", origin, host, response.Code)
			}
		})
	}
}

func TestLaunchKeyBecomesCookieAndUnlocksTheAPI(t *testing.T) {
	var forwarded *http.Request
	server, _ := newServer(t, func(w http.ResponseWriter, r *http.Request) {
		forwarded = r.Clone(r.Context())
		w.WriteHeader(http.StatusOK)
	})

	signIn := httptest.NewRecorder()
	server.ServeHTTP(signIn, request(http.MethodGet, "/?key="+server.key, ""))
	if signIn.Code != http.StatusSeeOther || signIn.Header().Get("Location") != "/" {
		t.Fatalf("sign-in answered %d to %q", signIn.Code, signIn.Header().Get("Location"))
	}
	cookies := signIn.Result().Cookies()
	if len(cookies) != 1 || cookies[0].Value != server.key || !cookies[0].HttpOnly || cookies[0].SameSite != http.SameSiteStrictMode {
		t.Fatalf("sign-in set %+v", cookies)
	}

	call := request(http.MethodGet, "/api/sessions?scope=roots", server.key)
	call.Header.Set("Origin", "http://127.0.0.1:4317")
	response := httptest.NewRecorder()
	server.ServeHTTP(response, call)
	if response.Code != http.StatusOK || forwarded == nil {
		t.Fatalf("api answered %d, forwarded %v", response.Code, forwarded != nil)
	}
	if forwarded.URL.Path != "/sessions" || forwarded.URL.RawQuery != "scope=roots" {
		t.Errorf("forwarded %s?%s", forwarded.URL.Path, forwarded.URL.RawQuery)
	}
	if forwarded.Header.Get("Authorization") != "Bearer secret" {
		t.Errorf("forwarded authorization %q", forwarded.Header.Get("Authorization"))
	}
	if forwarded.Header.Get("Origin") != "" || forwarded.Header.Get("Cookie") != "" {
		t.Errorf("forwarded browser headers: origin %q cookie %q", forwarded.Header.Get("Origin"), forwarded.Header.Get("Cookie"))
	}
}

func TestRefusesWithoutReachingTheDaemon(t *testing.T) {
	var reached atomic.Bool
	server, _ := newServer(t, func(http.ResponseWriter, *http.Request) { reached.Store(true) })

	crossOrigin := request(http.MethodPost, "/api/sessions", server.key)
	crossOrigin.Header.Set("Origin", "http://127.0.0.1:9999")
	rebound := request(http.MethodGet, "/api/sessions", server.key)
	rebound.Host = "evil.example:4317"

	for name, test := range map[string]struct {
		request *http.Request
		status  int
	}{
		"no cookie":    {request(http.MethodGet, "/api/sessions", ""), http.StatusUnauthorized},
		"wrong cookie": {request(http.MethodGet, "/api/sessions", "guess"), http.StatusUnauthorized},
		"wrong key":    {request(http.MethodGet, "/?key=guess", ""), http.StatusForbidden},
		"cross origin": {crossOrigin, http.StatusForbidden},
		"foreign host": {rebound, http.StatusMisdirectedRequest},
		"ACP socket": {
			request(http.MethodGet, "/api/extensions/proxy/v1/acp", server.key),
			http.StatusNotFound,
		},
		"pairing administration": {
			request(http.MethodPost, "/api/server/./iroh/invitations", server.key),
			http.StatusNotFound,
		},
	} {
		response := httptest.NewRecorder()
		server.ServeHTTP(response, test.request)
		if response.Code != test.status {
			t.Errorf("%s: status %d, want %d", name, response.Code, test.status)
		}
		if len(response.Result().Cookies()) != 0 {
			t.Errorf("%s: set a cookie", name)
		}
	}
	if reached.Load() {
		t.Fatal("a refused request reached the daemon")
	}
}

// Pairing is managed from the gateway's own page: its origin, with the marker
// the settings page sends. A gateway that asks for sign-in also needs the
// cookie; one that does not manages pairing like any other route.
func TestPairingAdministrationComesFromTheGatewaysOwnPage(t *testing.T) {
	var forwarded []string
	server, _ := newServer(t, func(w http.ResponseWriter, r *http.Request) {
		forwarded = append(forwarded, r.Method+" "+r.URL.Path)
		if r.Header.Get("Authorization") != "Bearer secret" {
			t.Errorf("upstream request %s %s without the daemon token", r.Method, r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{}`)
	})
	check := func(method, path, key, origin string, header bool, want int) {
		t.Helper()
		call := request(method, path, key)
		if header {
			call.Header.Set("X-Albedo-Pairing", "1")
		}
		if origin != "" {
			call.Header.Set("Origin", origin)
		}
		response := httptest.NewRecorder()
		server.ServeHTTP(response, call)
		if response.Code != want {
			t.Errorf("%s %s returned %d, want %d", method, path, response.Code, want)
		}
	}
	const browsers = "/api/server/iroh/browsers"
	check(http.MethodGet, browsers, "", "", true, http.StatusUnauthorized)
	check(http.MethodGet, browsers, server.key, "", false, http.StatusForbidden)
	check(http.MethodGet, browsers, server.key, "http://127.0.0.1:9999", true, http.StatusForbidden)
	check(http.MethodPost, "/api/server/iroh/ready", server.key, "", true, http.StatusNotFound)
	check(http.MethodGet, browsers, server.key, "", true, http.StatusOK)

	server.noAuth = true
	check(http.MethodGet, browsers, "", "", true, http.StatusOK)
	check(http.MethodGet, browsers, "", "", false, http.StatusForbidden)
	check(http.MethodGet, browsers, "", "http://127.0.0.1:9999", true, http.StatusForbidden)
	check(http.MethodGet, "/api/server//iroh/browsers", "", "", true, http.StatusNotFound)
	browser := browsers + "/" + strings.Repeat("ab", 32)
	const membership = "/api/server/mesh/membership"
	check(http.MethodGet, membership, "", "", false, http.StatusForbidden)
	check(http.MethodDelete, membership+"/machines/desk", "", "", true, http.StatusNotFound)
	for _, write := range []struct{ method, path string }{
		{http.MethodPost, "/api/server/iroh/invitations"},
		{http.MethodPatch, "/api/server/iroh"},
		{http.MethodDelete, browser},
		{http.MethodPost, membership + "/invitations"},
		{http.MethodPost, membership + "/join"},
		{http.MethodPost, membership + "/accept"},
		{http.MethodDelete, membership + "/machines/" + testwire.PeerID},
	} {
		check(write.method, write.path, "", "", false, http.StatusForbidden)
		check(write.method, write.path, "", "http://127.0.0.1:4317", true, http.StatusOK)
	}
	want := []string{
		"GET /server/iroh/browsers",
		"GET /server/iroh/browsers",
		"POST /server/iroh/invitations",
		"PATCH /server/iroh",
		"DELETE " + strings.TrimPrefix(browser, "/api"),
		"POST /server/mesh/membership/invitations",
		"POST /server/mesh/membership/join",
		"POST /server/mesh/membership/accept",
		"DELETE /server/mesh/membership/machines/" + testwire.PeerID,
	}
	if strings.Join(forwarded, "\n") != strings.Join(want, "\n") {
		t.Fatalf("the daemon received %q, want %q", forwarded, want)
	}
}

func TestUnauthenticatedGatewayKeepsItsAdmissionChecks(t *testing.T) {
	t.Setenv("ALBEDO_HOME", t.TempDir())
	dist := t.TempDir()
	if err := os.WriteFile(filepath.Join(dist, "index.html"), []byte("<!doctype html>"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(KeyPath(), []byte("invalid key"), 0o600); err != nil {
		t.Fatal(err)
	}
	var forwarded atomic.Int32
	backend := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		forwarded.Add(1)
		if got := r.Header.Get("Authorization"); got != "Bearer secret" {
			t.Errorf("forwarded authorization %q", got)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"items":[],"next":null}`)
	}))
	upstream := &fakeUpstream{snapshot: daemon.ConnectionSnapshot{
		Port: backend.Listener.Addr().(*net.TCPAddr).Port, Token: "secret",
	}}
	server, err := New(dist, upstream, NewAccess(), true)
	if err != nil {
		t.Fatal(err)
	}
	_, network, err := net.ParseCIDR("192.0.2.0/24")
	if err != nil {
		t.Fatal(err)
	}
	server.Share([]*net.IPNet{network}, []string{"192.0.2.5"})
	for _, check := range []struct {
		name, path, host, remote, origin string
		status                           int
	}{
		{"old link", "/?key=old", "192.0.2.5", "192.0.2.1:1234", "", http.StatusOK},
		{"allowed peer", "/api/sessions", "192.0.2.5", "192.0.2.1:1234", "http://192.0.2.5", http.StatusOK},
		{"foreign host", "/api/sessions", "evil.example", "192.0.2.1:1234", "", http.StatusMisdirectedRequest},
		{"foreign network", "/api/sessions", "192.0.2.5", "198.51.100.1:1234", "", http.StatusForbidden},
		{"foreign origin", "/api/sessions", "192.0.2.5", "192.0.2.1:1234", "http://evil.example", http.StatusForbidden},
		{"pairing administration", "/api/server/iroh/invitations", "192.0.2.5", "192.0.2.1:1234", "", http.StatusNotFound},
	} {
		t.Run(check.name, func(t *testing.T) {
			call := request(http.MethodGet, check.path, "")
			call.Host, call.RemoteAddr = check.host, check.remote
			if check.origin != "" {
				call.Header.Set("Origin", check.origin)
			}
			response := httptest.NewRecorder()
			server.ServeHTTP(response, call)
			if response.Code != check.status {
				t.Errorf("status %d, want %d", response.Code, check.status)
			}
			if response.Header().Get("Set-Cookie") != "" {
				t.Error("gateway set a sign-in cookie")
			}
		})
	}
	if got := forwarded.Load(); got != 1 {
		t.Errorf("%d requests reached the daemon, want 1", got)
	}
}

func TestNetworksReadAsCIDROrTrailingZeros(t *testing.T) {
	for text, want := range map[string]string{
		"10.0.0.0":       "10.0.0.0/8",
		"100.64.0.0":     "100.64.0.0/16",
		"192.168.1.0":    "192.168.1.0/24",
		"10.0.0.174":     "10.0.0.174/32",
		"100.64.0.0/10":  "100.64.0.0/10",
		"192.168.1.7/24": "192.168.1.0/24",
	} {
		network, err := ParseNetwork(text)
		if err != nil || network.String() != want {
			t.Errorf("%s read as %v (%v), want %s", text, network, err, want)
		}
	}
	for _, text := range []string{"", "lan", "fe80::1", "10.0.0"} {
		if _, err := ParseNetwork(text); err == nil {
			t.Errorf("%q was accepted", text)
		}
	}
}

// TestABareUnspecifiedAddressIsRefused pins that --allow 0.0.0.0 or :: does
// not open the listener to every client through the trailing-zeros shorthand:
// no client connects from the unspecified address, so the bare form is a
// mistake, and the error names the CIDR that does mean every client.
func TestABareUnspecifiedAddressIsRefused(t *testing.T) {
	for text, hint := range map[string]string{"0.0.0.0": "0.0.0.0/0", "::": "::/0", "0:0::0": "::/0", "::ffff:0.0.0.0": "0.0.0.0/0"} {
		network, err := ParseNetwork(text)
		if err == nil {
			t.Errorf("%q read as %v, want a refusal", text, network)
			continue
		}
		if !strings.Contains(err.Error(), hint) {
			t.Errorf("%q refused with %q, want it to suggest %s", text, err, hint)
		}
	}
	for _, text := range []string{"0.0.0.0/0", "::/0"} {
		if _, err := ParseNetwork(text); err != nil {
			t.Errorf("%q: %v", text, err)
		}
	}
}

// TestTrailingZerosNeverWidenPastTheGivenOctets checks the shorthand over
// seeded random addresses: the network holds the address, keeps every octet
// up to the last nonzero one, and is never the whole address space.
func TestTrailingZerosNeverWidenPastTheGivenOctets(t *testing.T) {
	state := uint64(0x9e3779b97f4a7c15)
	next := func() uint64 {
		state += 0x9e3779b97f4a7c15
		z := state
		z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9
		z = (z ^ (z >> 27)) * 0x94d049bb133111eb
		return z ^ (z >> 31)
	}
	for range 10000 {
		var octets [4]byte
		for i := range octets {
			if next()%3 > 0 {
				octets[i] = byte(next() & 0xff)
			}
		}
		ip := net.IPv4(octets[0], octets[1], octets[2], octets[3])
		network, err := ParseNetwork(ip.String())
		if ip.IsUnspecified() {
			if err == nil {
				t.Fatalf("%s read as %v, want a refusal", ip, network)
			}
			continue
		}
		if err != nil {
			t.Fatalf("%s: %v", ip, err)
		}
		ones, _ := network.Mask.Size()
		kept := 4
		for kept > 0 && octets[kept-1] == 0 {
			kept--
		}
		if !network.Contains(ip) || ones != 8*kept || ones == 0 {
			t.Fatalf("%s read as %v", ip, network)
		}
	}
}

func TestSharedNetworksStillNeedTheKey(t *testing.T) {
	server, _ := newServer(t, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusOK) })
	home, _ := ParseNetwork("10.0.0.0")
	if shared := server.Share([]*net.IPNet{home}, []string{"10.0.0.5", "100.64.0.5"}); len(shared) != 1 || shared[0] != "10.0.0.5" {
		t.Fatalf("shared %v", shared)
	}
	lan := func(target, cookie, from string) *http.Request {
		r := request(http.MethodGet, target, cookie)
		r.Host = "10.0.0.5:4317"
		r.RemoteAddr = from + ":50000"
		return r
	}
	outside := lan("/api/sessions", server.key, "10.0.0.9")
	outside.Host = "100.64.0.5:4317"

	for name, test := range map[string]struct {
		request *http.Request
		status  int
	}{
		"signed out":        {lan("/api/sessions", "", "10.0.0.9"), http.StatusUnauthorized},
		"sign in":           {lan("/?key="+server.key, "", "10.0.0.9"), http.StatusSeeOther},
		"signed in":         {lan("/api/sessions", server.key, "10.0.0.9"), http.StatusOK},
		"this machine":      {lan("/api/sessions", server.key, "127.0.0.1"), http.StatusOK},
		"other network":     {lan("/api/sessions", server.key, "192.168.1.4"), http.StatusForbidden},
		"address not given": {outside, http.StatusMisdirectedRequest},
	} {
		response := httptest.NewRecorder()
		server.ServeHTTP(response, test.request)
		if response.Code != test.status {
			t.Errorf("%s: status %d, want %d", name, response.Code, test.status)
		}
	}
}

func TestUnreachableDaemonIsRediscovered(t *testing.T) {
	server, upstream := newServer(t, nil)
	closed, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	upstream.snapshot.Port = closed.Addr().(*net.TCPAddr).Port
	_ = closed.Close()

	response := httptest.NewRecorder()
	server.ServeHTTP(response, request(http.MethodGet, "/api/sessions", server.key))
	if response.Code != http.StatusBadGateway || upstream.refreshes.Load() != 1 {
		t.Fatalf("status %d after %d refreshes", response.Code, upstream.refreshes.Load())
	}
}

// A daemon restarted from a newer checkout serves another API digest than this
// binary was built with. The proxy never decodes what it forwards, so it must
// follow the daemon to its new port anyway; refusing left it dialling the dead
// port with "connection refused" until albedo web itself was restarted.
func TestProxyFollowsADaemonRestartedWithAnotherContract(t *testing.T) {
	t.Setenv("ALBEDO_HOME", t.TempDir())
	dist := t.TempDir()
	if err := os.WriteFile(filepath.Join(dist, "index.html"), []byte("<!doctype html>"), 0o600); err != nil {
		t.Fatal(err)
	}
	restarted := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = io.WriteString(w, `{"instance_id":"b","protocol":5,"state":"ready","capabilities":{"durable_inputs":1,"session_replay":2,"collection_invalidation":1,"tool_progress":1},"build":"b","digest":"d","extensions":[],"notices":[],"api_digest":"`+strings.Repeat("0", 64)+`"}`)
			return
		}
		if r.Header.Get("Authorization") != "Bearer fresh" {
			t.Errorf("forwarded with %q", r.Header.Get("Authorization"))
		}
		_, _ = io.WriteString(w, `{"sessions":[]}`)
	}))
	t.Cleanup(restarted.Close)
	dead, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	gone := dead.Addr().(*net.TCPAddr).Port
	_ = dead.Close()
	fresh := daemon.ConnectionSnapshot{Port: restarted.Listener.Addr().(*net.TCPAddr).Port, Token: "fresh"}
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: gone, Token: "stale"}, func(context.Context) (daemon.ConnectionSnapshot, error) { return fresh, nil })
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	server, err := New(dist, conn, NewAccess(), false)
	if err != nil {
		t.Fatal(err)
	}

	first := httptest.NewRecorder()
	server.ServeHTTP(first, request(http.MethodGet, "/api/sessions", server.key))
	if first.Code != http.StatusBadGateway {
		t.Fatalf("request to the dead port answered %d", first.Code)
	}
	second := httptest.NewRecorder()
	server.ServeHTTP(second, request(http.MethodGet, "/api/sessions", server.key))
	if second.Code != http.StatusOK || conn.Port() != fresh.Port {
		t.Fatalf("after the restart: %d %s, proxy on port %d, daemon on %d", second.Code, second.Body, conn.Port(), fresh.Port)
	}
}

// When no restarted daemon is found, the answer says why instead of only
// repeating the dead port's dial error.
func TestUnreachableDaemonNamesWhyItWasNotFound(t *testing.T) {
	t.Setenv("ALBEDO_HOME", t.TempDir())
	dist := t.TempDir()
	if err := os.WriteFile(filepath.Join(dist, "index.html"), []byte("<!doctype html>"), 0o600); err != nil {
		t.Fatal(err)
	}
	dead, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	gone := dead.Addr().(*net.TCPAddr).Port
	_ = dead.Close()
	var rediscovered atomic.Int32
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: gone, Token: "stale"}, func(context.Context) (daemon.ConnectionSnapshot, error) {
		rediscovered.Add(1)
		return daemon.ConnectionSnapshot{}, errors.New("no daemon.json")
	})
	server, err := New(dist, conn, NewAccess(), false)
	if err != nil {
		t.Fatal(err)
	}
	response := httptest.NewRecorder()
	server.ServeHTTP(response, request(http.MethodGet, "/api/sessions", server.key))
	if code := errorCode(t, response); response.Code != http.StatusBadGateway || code != "daemon_unavailable" {
		t.Fatalf("answered %d with code %q", response.Code, code)
	}
	if rediscovered.Load() == 0 {
		t.Fatal("the gateway did not look for a restarted daemon")
	}
}

// errorCode is the code of a JSON error answer (writeError).
func errorCode(t *testing.T, response *httptest.ResponseRecorder) string {
	t.Helper()
	var body struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
		t.Fatalf("answer %q is not a JSON error: %v", response.Body, err)
	}
	return body.Error.Code
}

// The shell (index.html) must revalidate by its bytes: Nix gives every
// release's files the same epoch mtime, and two releases' pages can have equal
// sizes, so a date or size validator would keep an old page after an upgrade.
// For generated pairs of pages of equal length written with the same mtime, a
// request carrying the earlier page's ETag (strong or weak) and an old
// If-Modified-Since gets 304 only when the bytes are unchanged, and the new
// bytes otherwise; HEAD answers the same without a body. Hashed assets are
// immutable and may revalidate by date.
func TestTheShellRevalidatesByItsBytesAndAssetsAreImmutable(t *testing.T) {
	server, _ := newServer(t, nil)
	index := filepath.Join(server.dist, "index.html")
	if err := os.MkdirAll(filepath.Join(server.dist, "assets"), 0o700); err != nil {
		t.Fatal(err)
	}
	asset := filepath.Join(server.dist, "assets", "index-abc.js")
	if err := os.WriteFile(asset, []byte("1"), 0o600); err != nil {
		t.Fatal(err)
	}
	epoch := time.Unix(1, 0)
	_ = os.Chtimes(asset, epoch, epoch)
	const legacyDate = "Thu, 01 Jan 1970 00:00:01 GMT"
	serve := func(method, path string, headers map[string]string) *httptest.ResponseRecorder {
		call := request(method, path, server.key)
		for name, value := range headers {
			call.Header.Set(name, value)
		}
		response := httptest.NewRecorder()
		server.ServeHTTP(response, call)
		return response
	}
	write := func(page string) {
		if err := os.WriteFile(index, []byte(page), 0o600); err != nil {
			t.Fatal(err)
		}
		_ = os.Chtimes(index, epoch, epoch)
	}
	pages := []string{"<!doctype html><p>a</p>", "<!doctype html><p>b</p>", "<!doctype html><p>c</p>"}
	for _, before := range pages {
		for _, after := range pages {
			write(before)
			first := serve(http.MethodGet, "/", nil)
			write(after)
			for _, etag := range []string{first.Header().Get("ETag"), "W/" + first.Header().Get("ETag")} {
				for _, method := range []string{http.MethodGet, http.MethodHead} {
					response := serve(method, "/", map[string]string{"If-None-Match": etag, "If-Modified-Since": legacyDate})
					if response.Header().Get("Cache-Control") != "no-cache" || response.Header().Get("Last-Modified") != "" {
						t.Fatalf("shell headers %v", response.Header())
					}
					if before == after {
						if response.Code != http.StatusNotModified || response.Body.Len() != 0 {
							t.Fatalf("%s of an unchanged page with %s: %d", method, etag, response.Code)
						}
						continue
					}
					served := string(gatewayPage([]byte(after), ""))
					body := served
					if method == http.MethodHead {
						body = ""
					}
					if response.Code != http.StatusOK || response.Body.String() != body || response.Header().Get("Content-Length") != strconv.Itoa(len(served)) || response.Header().Get("ETag") == first.Header().Get("ETag") {
						t.Fatalf("%s of a changed page with %s: %d %q %v", method, etag, response.Code, response.Body.String(), response.Header())
					}
				}
			}
		}
	}
	if response := serve(http.MethodGet, "/assets/index-abc.js", nil); response.Code != http.StatusOK || response.Header().Get("Cache-Control") != "public, max-age=31536000, immutable" {
		t.Errorf("asset: %d with cache %q", response.Code, response.Header().Get("Cache-Control"))
	}
	if response := serve(http.MethodGet, "/assets/index-abc.js", map[string]string{"If-Modified-Since": legacyDate}); response.Code != http.StatusNotModified {
		t.Errorf("asset revalidation by date: %d", response.Code)
	}
	if err := os.Remove(index); err != nil {
		t.Fatal(err)
	}
	if response := serve(http.MethodGet, "/", nil); response.Code != http.StatusNotFound {
		t.Errorf("missing shell: %d", response.Code)
	}
}

func TestMissingBuildNamesTheFix(t *testing.T) {
	if _, err := New(t.TempDir(), &fakeUpstream{}, NewAccess(), false); err == nil {
		t.Fatal("an empty dist was accepted")
	}
}

func TestArtifactFrameBoundary(t *testing.T) {
	var got *http.Request
	server, _ := newServer(t, func(w http.ResponseWriter, r *http.Request) {
		got = r.Clone(r.Context())
		w.Header().Set("Content-Type", "text/html")
		// A copy from the daemon must not stand beside the frame's own.
		w.Header().Set("Access-Control-Allow-Origin", "https://elsewhere")
		_, _ = w.Write([]byte("<h1>ok</h1>"))
	})
	req := request(http.MethodGet, "/frame/id.key/1/index.html", "")
	req.Header.Set("Cookie", "albedo_web=bad")
	req.Header.Set("Origin", "https://elsewhere")
	req.Header.Set("Referer", "https://elsewhere/")
	response := httptest.NewRecorder()
	server.ServeHTTP(response, req)
	if response.Code != http.StatusOK || got == nil || got.URL.Path != "/extensions/artifacts/frame/id.key/1/index.html" {
		t.Fatalf("frame answered %d, request %+v", response.Code, got)
	}
	if got.Header.Get("Authorization") != "Bearer secret" || got.Header.Get("Cookie") != "" || got.Header.Get("Origin") != "" || got.Header.Get("Referer") != "" {
		t.Fatalf("browser headers crossed boundary: %+v", got.Header)
	}
	for key, want := range frameHeaders {
		if values := response.Header().Values(key); len(values) != 1 || values[0] != want {
			t.Errorf("%s = %q", key, values)
		}
	}
	for _, method := range []string{http.MethodPut, http.MethodDelete} {
		response = httptest.NewRecorder()
		server.ServeHTTP(response, request(method, "/frame/id.key/1/index.html", ""))
		if response.Code != http.StatusMethodNotAllowed {
			t.Errorf("%s answered %d", method, response.Code)
		}
	}
	response = httptest.NewRecorder()
	server.ServeHTTP(response, request(http.MethodPost, "/frame/id.key/1/index.html", ""))
	if response.Code != http.StatusMethodNotAllowed {
		t.Errorf("post file answered %d", response.Code)
	}
}

// The daemon resolves dot segments, so an aliased frame path must not reach
// it with the daemon token, plain or percent-encoded.
func TestFramePathAliasesStayOnTheArtifactRoute(t *testing.T) {
	var asked []string
	server, _ := newServer(t, func(w http.ResponseWriter, r *http.Request) {
		asked = append(asked, r.URL.EscapedPath())
	})
	for _, target := range []string{
		"/frame/../server/iroh/browsers",
		"/frame/id.key/../../../server/iroh/browsers",
		"/frame/%2e%2e/server/iroh/browsers",
		"/frame/id.key/%2E%2E/%2e%2e/%2e%2e/server/iroh/browsers",
		"/frame/id.key%2F..%2F..%2F..%2Fserver%2Firoh%2Fbrowsers",
		"/frame//server/iroh/browsers",
		"/frame/./x",
		"/frame/",
	} {
		for _, method := range []string{http.MethodGet, http.MethodPost} {
			response := httptest.NewRecorder()
			server.ServeHTTP(response, request(method, target+"/.albedo/state", ""))
			if response.Code != http.StatusNotFound {
				t.Errorf("%s %s/.albedo/state answered %d", method, target, response.Code)
			}
			response = httptest.NewRecorder()
			server.ServeHTTP(response, request(method, target, ""))
			if response.Code != http.StatusNotFound {
				t.Errorf("%s %s answered %d", method, target, response.Code)
			}
		}
	}
	if len(asked) != 0 {
		t.Fatalf("aliases reached the daemon: %v", asked)
	}
	server.ServeHTTP(httptest.NewRecorder(), request(http.MethodGet, "/frame/id.key/1/", ""))
	if len(asked) != 1 || asked[0] != "/extensions/artifacts/frame/id.key/1/" {
		t.Fatalf("a directory address forwarded as %v", asked)
	}
}

func TestTheClientPageRunsOnlyItsOwnScripts(t *testing.T) {
	server, _ := newServer(t, nil)
	inline := "document.documentElement.dataset.theme = 'dark';"
	page := "<!doctype html><script>" + inline + "</script><script type=\"module\" src=\"/assets/index.js\"></script>"
	if err := os.WriteFile(filepath.Join(server.dist, "index.html"), []byte(page), 0o600); err != nil {
		t.Fatal(err)
	}
	response := httptest.NewRecorder()
	server.ServeHTTP(response, request(http.MethodGet, "/", ""))
	policy := response.Header().Get("Content-Security-Policy")
	sum := sha256.Sum256([]byte(inline))
	directives := map[string]string{}
	for directive := range strings.SplitSeq(policy, ";") {
		name, sources, _ := strings.Cut(strings.TrimSpace(directive), " ")
		directives[name] = sources
	}
	if scripts := directives["script-src"]; scripts != "'self' 'wasm-unsafe-eval' 'sha256-"+base64.StdEncoding.EncodeToString(sum[:])+"'" {
		t.Fatalf("script-src is %q in %q", scripts, policy)
	}
	// The font picker fetches Bunny Fonts' list and files and registers the
	// bytes, so only connect-src names it and fonts load from nowhere else.
	if connect := directives["connect-src"]; connect != "'self' https://fonts.bunny.net" {
		t.Errorf("connect-src is %q in %q", connect, policy)
	}
	if fonts := directives["font-src"]; fonts != "'self' data:" {
		t.Errorf("font-src is %q in %q", fonts, policy)
	}
	for _, want := range []string{"object-src 'none'", "base-uri 'none'", "frame-ancestors 'self'"} {
		if !strings.Contains(policy, want) {
			t.Errorf("policy lacks %s: %q", want, policy)
		}
	}
}

func TestALatestTabForwardsItsChecksUncached(t *testing.T) {
	var asked []string
	server, _ := newServer(t, func(w http.ResponseWriter, r *http.Request) {
		asked = append(asked, r.URL.RequestURI())
		w.Header().Set("Cache-Control", "no-store")
		if r.URL.Path == "/extensions/artifacts/frame/id.key/latest" {
			w.Header().Set("Location", "latest/")
			w.WriteHeader(http.StatusFound)
			return
		}
		_, _ = w.Write([]byte(`{"version":2}`))
	})
	for _, target := range []string{"/frame/id.key/latest", "/frame/id.key/1/.albedo/version?after=1"} {
		response := httptest.NewRecorder()
		server.ServeHTTP(response, request(http.MethodGet, target, ""))
		if response.Header().Get("Cache-Control") != "no-store" || response.Header().Get("Content-Security-Policy") != frameHeaders["Content-Security-Policy"] {
			t.Errorf("%s answered %d with %v", target, response.Code, response.Header())
		}
		if target == "/frame/id.key/latest" && (response.Code != http.StatusFound || response.Header().Get("Location") != "latest/") {
			t.Errorf("the bare latest address redirected %d to %q", response.Code, response.Header().Get("Location"))
		}
	}
	if want := []string{"/extensions/artifacts/frame/id.key/latest", "/extensions/artifacts/frame/id.key/1/.albedo/version?after=1"}; strings.Join(asked, " ") != strings.Join(want, " ") {
		t.Fatalf("forwarded %v", asked)
	}
}

func TestATabPostsItsMessagesToTheArtifactsChat(t *testing.T) {
	var inputs []map[string]string
	var paths []string
	server, _ := newServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer secret" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/extensions/artifacts/items/art":
			_, _ = w.Write([]byte(`{"key":"right","title":"garden","session_id":"chat","session_deleted":false}`))
		case r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, "/sessions/chat/inputs/"):
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			inputs = append(inputs, body)
			paths = append(paths, r.URL.Path)
			w.WriteHeader(http.StatusAccepted)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})
	post := func(capability, body string) *httptest.ResponseRecorder {
		r := httptest.NewRequestWithContext(t.Context(), http.MethodPost, "http://127.0.0.1:4317/frame/"+capability+"/2/.albedo/message", strings.NewReader(body))
		response := httptest.NewRecorder()
		server.ServeHTTP(response, r)
		return response
	}

	if response := post("art.right", `{"text":"pick 3","gesture":true}`); response.Code != http.StatusNoContent {
		t.Fatalf("message answered %d: %s", response.Code, response.Body)
	}
	if len(inputs) != 1 || inputs[0]["kind"] != "message" || inputs[0]["text"] != "From the artifact “garden” (v2):\n\npick 3" {
		t.Fatalf("posted %v", inputs)
	}
	if id := strings.TrimPrefix(paths[0], "/sessions/chat/inputs/"); len(id) != 36 || id[14] != '7' {
		t.Errorf("input id %q is not a UUIDv7", id)
	}
	if response := post("art.wrong", `{"text":"pick 3","gesture":true}`); response.Code != http.StatusNotFound {
		t.Errorf("a wrong key answered %d", response.Code)
	}
	if response := post("art.right", `{"text":"  "}`); response.Code != http.StatusBadRequest {
		t.Errorf("an empty message answered %d", response.Code)
	}
	// The first message counts too, though it claimed a click.
	limit := readMessageLimit(t)
	for i := range limit.Messages - 1 {
		if response := post("art.right", `{"text":"tick"}`); response.Code != http.StatusNoContent {
			t.Fatalf("unprompted message %d answered %d", i, response.Code)
		}
	}
	held := post("art.right", `{"text":"tick"}`)
	if code := errorCode(t, held); held.Code != http.StatusTooManyRequests || code != "held" {
		t.Errorf("past the loop guard: %d with code %q", held.Code, code)
	}
	if response := post("art.right", `{"text":"a click","gesture":true}`); response.Code != http.StatusTooManyRequests {
		t.Errorf("a message that claims a click past the guard answered %d", response.Code)
	}
	if got := len(inputs); got != limit.Messages {
		t.Errorf("posted %d messages, want %d", got, limit.Messages)
	}
	for _, header := range []string{"Content-Security-Policy", "Access-Control-Allow-Origin"} {
		if held.Header().Get(header) == "" {
			t.Errorf("a refused message lacks %s", header)
		}
	}
}

// The guard admits the fixture's count of messages and holds the next until
// the first is a window old.
func TestTheMessageGuardOpensAfterItsWindow(t *testing.T) {
	limit := readMessageLimit(t)
	window := time.Duration(limit.WindowMS) * time.Millisecond
	var messages guard
	start := time.Unix(1_000_000, 0)
	for i := range limit.Messages {
		if reason := messages.admit("art", start); reason != "" {
			t.Fatalf("message %d was held", i)
		}
	}
	if messages.admit("art", start.Add(window-time.Millisecond)) == "" {
		t.Error("a message inside the window was admitted")
	}
	if reason := messages.admit("art", start.Add(window)); reason != "" {
		t.Error("a message a window later was held")
	}
}

// messageGuardLimit is test/fixtures/artifact-message-limit.json, which the
// in-app host's test reads too.
type messageGuardLimit struct {
	Messages int   `json:"messages"`
	WindowMS int64 `json:"window_ms"`
}

func readMessageLimit(t *testing.T) messageGuardLimit {
	t.Helper()
	data, err := os.ReadFile("../../../test/fixtures/artifact-message-limit.json")
	if err != nil {
		t.Fatal(err)
	}
	var limit messageGuardLimit
	if err := json.Unmarshal(data, &limit); err != nil || limit.Messages <= 0 || limit.WindowMS <= 0 {
		t.Fatalf("read the message limit %+v: %v", limit, err)
	}
	return limit
}

func TestMeshAccessAndIndex(t *testing.T) {
	server, _ := newServer(t, func(http.ResponseWriter, *http.Request) { t.Error("routed to local daemon") })
	const index = "/api/mesh/machines"
	const home = "/api/mesh/homes/" + testwire.PeerID
	serve := func(path, cookie, origin string) *httptest.ResponseRecorder {
		r := request(http.MethodGet, path, cookie)
		if origin != "" {
			r.Header.Set("Origin", origin)
		}
		response := httptest.NewRecorder()
		server.ServeHTTP(response, r)
		return response
	}
	if body := serve(index, server.key, "").Body.String(); !strings.Contains(body, `"peers":[]`) {
		t.Fatal(body)
	}
	testwire.MeshPeer(t, "")
	for _, path := range []string{index, home + "/sessions"} {
		if code := serve(path, "", "").Code; code != 401 {
			t.Fatalf("signed out: %d", code)
		}
		if code := serve(path, server.key, "http://other").Code; code != 403 {
			t.Fatalf("wrong origin: %d", code)
		}
	}
	for _, path := range []string{
		"/api/mesh/homes/alias/sessions", home + "/mesh/machines",
		home + "/server/iroh/browsers", home + "/sessions/../server",
	} {
		if code := serve(path, server.key, "").Code; code != 404 {
			t.Fatalf("%s: %d", path, code)
		}
	}
	body := serve(index, server.key, "").Body.String()
	if strings.Contains(body, "private") || strings.Contains(body, "pending") {
		t.Fatalf("leaked pending invite: %s", body)
	}
	if !strings.Contains(body, testwire.PeerID) {
		t.Fatalf("unexpected machine index %s", body)
	}
}

func TestWebSocketUpgradeKeepsTokenBehindProxy(t *testing.T) {
	checkUpgrade(t, false)
}

func TestMeshUpgradeSendsNoLocalCredentials(t *testing.T) {
	checkUpgrade(t, true)
}

func checkUpgrade(t *testing.T, peer bool) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	deadline, _ := ctx.Deadline()
	forwarded := make(chan *http.Request, 1)
	server, upstream := newServer(t, func(w http.ResponseWriter, r *http.Request) {
		forwarded <- r.Clone(r.Context())
		connection, buffered, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer func() { _ = connection.Close() }()
		if err := connection.SetDeadline(deadline); err != nil {
			t.Error(err)
			return
		}
		_, _ = buffered.WriteString("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n")
		if err := buffered.Flush(); err != nil {
			t.Error(err)
			return
		}
		// Echo bytes after the upgrade to exercise both halves of the tunnel.
		_, _ = io.Copy(connection, buffered)
	})
	proxy := httptest.NewServer(server)
	defer proxy.Close()
	connection, err := (&net.Dialer{}).DialContext(ctx, "tcp", proxy.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = connection.Close() }()
	if err = connection.SetDeadline(deadline); err != nil {
		t.Fatal(err)
	}
	path, auth := "/api/events", "Bearer secret"
	if peer {
		testwire.MeshPeer(t, Loopback(upstream.snapshot.Port).Host)
		path, auth = "/api/mesh/homes/"+testwire.PeerID+"/events", ""
	}
	call, err := http.NewRequestWithContext(ctx, http.MethodGet, proxy.URL+path, http.NoBody)
	if err != nil {
		t.Fatal(err)
	}
	call.Header.Add("Cookie", cookieName+"="+server.key)
	call.Header.Set("Origin", proxy.URL)
	call.Header.Set("Authorization", "Bearer browser-supplied")
	call.Header.Set("Referer", proxy.URL+"/")
	call.Header.Set("Connection", "Upgrade")
	call.Header.Set("Upgrade", "websocket")
	call.Header.Set("Sec-WebSocket-Version", "13")
	call.Header.Set("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ==")
	if err = call.Write(connection); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(connection)
	response, err := http.ReadResponse(reader, call)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = response.Body.Close() }()
	if response.StatusCode != http.StatusSwitchingProtocols || response.Header.Get("Upgrade") != "websocket" {
		t.Fatalf("upgrade answered %s with %v", response.Status, response.Header)
	}
	got := <-forwarded
	if got.URL.Path != "/events" || got.Header.Get("Authorization") != auth {
		t.Fatalf("upgrade forwarded %s with authorization %q", got.URL, got.Header.Get("Authorization"))
	}
	for _, header := range []string{"Origin", "Cookie", "Referer"} {
		if got.Header.Get(header) != "" {
			t.Errorf("forwarded browser %s: %q", header, got.Header.Get(header))
		}
	}
	if strings.Contains(response.Header.Get("Authorization"), "secret") || strings.Contains(response.Header.Get("Set-Cookie"), "secret") {
		t.Fatal("daemon token reached browser")
	}
	frame := []byte{0x81, 0x82, 1, 2, 3, 4, 'o' ^ 1, 'k' ^ 2}
	if _, err := connection.Write(frame); err != nil {
		t.Fatal(err)
	}
	echo := make([]byte, len(frame))
	if _, err := io.ReadFull(reader, echo); err != nil {
		t.Fatal(err)
	}
	if string(echo) != string(frame) {
		t.Fatalf("tunnel echoed %x, want %x", echo, frame)
	}
}

func TestTailnetNamesAreAnsweredAndServedOnlyWhenRunning(t *testing.T) {
	status := `{"BackendState":"Running","Self":{"DNSName":"Caladon.lan.klbr.net."}}`
	tailnet, ok := parseTailnet([]byte(status))
	if !ok || len(tailnet.Names) != 2 || tailnet.Names[0] != "caladon.lan.klbr.net" || tailnet.Names[1] != "caladon" {
		t.Fatalf("parsed %v, %v", tailnet, ok)
	}
	for _, down := range []string{`{"BackendState":"Stopped","Self":{"DNSName":"a.b."}}`, `{"BackendState":"Running","Self":{}}`, `nope`} {
		if _, ok := parseTailnet([]byte(down)); ok {
			t.Errorf("%s was taken as a tailnet", down)
		}
	}

	server, _ := newServer(t, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusOK) })
	server.Share([]*net.IPNet{TailscaleNetwork}, []string{"100.64.0.8"})
	server.Answer(tailnet.Names...)
	for host, status := range map[string]int{"Caladon:4317": http.StatusOK, "caladon.lan.klbr.net:4317": http.StatusOK, "evil.example:4317": http.StatusMisdirectedRequest} {
		call := request(http.MethodGet, "/api/sessions", server.key)
		call.Host, call.RemoteAddr = host, "100.64.0.3:5000"
		response := httptest.NewRecorder()
		server.ServeHTTP(response, call)
		if response.Code != status {
			t.Errorf("%s: status %d, want %d", host, response.Code, status)
		}
	}
}

// TestAnOriginFromAProxyThatTerminatesTLSIsAccepted pins the bug this guards:
// behind `tailscale serve`, or any proxy that terminates TLS while forwarding
// the name it serves, the page is https while this server speaks http, so an
// origin compared against "http://"+Host answered 403 to every POST from the
// page it had served.
func TestAnOriginFromAProxyThatTerminatesTLSIsAccepted(t *testing.T) {
	var reached atomic.Bool
	server, _ := newServer(t, func(http.ResponseWriter, *http.Request) { reached.Store(true) })
	server.Answer("albedo.example.ts.net")

	throughProxy := request(http.MethodPost, "/api/sessions", server.key)
	throughProxy.Host = "albedo.example.ts.net"
	throughProxy.Header.Set("Origin", "https://albedo.example.ts.net")

	response := httptest.NewRecorder()
	server.ServeHTTP(response, throughProxy)
	if response.Code != http.StatusOK || !reached.Load() {
		t.Fatalf("https origin through a proxy answered %d, reached %v", response.Code, reached.Load())
	}

	refuseOrigins(t, server, "albedo.example.ts.net", map[string]string{
		"another host":  "https://evil.example",
		"opaque origin": "null",
	})
}

// TestAPublishedOriginIsAnsweredAndAccepted pins the other half a proxy needs:
// --public-url names the page's origin, but a proxy may forward its own address
// as Host (nginx's default), so the published name must be answered as well as
// the public origin accepted beside the request host's own.
func TestAPublishedOriginIsAnsweredAndAccepted(t *testing.T) {
	var reached atomic.Bool
	server, _ := newServer(t, func(http.ResponseWriter, *http.Request) { reached.Store(true) })
	// The flag says the default port; the browser leaves it out.
	public, err := ParseOrigin("https://Albedo.Example.TS.net:443")
	if err != nil {
		t.Fatal(err)
	}
	server.Publish(public)

	// The last is a proxy that forwards the default port the browser left out.
	for _, host := range []string{"albedo.example.ts.net", "albedo.example.ts.net:443", "127.0.0.1:4317"} {
		t.Run(host, func(t *testing.T) {
			reached.Store(false)
			call := request(http.MethodPost, "/api/sessions", server.key)
			call.Host = host
			call.Header.Set("Origin", "https://albedo.example.ts.net")
			response := httptest.NewRecorder()
			server.ServeHTTP(response, call)
			if response.Code != http.StatusOK || !reached.Load() {
				t.Fatalf("Host %s: answered %d, reached %v", host, response.Code, reached.Load())
			}
		})
	}

	refuseOrigins(t, server, "127.0.0.1:4317", map[string]string{
		"another host":  "https://evil.example",
		"other scheme":  "http://albedo.example.ts.net:443",
		"opaque origin": "null",
	})

	// Unpublished, that origin is nobody's page: only the request host's own
	// origin passes, so a proxy that rewrites Host needs --public-url.
	server, _ = newServer(t, func(http.ResponseWriter, *http.Request) {})
	call := request(http.MethodPost, "/api/sessions", server.key)
	call.Header.Set("Origin", "https://albedo.example.ts.net")
	response := httptest.NewRecorder()
	server.ServeHTTP(response, call)
	if response.Code != http.StatusForbidden {
		t.Errorf("an unpublished origin answered %d, want 403", response.Code)
	}
	unpublishedHost := request(http.MethodGet, "/api/sessions", server.key)
	unpublishedHost.Host = "albedo.example.ts.net"
	response = httptest.NewRecorder()
	server.ServeHTTP(response, unpublishedHost)
	if response.Code != http.StatusMisdirectedRequest {
		t.Errorf("an unpublished name answered %d, want 421", response.Code)
	}
}

// TestTheSignInCookieIsSecureWhenTheBrowserIsOnHTTPS pins that the cookie,
// the persistent launch key, is marked Secure on every way an https page
// reaches this plain-http listener, so a later http request to that name
// cannot carry it, and that plain-http links still get a cookie they keep.
func TestTheSignInCookieIsSecureWhenTheBrowserIsOnHTTPS(t *testing.T) {
	for _, test := range []struct {
		name, public, host, forwardedProto string
		servedTLS, secure                  bool
	}{
		{name: "loopback http", host: "127.0.0.1:4317"},
		{name: "public https url", public: "https://albedo.example", host: "albedo.example", secure: true},
		{name: "tailnet https", public: "https://caladon.tail1234.ts.net", host: "caladon.tail1234.ts.net", secure: true},
		{name: "tls terminator forwarding its own address", public: "https://albedo.example", host: "127.0.0.1:4317", forwardedProto: "https", secure: true},
		{name: "direct http link beside a public https url", public: "https://albedo.example", host: "10.0.0.5:4317"},
		{name: "public http url", public: "http://albedo.example:8080", host: "albedo.example:8080", forwardedProto: "https"},
		{name: "tls served directly", host: "127.0.0.1:4317", servedTLS: true, secure: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			server, _ := newServer(t, func(http.ResponseWriter, *http.Request) {})
			server.Answer("10.0.0.5")
			if test.public != "" {
				public, err := ParseOrigin(test.public)
				if err != nil {
					t.Fatal(err)
				}
				server.Publish(public)
			}
			signIn := request(http.MethodGet, "/?key="+server.key, "")
			signIn.Host = test.host
			if test.forwardedProto != "" {
				signIn.Header.Set("X-Forwarded-Proto", test.forwardedProto)
			}
			if test.servedTLS {
				signIn.TLS = &tls.ConnectionState{}
			}
			response := httptest.NewRecorder()
			server.ServeHTTP(response, signIn)
			cookies := response.Result().Cookies()
			if response.Code != http.StatusSeeOther || len(cookies) != 1 {
				t.Fatalf("sign-in answered %d with %v", response.Code, response.Header().Values("Set-Cookie"))
			}
			if cookies[0].Secure != test.secure {
				t.Errorf("Set-Cookie: %s, want Secure %t", response.Header().Get("Set-Cookie"), test.secure)
			}
		})
	}
}

// TestAPublishedIPv6OriginMatchesTheBrowsersForm pins that a --public-url
// naming an IPv6 literal in any valid spelling matches what a browser sends:
// it writes the literal compressed and in lower case in both Host and Origin.
func TestAPublishedIPv6OriginMatchesTheBrowsersForm(t *testing.T) {
	for _, written := range []string{"http://[0:0::1]:8080", "http://[0000:0:0:0:0:0:0:0001]:8080", "http://[::1]:8080"} {
		t.Run(written, func(t *testing.T) {
			var reached atomic.Bool
			server, _ := newServer(t, func(http.ResponseWriter, *http.Request) { reached.Store(true) })
			public, err := ParseOrigin(written)
			if err != nil {
				t.Fatal(err)
			}
			if got := public.String(); got != "http://[::1]:8080" {
				t.Errorf("ParseOrigin(%q) = %q, want http://[::1]:8080", written, got)
			}
			server.Publish(public)
			call := request(http.MethodPost, "/api/sessions", server.key)
			call.Host = "[::1]:8080"
			call.Header.Set("Origin", "http://[::1]:8080")
			response := httptest.NewRecorder()
			server.ServeHTTP(response, call)
			if response.Code != http.StatusOK || !reached.Load() {
				t.Fatalf("answered %d, reached %v", response.Code, reached.Load())
			}
		})
	}
}

// The client decides between the gateway and pairing by a mark in the page
// (web/src/lib/pairing/mode.ts). Without it, the page `albedo web` serves would ask to
// be paired instead of opening the workspace.
func TestTheGatewayMarksThePageItServes(t *testing.T) {
	server, _ := newServer(t, nil)
	for name, page := range map[string]string{
		"with a head":    "<!doctype html><html><head><title>albedo</title></head><body></body></html>",
		"without a head": "<!DOCTYPE html>\n<title>albedo</title><script type=module src=/assets/a.js></script>",
	} {
		if err := os.WriteFile(filepath.Join(server.dist, "index.html"), []byte(page), 0o600); err != nil {
			t.Fatal(err)
		}
		response := httptest.NewRecorder()
		server.ServeHTTP(response, request(http.MethodGet, "/", server.key))
		if response.Code != http.StatusOK || !strings.Contains(response.Body.String(), gatewayMark) {
			t.Errorf("%s: GET / = %d without the gateway mark: %s", name, response.Code, response.Body)
		}
	}
}

// A link copied from a loopback page has to open on another device. A page
// opened from another host already has a good address.
func TestALoopbackPageLearnsWhereLinksPoint(t *testing.T) {
	server, _ := newServer(t, nil)
	server.Answer("::1", "albedo.example.ts.net")
	server.BindIdentity(os.Getpid(), "http://100.64.0.8:4317", nil)
	page := "<!doctype html><html><head><title>albedo</title></head></html>"
	if err := os.WriteFile(filepath.Join(server.dist, "index.html"), []byte(page), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, host := range []string{"127.0.0.1:4317", "localhost:4317", "[::1]:4317"} {
		call := request(http.MethodGet, "/", server.key)
		call.Host = host
		response := httptest.NewRecorder()
		server.ServeHTTP(response, call)
		if response.Code != http.StatusOK || !strings.Contains(response.Body.String(), `data-link-origin="http://100.64.0.8:4317"`) {
			t.Errorf("%s: GET / = %d without the link origin: %s", host, response.Code, response.Body)
		}
	}
	call := request(http.MethodGet, "/", server.key)
	call.Host = "albedo.example.ts.net:4317"
	response := httptest.NewRecorder()
	server.ServeHTTP(response, call)
	if response.Code != http.StatusOK || strings.Contains(response.Body.String(), "data-link-origin") {
		t.Errorf("another host: GET / = %d with a link origin: %s", response.Code, response.Body)
	}
}

func TestTheGatewayEscapesTheLinkOrigin(t *testing.T) {
	page := string(gatewayPage([]byte("<head></head>"), `http://a"b`))
	if !strings.Contains(page, `data-link-origin="http://a&#34;b"`) {
		t.Errorf("page = %s", page)
	}
}

// The file server answers an alias of / with index.html as it is on disk,
// without the mark, so `albedo web` would show the pairing screen.
func TestAliasesOfTheRootDoNotServeThePage(t *testing.T) {
	server, _ := newServer(t, nil)
	page := "<!doctype html><html><head><title>albedo</title></head></html>"
	if err := os.WriteFile(filepath.Join(server.dist, "index.html"), []byte(page), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, target := range []string{"//", "/%2F", "/./", "//index.html"} {
		response := httptest.NewRecorder()
		server.ServeHTTP(response, request(http.MethodGet, target, server.key))
		if strings.Contains(response.Body.String(), "<title>albedo</title>") {
			t.Errorf("GET %s = %d served the page", target, response.Code)
		}
	}
}

// A gateway without sign-in trusts loopback clients. A proxy in front that
// rewrites Host makes remote clients look local, so a request a proxy says it
// forwarded is refused until the proxy's address is named.
func TestAGatewayWithoutSignInRefusesProxiedRequests(t *testing.T) {
	var reached atomic.Int32
	server, _ := newServer(t, func(w http.ResponseWriter, r *http.Request) {
		reached.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{}`)
	})
	server.noAuth = true
	status := func(header string, values ...string) int {
		call := request(http.MethodGet, "/api/sessions", "")
		if len(values) == 0 {
			values = []string{"203.0.113.7"}
		}
		if header != "" {
			call.Header[http.CanonicalHeaderKey(header)] = values
		}
		response := httptest.NewRecorder()
		server.ServeHTTP(response, call)
		return response.Code
	}
	if got := status(""); got != http.StatusOK {
		t.Fatalf("a direct request returned %d", got)
	}
	for _, header := range []string{"Forwarded", "X-Forwarded-For", "X-Forwarded-Port", "X-Forwarded-Something", "X-Real-IP"} {
		if got := status(header); got != http.StatusForbidden {
			t.Errorf("a request with %s returned %d, want 403", header, got)
		}
	}
	if got := status("X-Forwarded-For", "", "203.0.113.7"); got != http.StatusForbidden {
		t.Errorf("a request whose first X-Forwarded-For is empty returned %d, want 403", got)
	}
	if got := status("X-Forwarded-Host", ""); got != http.StatusForbidden {
		t.Errorf("a request with an empty X-Forwarded-Host returned %d, want 403", got)
	}
	if got := reached.Load(); got != 1 {
		t.Fatalf("%d requests reached the daemon, want only the direct one", got)
	}
	// Naming the proxy's address is the supported setup, with or without sign-in.
	public, _ := url.Parse("https://albedo.example")
	server.public = public
	if got := status("X-Forwarded-For"); got == http.StatusForbidden {
		t.Fatalf("a proxied request was refused after the proxy's address was named")
	}
}

// A later albedo web signals the recorded process only after the listener
// proves it holds web.json's secret for that process. The gateway answers the
// proof on a sign-in gateway, before the name and network checks a local
// command might not pass, and only for the secret it was given.
func TestTheGatewayProvesItOwnsItsManifest(t *testing.T) {
	server, _ := newServer(t, nil)
	secret := server.BindIdentity(os.Getpid(), "", nil)
	listener := httptest.NewServer(server)
	t.Cleanup(listener.Close)
	manifest := Manifest{URL: listener.URL, PID: os.Getpid(), Secret: secret}
	if !ProveGateway(manifest) {
		t.Fatal("the gateway did not prove it owns its manifest")
	}
	for name, other := range map[string]Manifest{
		"another secret":  {URL: listener.URL, PID: os.Getpid(), Secret: NewGatewaySecret()},
		"another process": {URL: listener.URL, PID: os.Getpid() + 1, Secret: secret},
		"no secret":       {URL: listener.URL, PID: os.Getpid()},
	} {
		if ProveGateway(other) {
			t.Errorf("a manifest with %s was proved", name)
		}
	}
}

// The browser sends the sign-in cookie with an image that a page on another
// port of this host loads, and names no origin. What sends no Sec-Fetch-Site
// is judged by the sign-in and the origin alone.
func TestRefusesWhatAnotherOriginsPageLoads(t *testing.T) {
	var reached atomic.Int32
	server, _ := newServer(t, func(http.ResponseWriter, *http.Request) { reached.Add(1) })
	for _, noAuth := range []bool{false, true} {
		server.noAuth = noAuth
		for _, test := range []struct {
			site   string
			status int
		}{
			{"same-site", http.StatusForbidden},
			{"cross-site", http.StatusForbidden},
			{"same-origin", http.StatusOK},
			{"none", http.StatusOK},
			{"", http.StatusOK},
		} {
			reached.Store(0)
			call := request(http.MethodGet, "/api/sessions", server.key)
			if test.site != "" {
				call.Header.Set("Sec-Fetch-Site", test.site)
			}
			response := httptest.NewRecorder()
			server.ServeHTTP(response, call)
			if response.Code != test.status || (reached.Load() == 1) != (test.status == http.StatusOK) {
				t.Errorf("Sec-Fetch-Site %q without sign-in %v: status %d, reached the daemon %d times", test.site, noAuth, response.Code, reached.Load())
			}
		}
	}
}

// A page on another port of this host can set a cookie of the sign-in's name on
// a longer path, which the browser then sends first.
func TestAPlantedCookieDoesNotSignTheBrowserOut(t *testing.T) {
	server, _ := newServer(t, func(http.ResponseWriter, *http.Request) {})
	call := request(http.MethodGet, "/api/sessions", "")
	call.Header.Set("Cookie", cookieName+"=junk; "+cookieName+"="+server.key)
	response := httptest.NewRecorder()
	server.ServeHTTP(response, call)
	if response.Code != http.StatusOK {
		t.Errorf("status %d", response.Code)
	}
}
