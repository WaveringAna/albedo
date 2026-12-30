package proxyserver

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/webui"

	"github.com/klauspost/compress/zstd"
)

type testUpstream struct {
	port int
}

func (u testUpstream) Snapshot() daemon.ConnectionSnapshot {
	return daemon.ConnectionSnapshot{Port: u.port, Token: "daemon-token"}
}
func (u testUpstream) Follow(context.Context) error { return nil }

func proxyTestServer(t *testing.T, output io.Writer, bodyLimit int64, handler http.Handler) *httptest.Server {
	t.Helper()
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	key := strings.Repeat("a", 48)
	if err := os.WriteFile(filepath.Join(home, "proxy-key"), []byte(key), 0o600); err != nil {
		t.Fatal(err)
	}
	upstream := httptest.NewServer(handler)
	t.Cleanup(upstream.Close)
	_, portText, err := net.SplitHostPort(strings.TrimPrefix(upstream.URL, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	var port int
	if _, err := fmt.Sscan(portText, &port); err != nil {
		t.Fatal(err)
	}
	server := New(testUpstream{port: port}, output, bodyLimit)
	return httptest.NewServer(server)
}

func TestProxyAcceptsAndStripsAPIKey(t *testing.T) {
	var gotAPIKey, gotAuthorization string
	proxy := proxyTestServer(t, nil, 0, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAPIKey = r.Header.Get("X-Api-Key")
		gotAuthorization = r.Header.Get("Authorization")
		w.WriteHeader(http.StatusNoContent)
	}))
	defer proxy.Close()

	req, _ := http.NewRequestWithContext(t.Context(), http.MethodGet, proxy.URL+"/v1/models", http.NoBody)
	req.Header.Set("X-Api-Key", strings.Repeat("a", 48))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("status = %d", resp.StatusCode)
	}
	if gotAPIKey != "" {
		t.Fatalf("x-api-key forwarded: %q", gotAPIKey)
	}
	if gotAuthorization != "Bearer daemon-token" {
		t.Fatalf("authorization = %q", gotAuthorization)
	}
}

func acpRequest(t *testing.T, proxy *httptest.Server) *http.Request {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, proxy.URL+"/v1/acp", http.NoBody)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("X-Api-Key", strings.Repeat("a", 48))
	req.Header.Set("Connection", "keep-alive, Upgrade")
	req.Header.Set("Upgrade", "websocket")
	req.Header.Set("Sec-WebSocket-Version", "13")
	req.Header.Set("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ==")
	return req
}

func TestProxyRefusesACPBeforeForwarding(t *testing.T) {
	proxy := proxyTestServer(t, nil, 0, http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		t.Error("a refused request reached the daemon")
	}))
	defer proxy.Close()
	for _, tc := range []struct {
		header, value string
		status        int
	}{
		{"X-Api-Key", "", http.StatusUnauthorized},
		{"Origin", proxy.URL, http.StatusForbidden},
		{"Origin", "", http.StatusForbidden},
		{"Sec-Fetch-Site", "same-origin", http.StatusForbidden},
		{"Connection", "keep-alive", http.StatusBadRequest},
		{"Upgrade", "other", http.StatusBadRequest},
		{"Sec-WebSocket-Key", "bad", http.StatusBadRequest},
	} {
		req := acpRequest(t, proxy)
		req.Header.Set(tc.header, tc.value)
		resp, err := proxy.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		_ = resp.Body.Close()
		if resp.StatusCode != tc.status {
			t.Errorf("%s: %q: got %d, want %d", tc.header, tc.value, resp.StatusCode, tc.status)
		}
	}
}

