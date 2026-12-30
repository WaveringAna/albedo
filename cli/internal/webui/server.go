// Package webui serves the browser client in web/dist and forwards its API
// calls to the daemon. The daemon token stays in this process: the browser
// normally signs in with a launch key it trades for a cookie. The proxy adds
// the daemon token to each request it forwards.
package webui

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"albedo/cli/internal/attach/meshgateway"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/mesh"
)

const cookieName = "albedo_web"

// Upstream is the daemon endpoint the proxy forwards to. *daemon.Connection
// implements it; Follow finds a restarted daemon whatever API it serves, since
// the proxy passes bytes through and the browser client comes from web/dist,
// built with the daemon rather than with this binary.
type Upstream interface {
	Snapshot() daemon.ConnectionSnapshot
	Follow(context.Context) error
}

type Server struct {
	*Access

	// identity answers IdentityPath; nil answers nothing.
	identity *Identity
	proxy    *httputil.ReverseProxy
	frames   *httputil.ReverseProxy
	upstream Upstream
	static   http.Handler
	dist     string
	key      string
	messages guard
	noAuth   bool
	// linkOrigin is where links that leave the app point when the page was
	// opened on loopback.
	linkOrigin string
}

func KeyPath() string { return filepath.Join(config.HomeDir(), "web-key") }

// New checks the built client and loads the private sign-in key when required.
func New(dist string, upstream Upstream, access *Access, noAuth bool) (*Server, error) {
	if _, err := os.Stat(filepath.Join(dist, "index.html")); err != nil {
		return nil, fmt.Errorf("the web client is not built (%s has no index.html); run npm ci && npm run build in web/", dist)
	}
	s := &Server{dist: dist, noAuth: noAuth, Access: access, upstream: upstream, static: http.FileServer(http.Dir(dist))}
	if !noAuth {
		key, err := loadSignInKey()
		if err != nil {
			return nil, err
		}
		s.key = key
	}
	s.proxy = &httputil.ReverseProxy{
		Rewrite:        s.rewrite,
		FlushInterval:  -1, // a streamed body reaches the page as it is written
		ModifyResponse: s.observe,
		ErrorHandler:   s.unreachable,
	}
	s.frames = &httputil.ReverseProxy{Rewrite: s.rewriteFrame, FlushInterval: -1, ModifyResponse: s.observeFrame, ErrorHandler: s.unreachable}
	return s, nil
}

