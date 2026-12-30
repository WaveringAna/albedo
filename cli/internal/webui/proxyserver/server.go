// Package proxyserver forwards only the proxy extension's public routes.
package proxyserver

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/webui"

	"github.com/klauspost/compress/zstd"
)

func KeyPath() string { return filepath.Join(config.HomeDir(), "proxy-key") }

const (
	// An oversized body is read and discarded, up to drainLimit bytes and for
	// at most drainTimeout, before the 413 goes out: clients that write their
	// whole body before reading would otherwise see a reset, not the answer.
	drainLimit   int64 = 128_000_000
	drainTimeout       = 30 * time.Second
	// The most history a zstd frame may make the decoder keep.
	zstdWindow = 8 << 20
)

// The daemon's input limit. When no limit is set, it bounds a coded body both
// before and after decoding.
var codedLimit int64 = 100_200_000

const acpPath = "/v1/acp"

const codings = "gzip, zstd"

var errTooLarge = errors.New("decoded body exceeds its limit")

// LoadKey creates or reads the home's private proxy key; rotate replaces it atomically.
func LoadKey(rotate bool) (string, error) {
	path := KeyPath()
	if !rotate {
		key, err := readKey()
		if err == nil {
			return key, os.Chmod(path, 0o600)
		}
		if !errors.Is(err, os.ErrNotExist) {
			return "", err
		}
	}
	raw := make([]byte, 24)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	key := hex.EncodeToString(raw)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return "", err
	}
	if !rotate {
		root, err := os.OpenRoot(filepath.Dir(path))
		if err != nil {
			return "", err
		}
		f, err := root.OpenFile(filepath.Base(path), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		_ = root.Close()
		if errors.Is(err, os.ErrExist) {
			return readKey()
		}
		if err != nil {
			return "", err
		}
		_, err = f.WriteString(key)
		return key, errors.Join(err, f.Close())
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".proxy-key-*")
	if err != nil {
		return "", err
	}
	defer func() { _ = os.Remove(f.Name()) }()
	_, err = f.WriteString(key)
	if err = errors.Join(err, f.Close()); err != nil {
		return "", err
	}
	return key, os.Rename(f.Name(), path)
}

func readKey() (string, error) {
	raw, err := os.ReadFile(KeyPath())
	if err != nil {
		return "", err
	}
	key := string(raw)
	if _, err := hex.DecodeString(key); err != nil || len(key) != 48 {
		return "", fmt.Errorf("invalid proxy key in %s; use albedo proxy --new-key", KeyPath())
	}
	return key, nil
}

type Server struct {
	*webui.Access

	upstream  webui.Upstream
	proxy     *httputil.ReverseProxy
	logger    *log.Logger
	bodyLimit int64
}

// New creates a proxy that responds with 413 to bodies larger than bodyLimit
// bytes. A zero limit forwards a body of any size.
func New(upstream webui.Upstream, output io.Writer, bodyLimit int64) *Server {
	s := &Server{Access: webui.NewAccess(), upstream: upstream, bodyLimit: bodyLimit}
	if output != nil {
		s.logger = log.New(output, "", 0)
	}
	s.proxy = &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			endpoint := s.upstream.Snapshot()
			pr.SetURL(webui.Loopback(endpoint.Port))
			pr.Out.Host = pr.Out.URL.Host
			pr.Out.URL.Path = "/extensions/proxy" + pr.In.URL.Path
			pr.Out.URL.RawPath = ""
			if pr.In.URL.Path == acpPath {
				pr.Out.Header = http.Header{
					"Connection":            {"Upgrade"},
					"Upgrade":               {"websocket"},
					"Sec-Websocket-Version": {"13"},
					"Sec-Websocket-Key":     {pr.In.Header.Get("Sec-WebSocket-Key")},
				}
			} else {
				for _, header := range []string{"Origin", "Cookie", "Referer", "Forwarded", "X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto", "X-Api-Key"} {
					pr.Out.Header.Del(header)
				}
			}
			pr.Out.Header.Set("Authorization", "Bearer "+endpoint.Token)
		},
		FlushInterval: -1,
		ModifyResponse: func(response *http.Response) error {
			response.Header.Del("Set-Cookie")
			response.Header.Del("Authorization")
			if response.StatusCode == http.StatusUnauthorized {
				return errors.New("daemon endpoint changed")
			}
			return nil
		},
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, _ error) {
			if response, ok := w.(*statusWriter); ok && response.status == http.StatusSwitchingProtocols {
				return
			}
			if r.Context().Err() != nil {
				return
			}
			s.refresh(r.Context())
			writeError(w, http.StatusServiceUnavailable, "api_error", "the albedo daemon isn't running on this machine. start it by running albedo there, then retry.")
		},
	}
	return s
}