func TestProxyACPUpgrade(t *testing.T) {
	proxy := proxyTestServer(t, io.Discard, 0, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/extensions/proxy/v1/acp" || r.Header.Get("Authorization") != "Bearer daemon-token" {
			t.Error("wrong path or daemon token")
		}
		if r.Header.Get("Sec-WebSocket-Key") != "dGhlIHNhbXBsZSBub25jZQ==" || r.Header.Get("Sec-WebSocket-Version") != "13" {
			t.Error("lost WebSocket key or version")
		}
		for _, name := range []string{"X-Api-Key", "Cookie", "X-Albedo-Pairing", "Sec-WebSocket-Protocol"} {
			if r.Header.Values(name) != nil {
				t.Errorf("forwarded %s", name)
			}
		}
		conn, rw, err := http.NewResponseController(w).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer func() { _ = conn.Close() }()
		_, _ = rw.WriteString("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n")
		_ = rw.Flush()
		_, _ = io.Copy(conn, rw)
	}))
	defer proxy.Close()
	req := acpRequest(t, proxy)
	req.Header.Set("Authorization", "Bearer "+strings.Repeat("a", 48))
	req.Header.Set("Cookie", "foo=bar")
	req.Header.Set("X-Albedo-Pairing", "1")
	req.Header.Set("Sec-WebSocket-Protocol", "foo")
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	resp, err := proxy.Client().Do(req.WithContext(ctx))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	stream, ok := resp.Body.(io.ReadWriter)
	if resp.StatusCode != http.StatusSwitchingProtocols || !ok {
		t.Fatalf("upgrade returned %s", resp.Status)
	}
	if _, err = io.WriteString(stream, "ping"); err != nil {
		t.Fatal(err)
	}
	var echo [4]byte
	if _, err = io.ReadFull(stream, echo[:]); err != nil || string(echo[:]) != "ping" {
		t.Fatalf("echo = %q, %v", echo, err)
	}
}

func TestProxyRoutesAndMethods(t *testing.T) {
	cases := []struct {
		path, method, allow string
		status              int
	}{
		{"/v1/acp", http.MethodPost, "GET", http.StatusMethodNotAllowed},
		{"/v1/models/../acp", http.MethodGet, "", http.StatusNotFound},
		{"/v1/%61cp", http.MethodGet, "", http.StatusNotFound},
		{"/v1/models", http.MethodPost, "GET", http.StatusMethodNotAllowed},
		{"/v1/files", http.MethodDelete, "GET, POST", http.StatusMethodNotAllowed},
		{"/v1/files/a-b_2", http.MethodPost, "GET, DELETE", http.StatusMethodNotAllowed},
		{"/v1/files/a/b", http.MethodGet, "", http.StatusNotFound},
		{"/v1/messages", http.MethodGet, "POST", http.StatusMethodNotAllowed},
		{"/v1/responses", http.MethodGet, "POST", http.StatusMethodNotAllowed},
		{"/v1/responses/resp_1", http.MethodGet, "", http.StatusNotFound},
	}
	for _, tc := range cases {
		t.Run(tc.path+"/"+tc.method, func(t *testing.T) {
			proxy := proxyTestServer(t, nil, 0, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusNoContent) }))
			defer proxy.Close()
			req, _ := http.NewRequestWithContext(t.Context(), tc.method, proxy.URL+tc.path, http.NoBody)
			req.Header.Set("Authorization", "Bearer "+strings.Repeat("a", 48))
			resp, err := http.DefaultClient.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = resp.Body.Close() }()
			if resp.StatusCode != tc.status {
				t.Fatalf("status = %d, want %d", resp.StatusCode, tc.status)
			}
			if got := resp.Header.Get("Allow"); got != tc.allow {
				t.Fatalf("allow = %q, want %q", got, tc.allow)
			}
		})
	}
}

// TestProxyAnswersOversizedBodiesBeforeClosing checks that a client which
// writes its whole body before reading, as Erlang's and most API clients do,
// reads the 413 instead of a reset connection, whether the body declares its
// length or arrives chunked and whether the request log is on.
func TestProxyAnswersOversizedBodiesBeforeClosing(t *testing.T) {
	for _, logger := range []bool{false, true} {
		for _, chunked := range []bool{false, true} {
			t.Run(fmt.Sprintf("logger=%v/chunked=%v", logger, chunked), func(t *testing.T) {
				var output io.Writer
				if logger {
					output = io.Discard
				}
				proxy := proxyTestServer(t, output, 1<<20, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					t.Errorf("the daemon received an oversized body")
					w.WriteHeader(http.StatusNoContent)
				}))
				defer proxy.Close()
				// Past the limit and past what the sockets buffer, within the drain.
				response := writeThenRead(t, proxy.URL, 3<<20, chunked)
				defer func() { _ = response.Body.Close() }()
				assertTooLarge(t, response)
			})
		}
	}
}