func loadSignInKey() (string, error) {
	raw := make([]byte, 24)
	rand.Read(raw) // ends the process rather than return an error
	key := hex.EncodeToString(raw)
	file, err := os.OpenFile(KeyPath(), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err == nil {
		_, err = file.WriteString(key)
		if err = errors.Join(err, file.Close()); err != nil {
			return "", err
		}
	} else {
		if !errors.Is(err, os.ErrExist) {
			return "", err
		}
		data, err := os.ReadFile(KeyPath())
		if err != nil {
			return "", err
		}
		key = string(data)
		if _, err := hex.DecodeString(key); err != nil || len(key) != 48 {
			return "", fmt.Errorf("invalid web sign-in key in %s", KeyPath())
		}
	}
	return key, nil
}

// BindIdentity configures proof and shutdown for this gateway before it serves,
// and origin as where links that leave the app point when the page was opened
// on loopback. It returns the secret to include in the gateway manifest.
func (s *Server) BindIdentity(pid int, origin string, stop func()) string {
	secret := NewGatewaySecret()
	s.identity = &Identity{Secret: secret, PID: pid, Stop: stop}
	s.linkOrigin = origin
	return secret
}

// Key returns the sign-in key for launch links, or an empty string when sign-in
// is disabled.
func (s *Server) Key() string { return s.key }

func (s *Server) allowRequest(w http.ResponseWriter, r *http.Request) bool {
	if !s.allowed(r.Host) {
		http.Error(w, "albedo web does not answer on this name", http.StatusMisdirectedRequest)
		return false
	}
	if !s.client(r.RemoteAddr) {
		http.Error(w, "albedo web does not serve this network; allow it with --allow", http.StatusForbidden)
		return false
	}
	if s.noAuth && s.public == nil && forwarded(r) {
		http.Error(w, "albedo web is open without sign-in for this computer only, and this request came through a proxy; restart it with --public-url <the proxy's address>", http.StatusForbidden)
		return false
	}
	return true
}

func (s *Server) serveIndex(w http.ResponseWriter, r *http.Request) {
	page, err := os.ReadFile(filepath.Join(s.dist, "index.html"))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			http.NotFound(w, r)
		} else {
			http.Error(w, "could not read the web client", http.StatusInternalServerError)
		}
		return
	}
	linkOrigin := ""
	if loopbackHost(r.Host) {
		linkOrigin = s.linkOrigin
	}
	page = gatewayPage(page, linkOrigin)
	// Packaged files share an epoch mtime across releases. Validate the
	// shell's bytes, never that date, including old date-only requests.
	w.Header().Set("ETag", fmt.Sprintf(`"%x"`, sha256.Sum256(page)))
	w.Header().Set("Content-Security-Policy", appPolicy(page))
	http.ServeContent(w, r, "index.html", time.Time{}, bytes.NewReader(page))
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// The proof reveals nothing to a caller without the manifest's secret, so
	// it is answered before the name, network and sign-in checks that a
	// local command reaching the recorded URL might not pass.
	if r.URL.Path == IdentityPath {
		s.identity.ServeHTTP(w, r)
		return
	}
	// Every answer on the frame route is sandboxed, refusals included.
	if strings.HasPrefix(r.URL.Path, "/frame/") {
		for name, value := range frameHeaders {
			w.Header().Set(name, value)
		}
	}
	if !s.allowRequest(w, r) {
		return
	}
	if key := r.URL.Query().Get("key"); !s.noAuth && key != "" && r.URL.Path == "/" {
		s.signIn(w, r, key)
		return
	}
	if strings.HasPrefix(r.URL.Path, "/frame/") {
		s.frame(w, r)
		return
	}
	if r.URL.Path == "/api" || strings.HasPrefix(r.URL.Path, "/api/") {
		s.forward(w, r)
		return
	}
	// The static bridge receives the artifact through a private message port.
	// Serve this one directory index without accepting aliases of the app shell.
	if r.URL.Path == "/artifact-frame/" {
		w.Header().Set("Content-Security-Policy", frameHeaders["Content-Security-Policy"]+"; frame-ancestors 'self'")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		s.static.ServeHTTP(w, r)
		return
	}
	if strings.HasPrefix(r.URL.Path, "/assets/") {
		w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
	} else {
		w.Header().Set("Cache-Control", "no-cache")
	}
	if r.URL.Path == "/" {
		s.serveIndex(w, r)
		return
	}
	// An alias of / such as // would reach the file server, which serves
	// index.html without the gateway mark or its policy.
	if path.Clean(r.URL.Path) != r.URL.Path {
		http.NotFound(w, r)
		return
	}
	s.static.ServeHTTP(w, r)
}