func (s *Server) refresh(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	_ = s.upstream.Follow(ctx)
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	started := time.Now()
	response := &statusWriter{ResponseWriter: w, status: http.StatusOK}
	model := "-"
	if s.logger != nil {
		defer func() {
			s.logger.Printf("%q %d %s", model, response.status, time.Since(started).Round(time.Millisecond))
		}()
	}
	browser := r.Header.Values("Origin") != nil || r.Header.Values("Sec-Fetch-Site") != nil
	if !s.Accept(r) || r.URL.Path == acpPath && browser {
		writeError(response, http.StatusForbidden, "permission_error", "host, origin or network is not allowed")
		return
	}
	if r.URL.EscapedPath() != r.URL.Path {
		http.NotFound(response, r)
		return
	}
	known, methods := route(r.URL.Path)
	if !known {
		http.NotFound(response, r)
		return
	}
	if !slices.Contains(methods, r.Method) {
		response.Header().Set("Allow", strings.Join(methods, ", "))
		response.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	key, err := readKey()
	if err != nil || !validProxyKey(r, key) {
		response.Header().Set("WWW-Authenticate", "Bearer")
		writeError(response, http.StatusUnauthorized, "authentication_error", "proxy API key required")
		return
	}
	if r.URL.Path == acpPath && !acpUpgrade(r) {
		writeError(response, http.StatusBadRequest, "invalid_request_error", "expected a WebSocket upgrade without a query or body")
		return
	}
	if r.Method == http.MethodPost {
		named, ok := s.admitBody(response, r)
		if !ok {
			return
		}
		model = named
	}
	s.proxy.ServeHTTP(response, r)
}

func acpUpgrade(r *http.Request) bool {
	if r.ContentLength != 0 || r.URL.RawQuery != "" {
		return false
	}
	if !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") || r.Header.Get("Sec-WebSocket-Version") != "13" {
		return false
	}
	key, err := base64.StdEncoding.DecodeString(r.Header.Get("Sec-WebSocket-Key"))
	if err != nil || len(key) != 16 {
		return false
	}
	for _, value := range r.Header.Values("Connection") {
		for token := range strings.SplitSeq(value, ",") {
			if strings.EqualFold(strings.TrimSpace(token), "Upgrade") {
				return true
			}
		}
	}
	return false
}

// Refuses a body over the limit, if one is set, and reads whole one of unknown
// length under a limit, a coded one, or one the request log names the model of.
// A coded body is decoded and forwarded plain. Any other streams through to the
// daemon. Answers the model the body names, or "-".
func (s *Server) admitBody(w http.ResponseWriter, r *http.Request) (string, bool) {
	coding, ok := requestCoding(r.Header)
	if !ok {
		w.Header().Set("Accept-Encoding", codings)
		s.refuse(w, r, s.bodyLimit, http.StatusUnsupportedMediaType, "invalid_request_error", "content encoding is unsupported; send "+codings+" or none")
		return "", false
	}
	r.Header.Del("Content-Encoding")
	limit := s.bodyLimit
	if coding != "" && limit == 0 {
		limit = codedLimit
	}
	limited := limit > 0
	if limited && r.ContentLength > limit {
		s.refuseOversized(w, r, limit)
		return "", false
	}
	if coding == "" && s.logger == nil && (r.ContentLength >= 0 || !limited) {
		return "-", true
	}
	body, ok := s.readBody(w, r, coding, limit)
	if !ok {
		return "", false
	}
	r.Body = io.NopCloser(bytes.NewReader(body))
	r.ContentLength = int64(len(body))
	r.TransferEncoding = nil
	if s.logger == nil {
		return "-", true
	}
	var request struct {
		Model string `json:"model"`
	}
	if json.Unmarshal(body, &request) != nil {
		return "-", true
	}
	return request.Model[:min(len(request.Model), 256)], true
}

// Writes the refusal itself when the body is over limit or does not decode.
func (s *Server) readBody(w http.ResponseWriter, r *http.Request, coding string, limit int64) ([]byte, bool) {
	var reader io.Reader = r.Body
	if limit > 0 {
		reader = io.LimitReader(r.Body, limit+1)
	}
	body, err := io.ReadAll(reader)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "could not read request body")
		return nil, false
	}
	if limit > 0 && int64(len(body)) > limit {
		s.refuseOversized(w, r, limit)
		return nil, false
	}
	if coding == "" {
		return body, true
	}
	body, err = decode(coding, body, limit)
	if errors.Is(err, errTooLarge) {
		s.refuseOversized(w, r, limit)
		return nil, false
	}
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "request body is not valid "+coding)
		return nil, false
	}
	return body, true
}

// validProxyKey reports whether the request carries the proxy key as a bearer
// token or, as Anthropic's clients send it, in x-api-key.
func validProxyKey(r *http.Request, key string) bool {
	bearer := subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+key))
	apiKey := subtle.ConstantTimeCompare([]byte(r.Header.Get("X-Api-Key")), []byte(key))
	return bearer|apiKey == 1
}