// TestProxyForwardsAnyBodyWithoutALimit checks that a body over the 32 MB the
// front once capped reaches the daemon whole when no limit is set.
func TestProxyForwardsAnyBodyWithoutALimit(t *testing.T) {
	const size = 33_000_000
	for _, logger := range []bool{false, true} {
		for _, chunked := range []bool{false, true} {
			t.Run(fmt.Sprintf("logger=%v/chunked=%v", logger, chunked), func(t *testing.T) {
				var output io.Writer
				if logger {
					output = io.Discard
				}
				var received int64
				proxy := proxyTestServer(t, output, 0, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					received, _ = io.Copy(io.Discard, r.Body)
					w.WriteHeader(http.StatusNoContent)
				}))
				defer proxy.Close()
				response := writeThenRead(t, proxy.URL, size, chunked)
				defer func() { _ = response.Body.Close() }()
				if response.StatusCode != http.StatusNoContent || received < size {
					t.Fatalf("status = %d, daemon received %d bytes", response.StatusCode, received)
				}
			})
		}
	}
}

// writeThenRead sends a POST /v1/messages with a body of size bytes over a raw
// connection, all of it before reading the response.
func writeThenRead(t *testing.T, base string, size int, chunked bool) *http.Response {
	t.Helper()
	var dialer net.Dialer
	conn, err := dialer.DialContext(t.Context(), "tcp", strings.TrimPrefix(base, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	head := "POST /v1/messages HTTP/1.1\r\nHost: " + strings.TrimPrefix(base, "http://") + "\r\nAuthorization: Bearer " + strings.Repeat("a", 48) + "\r\nContent-Type: application/json\r\n"
	var body bytes.Buffer
	if chunked {
		head += "Transfer-Encoding: chunked\r\n\r\n"
		for sent := 0; sent < size; sent += 1 << 20 {
			fmt.Fprintf(&body, "%x\r\n%s\r\n", 1<<20, bytes.Repeat([]byte("x"), 1<<20))
		}
		body.WriteString("0\r\n\r\n")
	} else {
		head += fmt.Sprintf("Content-Length: %d\r\n\r\n", size)
		body.Write(bytes.Repeat([]byte("x"), size))
	}
	if _, err = io.WriteString(conn, head); err != nil {
		t.Fatal(err)
	}
	if _, err = conn.Write(body.Bytes()); err != nil {
		t.Fatalf("writing the body: %v", err)
	}
	response, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		t.Fatalf("reading the response: %v", err)
	}
	return response
}

func assertTooLarge(t *testing.T, response *http.Response) {
	t.Helper()
	if response.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("status = %d", response.StatusCode)
	}
	var body struct {
		Type  string `json:"type"`
		Error struct {
			Type    string `json:"type"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.NewDecoder(response.Body).Decode(&body); err != nil {
		t.Fatal(err)
	}
	if body.Type != "error" || body.Error.Type != "request_too_large" || body.Error.Message == "" {
		t.Fatalf("error = %#v", body)
	}
}

var _ webui.Upstream = testUpstream{}

func gzipped(t *testing.T, parts ...string) []byte {
	t.Helper()
	var out bytes.Buffer
	for _, part := range parts {
		writer := gzip.NewWriter(&out)
		if _, err := writer.Write([]byte(part)); err != nil {
			t.Fatal(err)
		}
		if err := writer.Close(); err != nil {
			t.Fatal(err)
		}
	}
	return out.Bytes()
}

// Streams through an encoder, so the frame declares no size.
func zstded(t *testing.T, text string) []byte {
	t.Helper()
	var out bytes.Buffer
	writer, err := zstd.NewWriter(&out)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = io.Copy(writer, strings.NewReader(text)); err != nil {
		t.Fatal(err)
	}
	if err = writer.Close(); err != nil {
		t.Fatal(err)
	}
	return out.Bytes()
}

func codedPost(t *testing.T, base, key string, body []byte, chunked bool, encodings ...string) (int, http.Header) {
	t.Helper()
	var reader io.Reader = bytes.NewReader(body)
	if chunked {
		reader = io.MultiReader(reader)
	}
	req, _ := http.NewRequestWithContext(t.Context(), http.MethodPost, base+"/v1/messages", reader)
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	for _, encoding := range encodings {
		req.Header.Add("Content-Encoding", encoding)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	_, _ = io.Copy(io.Discard, resp.Body)
	return resp.StatusCode, resp.Header
}

// A gzip or zstd body reaches the daemon decoded and framed plain.
func TestProxyDecodesCodedBodies(t *testing.T) {
	const text = `{"model":"p/m","messages":[{"role":"user","content":"coded"}]}`
	cases := []struct {
		name     string
		want     string
		encoding string
		body     []byte
	}{
		{"gzip", text, "gzip", gzipped(t, text)},
		{"x-gzip", text, " X-GZIP\t", gzipped(t, text)},
		{"gzip members", text, "gzip", gzipped(t, text[:10], text[10:])},
		{"zstd without size", text, "zstd", zstded(t, text)},
		{"zstd frames", text, "ZSTD", append(zstded(t, text[:10]), zstded(t, text[10:])...)},
		{"identity", text, "identity", []byte(text)},
		{"gzip of gzip", string(gzipped(t, text)), "gzip", gzipped(t, string(gzipped(t, text)))},
	}
	for _, tc := range cases {
		for _, limit := range []int64{0, 1 << 20} {
			for _, logger := range []bool{false, true} {
				for _, chunked := range []bool{false, true} {
					t.Run(fmt.Sprintf("%s/limit=%d/logger=%v/chunked=%v", tc.name, limit, logger, chunked), func(t *testing.T) {
						var output bytes.Buffer
						var sink io.Writer
						if logger {
							sink = &output
						}
						var got []byte
						var encoding []string
						var length int64
						proxy := proxyTestServer(t, sink, limit, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
							got, _ = io.ReadAll(r.Body)
							encoding = r.Header.Values("Content-Encoding")
							length = r.ContentLength
							w.WriteHeader(http.StatusNoContent)
						}))
						status, _ := codedPost(t, proxy.URL, strings.Repeat("a", 48), tc.body, chunked, tc.encoding)
						proxy.Close()
						if status != http.StatusNoContent {
							t.Fatalf("status = %d", status)
						}
						// A plain body of unknown length streams through when nothing reads it.
						streamed := tc.encoding == "identity" && length == -1
						if string(got) != tc.want || len(encoding) != 0 || length != int64(len(tc.want)) && !streamed {
							t.Fatalf("daemon got %q, encoding %q, length %d", got, encoding, length)
						}
						if logger && tc.want == text && !strings.Contains(output.String(), `"p/m"`) {
							t.Fatalf("log missed the model: %q", output.String())
						}
					})
				}
			}
		}
	}
}

// Bodies the front cannot decode whole never reach the daemon.
func TestProxyRefusesBadCodedBodies(t *testing.T) {
	const text = `{"model":"p/m"}`
	plain := gzipped(t, text)
	squeezed := zstded(t, text)
	// Two megabytes of zeros decode past a one megabyte limit from kilobytes.
	bomb := gzipped(t, strings.Repeat("\x00", 2<<20))
	cases := []struct {
		name      string
		body      []byte
		encodings []string
		limit     int64
		status    int
	}{
		{"truncated gzip", plain[:len(plain)-4], []string{"gzip"}, 0, http.StatusBadRequest},
		{"gzip with trailing bytes", append(bytes.Clone(plain), 'x'), []string{"gzip"}, 0, http.StatusBadRequest},
		{"plain called gzip", []byte(text), []string{"gzip"}, 0, http.StatusBadRequest},
		{"empty gzip", nil, []string{"gzip"}, 0, http.StatusBadRequest},
		{"truncated zstd", squeezed[:len(squeezed)-3], []string{"zstd"}, 0, http.StatusBadRequest},
		{"zstd with trailing bytes", append(bytes.Clone(squeezed), 'x'), []string{"zstd"}, 0, http.StatusBadRequest},
		{"brotli", plain, []string{"br"}, 0, http.StatusUnsupportedMediaType},
		{"deflate", plain, []string{"deflate"}, 0, http.StatusUnsupportedMediaType},
		{"stacked", plain, []string{"gzip, zstd"}, 0, http.StatusUnsupportedMediaType},
		{"two fields", plain, []string{"gzip", "identity"}, 0, http.StatusUnsupportedMediaType},
		{"empty field", plain, []string{""}, 0, http.StatusUnsupportedMediaType},
		{"decodes past the limit", bomb, []string{"gzip"}, 1 << 20, http.StatusRequestEntityTooLarge},
		{"zstd decodes past the limit", zstdBomb(t), []string{"zstd"}, 1 << 20, http.StatusRequestEntityTooLarge},
		{"coded past the limit", gzipped(t, text+strings.Repeat(" ", 64)), []string{"gzip"}, 40, http.StatusRequestEntityTooLarge},
	}
	for _, tc := range cases {
		for _, chunked := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/chunked=%v", tc.name, chunked), func(t *testing.T) {
				proxy := proxyTestServer(t, nil, tc.limit, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					t.Errorf("the daemon received a refused body")
					w.WriteHeader(http.StatusNoContent)
				}))
				defer proxy.Close()
				status, header := codedPost(t, proxy.URL, strings.Repeat("a", 48), tc.body, chunked, tc.encodings...)
				if status != tc.status {
					t.Fatalf("status = %d, want %d", status, tc.status)
				}
				if tc.status == http.StatusUnsupportedMediaType && header.Get("Accept-Encoding") != "gzip, zstd" {
					t.Fatalf("accept-encoding = %q", header.Get("Accept-Encoding"))
				}
			})
		}
	}
}

// A coded body is held to codedLimit decoded even when plain bodies have no
// limit.
func TestProxyBoundsCodedBodiesWithoutALimit(t *testing.T) {
	usual := codedLimit
	t.Cleanup(func() { codedLimit = usual })
	codedLimit = 1 << 20
	var out bytes.Buffer
	writer, _ := gzip.NewWriterLevel(&out, gzip.BestSpeed)
	if _, err := io.CopyN(writer, zeros{}, codedLimit+1); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	proxy := proxyTestServer(t, nil, 0, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("the daemon received a body past codedLimit")
		w.WriteHeader(http.StatusNoContent)
	}))
	defer proxy.Close()
	if status, _ := codedPost(t, proxy.URL, strings.Repeat("a", 48), out.Bytes(), true, "gzip"); status != http.StatusRequestEntityTooLarge {
		t.Fatalf("status = %d", status)
	}
}

type zeros struct{}

func (zeros) Read(p []byte) (int, error) {
	clear(p)
	return len(p), nil
}

// An unauthenticated coded body is refused without being decoded.
func TestProxyChecksTheKeyBeforeDecoding(t *testing.T) {
	proxy := proxyTestServer(t, nil, 0, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("the daemon received an unauthenticated body")
	}))
	defer proxy.Close()
	if status, _ := codedPost(t, proxy.URL, "wrong", []byte("not gzip"), false, "gzip"); status != http.StatusUnauthorized {
		t.Fatalf("status = %d", status)
	}
}

// One frame that declares its two megabytes of zeros.
func zstdBomb(t *testing.T) []byte {
	t.Helper()
	encoder, err := zstd.NewWriter(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = encoder.Close() }()
	return encoder.EncodeAll(make([]byte, 2<<20), nil)
}

// A small zstd body that expands to half a gigabyte is refused near its limit,
// not decoded whole. klauspost decodes a byte buffer under 128 KiB in one
// piece, which a bytes.Reader is not.
func TestProxyDecodesZstdInBoundedMemory(t *testing.T) {
	var out bytes.Buffer
	writer, err := zstd.NewWriter(&out, zstd.WithEncoderLevel(zstd.SpeedFastest))
	if err != nil {
		t.Fatal(err)
	}
	if _, err = io.CopyN(writer, zeros{}, 512<<20); err != nil {
		t.Fatal(err)
	}
	if err = writer.Close(); err != nil {
		t.Fatal(err)
	}
	if out.Len() >= 128<<10 {
		t.Fatalf("the bomb is %d bytes, past the size klauspost decodes in one piece", out.Len())
	}
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	_, err = decode("zstd", out.Bytes(), 1<<20)
	runtime.ReadMemStats(&after)
	if !errors.Is(err, errTooLarge) {
		t.Fatalf("err = %v", err)
	}
	if allocated := after.TotalAlloc - before.TotalAlloc; allocated > 64<<20 {
		t.Fatalf("decoding allocated %d bytes", allocated)
	}
}