func (s *Server) signIn(w http.ResponseWriter, r *http.Request, key string) {
	if !s.validKey(key) {
		http.Error(w, "this launch link is from another albedo web; open the link it printed", http.StatusForbidden)
		return
	}
	// The key outlives restarts, so the cookie outlives the browser session:
	// 400 days is the longest a browser keeps one. --new-link revokes it.
	// Secure over https, so a plain-http request to the same name never
	// carries it; a browser refuses a Secure cookie from a plain-http page.
	http.SetCookie(w, &http.Cookie{Name: cookieName, Value: s.key, Path: "/", MaxAge: 400 * 24 * 60 * 60, HttpOnly: true, Secure: s.secure(r), SameSite: http.SameSiteStrictMode}) //nolint:gosec // G124: Secure follows s.secure(r) because plain-http loopback refuses Secure cookies
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

// forwarded reports whether a proxy says it passed r along. A gateway without
// sign-in trusts every client on loopback, and a proxy that rewrites Host to
// the loopback address makes its remote clients look local. Naming the
// proxy's address with --public-url turns sign-in on unless --no-auth says
// otherwise. A proxy that strips these headers is not detected.
func forwarded(r *http.Request) bool {
	for name := range r.Header {
		name = http.CanonicalHeaderKey(name)
		if name == "Forwarded" || name == "X-Real-Ip" || strings.HasPrefix(name, "X-Forwarded-") {
			return true
		}
	}
	return false
}

// gatewayMark tells the client that this gateway serves it, so it talks to the
// daemon behind the gateway. The same files on a static host carry no mark and
// reach a daemon by pairing (web/src/lib/pairing/mode.ts).
const gatewayMark = `<meta name="albedo-gateway" content="1" />`

// leadingDoctype is the document type declaration at the start of a page,
// which must stay first.
var leadingDoctype = regexp.MustCompile(`(?i)^\s*<!doctype[^>]*>`)

// gatewayPage puts the mark first in the head, or first in the document after
// any doctype when the page has no literal <head>; the parser places it in the
// implied head either way. linkOrigin, when set, goes in the same mark.
func gatewayPage(page []byte, linkOrigin string) []byte {
	at := 0
	if head := bytes.Index(page, []byte("<head>")); head >= 0 {
		at = head + len("<head>")
	} else if found := leadingDoctype.FindIndex(page); found != nil {
		at = found[1]
	}
	mark := gatewayMark
	if linkOrigin != "" {
		mark = `<meta name="albedo-gateway" content="1" data-link-origin="` + html.EscapeString(linkOrigin) + `" />`
	}
	return append(append(append([]byte{}, page[:at]...), mark...), page[at:]...)
}

// loopbackHost reports whether hostport names this machine's loopback.
func loopbackHost(hostport string) bool {
	host, _, err := net.SplitHostPort(hostport)
	if err != nil {
		host = hostport
	}
	host = hostKey(host)
	if host == "localhost" {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// inlineScript is a script written into the page itself, as the theme
// bootstrap in web/index.html is.
var inlineScript = regexp.MustCompile(`(?s)<script>(.*?)</script>`)

// appPolicy lets the client's page run only its own bundled scripts and the
// inline ones it was built with, by hash. Transcripts carry text a tool
// fetched, so HTML that gets past the renderer still cannot run script: no
// inline handlers, no javascript: links, no eval. 'wasm-unsafe-eval' lets
// those scripts compile WebAssembly, which the Markdown renderer is; it does
// not allow eval.
func appPolicy(page []byte) string {
	scripts := []string{"'self'", "'wasm-unsafe-eval'"}
	for _, match := range inlineScript.FindAllSubmatch(page, -1) {
		sum := sha256.Sum256(match[1])
		scripts = append(scripts, "'sha256-"+base64.StdEncoding.EncodeToString(sum[:])+"'")
	}
	return "default-src 'self'; script-src " + strings.Join(scripts, " ") +
		"; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:" +
		// The composer previews an attached clip from a data: URL, as it does an image.
		"; media-src 'self' data: blob:" +
		// The font picker searches Bunny Fonts and fetches the files it adds,
		// registering their bytes, so fonts themselves stay 'self' data:.
		"; connect-src 'self' https://fonts.bunny.net; frame-src 'self'; worker-src 'self' blob:" +
		"; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'self'"
}

// frameHeaders sandbox an artifact's page wherever it is opened, in a frame
// or a tab of its own, and let its own module scripts and fetches (from an
// opaque origin) read the files (extensions/artifacts/README.md).
var frameHeaders = map[string]string{
	"Content-Security-Policy":      "sandbox allow-scripts allow-forms allow-popups allow-popups-to-escape-sandbox allow-modals allow-downloads allow-pointer-lock",
	"Access-Control-Allow-Origin":  "*",
	"Cross-Origin-Resource-Policy": "cross-origin",
	"Referrer-Policy":              "no-referrer",
	"X-Content-Type-Options":       "nosniff",
}

// frame serves an artifact's files from the daemon. The key in the path is
// the capability, so it needs no sign-in, and a page may only read and save
// its own state and failures, and post a message to its own chat.
func (s *Server) frame(w http.ResponseWriter, r *http.Request) {
	// The daemon drops dot segments and repeated slashes, so an alias could
	// leave the artifact route carrying the daemon token. Nothing in front of
	// this handler cleans the path.
	if !canonicalFrame(r.URL.Path) {
		http.NotFound(w, r)
		return
	}
	if r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/.albedo/message") {
		s.message(w, r)
		return
	}
	allowed := r.Method == http.MethodGet || r.Method == http.MethodHead
	if r.Method == http.MethodPost {
		allowed = strings.HasSuffix(r.URL.Path, "/.albedo/state") || strings.HasSuffix(r.URL.Path, "/.albedo/errors")
	}
	if !allowed {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	s.frames.ServeHTTP(w, r)
}

// canonicalFrame reports whether the decoded path names a file under /frame/
// with no dot segment or empty segment. A trailing slash is kept, since a
// page's directory address ends in one.
func canonicalFrame(p string) bool {
	clean := path.Clean(p)
	if strings.HasSuffix(p, "/") {
		clean += "/"
	}
	return clean == p && strings.HasPrefix(p, "/frame/") && len(p) > len("/frame/")
}

func (s *Server) rewriteFrame(pr *httputil.ProxyRequest) {
	s.toDaemon(pr)
	pr.Out.URL.Path = "/extensions/artifacts" + pr.In.URL.Path
	if pr.In.URL.RawPath != "" {
		pr.Out.URL.RawPath = "/extensions/artifacts" + pr.In.URL.RawPath
	}
}

// observeFrame drops any copy of the frame headers the daemon sent: ServeHTTP
// already set them on the answer, and the proxy would add these beside them.
func (s *Server) observeFrame(response *http.Response) error {
	for name := range frameHeaders {
		response.Header.Del(name)
	}
	return s.observe(response)
}

func browserAPIPath(daemonPath string) bool {
	// The daemon drops dot segments and repeated slashes. Refuse aliases
	// before selecting which credential to send upstream.
	if daemonPath != "" && path.Clean(daemonPath) != daemonPath {
		return false
	}
	return daemonPath != "/extensions/proxy/v1/acp" && !strings.HasPrefix(daemonPath, "/server/mesh/checkpoints/")
}

func (s *Server) forward(w http.ResponseWriter, r *http.Request) {
	daemonPath := strings.TrimPrefix(r.URL.Path, "/api")
	if !browserAPIPath(daemonPath) {
		http.NotFound(w, r)
		return
	}
	management := daemonPath == "/server/iroh" || strings.HasPrefix(daemonPath, "/server/iroh/") ||
		strings.HasPrefix(daemonPath+"/", "/server/mesh/membership/")
	if management {
		if !pairingOperation(r.Method, daemonPath) || r.Header.Get("Upgrade") != "" {
			http.NotFound(w, r)
			return
		}
		if r.Header.Get("X-Albedo-Pairing") != "1" {
			writeError(w, http.StatusForbidden, "origin_forbidden", "pairing requires a request from web settings")
			return
		}
	}

	// Checked before the sign-in: a page on another port of this host is the
	// same site, so the browser sends this server's cookie with what it loads.
	if foreignFetch(r) {
		writeError(w, http.StatusForbidden, "origin_forbidden", "origin is not allowed")
		return
	}
	if !s.noAuth {
		// A page on another port can set a cookie of this name beside ours.
		if !slices.ContainsFunc(r.CookiesNamed(cookieName), func(cookie *http.Cookie) bool { return s.validKey(cookie.Value) }) {
			writeError(w, http.StatusUnauthorized, "web_signed_out", "open the link albedo web printed to sign this browser in")
			return
		}
	}
	// Check the browser's origin even when sign-in is disabled or another local
	// port shares the cookie jar's host.
	if origins := r.Header.Values("Origin"); len(origins) > 1 || len(origins) == 1 && !s.ownOrigin(origins[0], r.Host) {
		writeError(w, http.StatusForbidden, "origin_forbidden", "origin is not allowed")
		return
	}
	if strings.HasPrefix(daemonPath, "/mesh/") {
		meshgateway.Forward(w, r, daemonPath, writeError)
		return
	}
	s.proxy.ServeHTTP(w, r)
}

// foreignFetch reports whether the browser says a page of another origin made
// r. It covers what carries no Origin, such as an image load. A request
// without the header passes to the other checks: older browsers and programs
// send none, and neither does any browser over plain http, loopback aside.
func foreignFetch(r *http.Request) bool {
	site := r.Header.Get("Sec-Fetch-Site")
	return site == "same-site" || site == "cross-site"
}

func pairingOperation(method, path string) bool {
	switch path {
	case "/server/iroh":
		return method == http.MethodDelete || method == http.MethodPatch
	case "/server/iroh/invitations":
		return method == http.MethodPost
	case "/server/iroh/browsers":
		return method == http.MethodGet
	}
	if rest, found := strings.CutPrefix(path+"/", "/server/mesh/membership/"); found {
		return membershipOperation(method, rest)
	}
	id, found := strings.CutPrefix(path, "/server/iroh/browsers/")
	return found && len(id) == 64 && !strings.Contains(id, "/") &&
		(method == http.MethodPatch || method == http.MethodDelete)
}

// membershipOperation reports whether web settings may make this change to the
// linked computers. route ends in a slash.
func membershipOperation(method, route string) bool {
	switch route {
	case "":
		return method == http.MethodGet
	case "invitations/", "join/", "accept/":
		return method == http.MethodPost
	}
	id, found := strings.CutPrefix(route, "machines/")
	return found && mesh.ValidID(strings.TrimSuffix(id, "/")) && method == http.MethodDelete
}

func (s *Server) rewrite(pr *httputil.ProxyRequest) {
	s.toDaemon(pr)
	pr.Out.URL.Path = strings.TrimPrefix(pr.In.URL.Path, "/api")
}

// toDaemon sends a proxied request to the daemon with its token in place of
// the browser's own credentials and origin. The caller sets the path.
func (s *Server) toDaemon(pr *httputil.ProxyRequest) {
	endpoint := s.upstream.Snapshot()
	pr.SetURL(Loopback(endpoint.Port))
	pr.Out.URL.RawPath = ""
	pr.Out.Host = pr.Out.URL.Host
	pr.Out.Header.Del("Origin")
	pr.Out.Header.Del("Cookie")
	pr.Out.Header.Del("Referer")
	pr.Out.Header.Set("Authorization", "Bearer "+endpoint.Token)
}

// A refused token means the daemon restarted with a new one; find it so the
// browser's next request lands. The refusal itself still reaches the page.
func (s *Server) observe(response *http.Response) error {
	if response.StatusCode == http.StatusUnauthorized {
		ctx := context.Background()
		if response.Request != nil {
			ctx = response.Request.Context()
		}
		_ = s.follow(ctx)
	}
	return nil
}

func (s *Server) unreachable(w http.ResponseWriter, r *http.Request, err error) {
	if r.Context().Err() != nil {
		return
	}
	s.unavailable(r.Context(), w, err)
}

// unavailable answers a request the daemon did not take, after looking for a
// restarted one so the next request lands. When none is found the answer says
// why, rather than repeating the dead port's dial error.
func (s *Server) unavailable(ctx context.Context, w http.ResponseWriter, err error) {
	detail := "the daemon did not answer: " + err.Error()
	if found := s.follow(ctx); found != nil {
		detail += "; looking for a restarted daemon: " + found.Error()
	}
	writeError(w, http.StatusBadGateway, "daemon_unavailable", detail)
}

func (s *Server) follow(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return s.upstream.Follow(ctx)
}

func (s *Server) validKey(candidate string) bool {
	return subtle.ConstantTimeCompare([]byte(candidate), []byte(s.key)) == 1
}

func writeError(w http.ResponseWriter, status int, code, detail string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(map[string]map[string]string{"error": {"code": code, "detail": detail}}); err != nil {
		return
	}
}