// One Content-Encoding field with one coding, "" for none or identity.
// Stacked codings and any other are refused.
func requestCoding(header http.Header) (string, bool) {
	fields := header.Values("Content-Encoding")
	if len(fields) == 0 {
		return "", true
	}
	if len(fields) > 1 {
		return "", false
	}
	switch coding := strings.ToLower(strings.Trim(fields[0], " \t")); coding {
	case "identity":
		return "", true
	case "gzip", "x-gzip":
		return "gzip", true
	case "zstd":
		return coding, true
	}
	return "", false
}

// Decodes body from coding within limit bytes. Gzip takes whole members and
// zstd whole frames. Truncated or trailing bytes fail.
func decode(coding string, body []byte, limit int64) ([]byte, error) {
	if len(body) == 0 {
		return nil, errors.New("empty coded body")
	}
	var reader io.Reader
	switch coding {
	case "gzip":
		decoder, err := gzip.NewReader(bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		reader = decoder
	case "zstd":
		// A bytes.Buffer under 128 KiB is decoded whole before the limit
		// applies. A bytes.Reader streams.
		decoder, err := zstd.NewReader(bytes.NewReader(body), zstd.WithDecoderConcurrency(1), zstd.WithDecoderMaxWindow(zstdWindow))
		if err != nil {
			return nil, err
		}
		defer decoder.Close()
		reader = decoder
	}
	decoded, err := io.ReadAll(io.LimitReader(reader, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(decoded)) > limit {
		return nil, errTooLarge
	}
	return decoded, nil
}

func (s *Server) refuseOversized(w http.ResponseWriter, r *http.Request, limit int64) {
	s.refuse(w, r, limit, http.StatusRequestEntityTooLarge, "request_too_large", fmt.Sprintf("request body exceeds %d bytes", limit))
}

// Drains up to four times limit, or drainLimit without one, before answering,
// for at most drainTimeout.
func (s *Server) refuse(w http.ResponseWriter, r *http.Request, limit int64, status int, kind, message string) {
	drain := drainLimit
	if limit > 0 {
		drain = min(4*limit, drainLimit)
	}
	_ = http.NewResponseController(w).SetReadDeadline(time.Now().Add(drainTimeout))
	_, _ = io.Copy(io.Discard, io.LimitReader(r.Body, drain))
	w.Header().Set("Connection", "close")
	writeError(w, status, kind, message)
}

// model ids can contain slashes
func route(route string) (bool, []string) {
	switch {
	case route == acpPath, route == "/v1/models":
		return true, []string{http.MethodGet}
	case strings.HasPrefix(route, "/v1/models/") && path.Clean(route) == route:
		return true, []string{http.MethodGet}
	case route == "/v1/chat/completions", route == "/v1/messages", route == "/v1/responses":
		return true, []string{http.MethodPost}
	case route == "/v1/files":
		return true, []string{http.MethodGet, http.MethodPost}
	case strings.HasPrefix(route, "/v1/files/") && fileID(strings.TrimPrefix(route, "/v1/files/")):
		return true, []string{http.MethodGet, http.MethodDelete}
	}
	return false, nil
}

// fileID reports whether id is one path segment of letters, digits, _ and -.
func fileID(id string) bool {
	return id != "" && strings.IndexFunc(id, func(char rune) bool {
		return !idChar(char)
	}) < 0
}

func idChar(char rune) bool {
	return char >= 'A' && char <= 'Z' || char >= 'a' && char <= 'z' || char >= '0' && char <= '9' || char == '_' || char == '-'
}

// apiError is an error body both OpenAI clients (error.message) and
// Anthropic clients (type, error.type) read.
type apiError struct {
	Type  string `json:"type"`
	Error struct {
		Type    string  `json:"type"`
		Message string  `json:"message"`
		Code    *string `json:"code"`
		Param   *string `json:"param"`
	} `json:"error"`
}

func writeError(w http.ResponseWriter, status int, kind, message string) {
	body := apiError{Type: "error"}
	body.Error.Type = kind
	body.Error.Message = message
	encoded, err := json.Marshal(body)
	if err != nil {
		http.Error(w, message, status)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(append(encoded, '\n'))
}

type statusWriter struct {
	http.ResponseWriter

	status int
}

func (w *statusWriter) WriteHeader(status int) {
	w.status = status
	w.ResponseWriter.WriteHeader(status)
}

// ReverseProxy skips WriteHeader on a 101
func (w *statusWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	conn, rw, err := http.NewResponseController(w.ResponseWriter).Hijack()
	if err == nil {
		w.status = http.StatusSwitchingProtocols
	}
	return conn, rw, err
}

func (w *statusWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }
