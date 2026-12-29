// Package daemon adapts protocol resources and streams for the native client.
package daemon

//go:generate go -C ../../tools/apigen run .

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"iter"
	"maps"
	"math"
	"net"
	"net/http"
	"net/url"
	"os"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/daemon/websocket"
	"albedo/cli/internal/platform/mesh"

	"github.com/klauspost/compress/zstd"
)

type ConnectionSnapshot struct {
	peer       mesh.Target
	InstanceID string `json:"instance_id,omitempty"`
	Token      string `json:"token"`
	Build      string `json:"build,omitempty"`
	Digest     string `json:"digest,omitempty"`
	Port       int    `json:"port"`
	Pid        int    `json:"pid"`
	Version    int    `json:"version"`
}

type Connection struct {
	compactions sync.Map // compactionClient to *pendingCompaction
	endpoint    endpointBinding
	events      eventHub
}

// endpointBinding owns credentials, compatibility and HTTP resources for an
// endpoint. It can verify a replacement before the Connection adopts it.
type endpointBinding struct {
	state       atomic.Pointer[connectionState]
	httpClient  *http.Client
	refreshGate chan struct{}
	rediscover  Rediscovery
	httpOnce    sync.Once
	refreshOnce sync.Once
}

type connectionState struct {
	endpoint     ConnectionSnapshot
	capabilities map[string]int64
	apiDigest    string
}

// Rediscovery obtains an updated endpoint without owning API attachment.
type Rediscovery func(context.Context) (ConnectionSnapshot, error)

// NewConnection creates an unattached client for endpoint inspection. Attach
// validates the daemon and installs the capabilities needed by optional APIs.
// A nil rediscover disables recovery.
func NewConnection(snap ConnectionSnapshot, rediscover Rediscovery) *Connection {
	c := &Connection{endpoint: endpointBinding{rediscover: rediscover}}
	c.endpoint.initialize(snap)
	return c
}

func (b *endpointBinding) initialize(snapshot ConnectionSnapshot) {
	b.state.Store(&connectionState{endpoint: snapshot})
}

func (b *endpointBinding) adopt(other *endpointBinding) {
	b.state.Store(other.state.Load())
}

func (c *Connection) binding() *endpointBinding {
	if c == nil {
		return nil
	}
	return &c.endpoint
}

func (c *Connection) Snapshot() ConnectionSnapshot { return c.binding().snapshot() }

func (b *endpointBinding) snapshot() ConnectionSnapshot {
	if b != nil {
		if state := b.state.Load(); state != nil {
			return state.endpoint
		}
	}
	return ConnectionSnapshot{}
}

func (s ConnectionSnapshot) requestBase() string {
	if s.peer.ID != "" {
		return "http://mesh.invalid/"
	}
	return fmt.Sprintf("http://127.0.0.1:%d/", s.Port)
}

func (c *Connection) MachineID() string { return c.Snapshot().peer.ID }

func (c *Connection) Port() int {
	return c.Snapshot().Port
}

func (c *Connection) BaseURL() string {
	port := c.Port()
	if port <= 0 {
		return ""
	}
	return fmt.Sprintf("http://127.0.0.1:%d", port)
}

// Local says the daemon runs on this machine, so an ssh master opened here
// is one it can ride.
func (c *Connection) Local() bool {
	return strings.HasPrefix(c.BaseURL(), "http://127.0.0.1:")
}

func (c *Connection) Update(other *Connection) {
	if c == nil || other == nil || c == other {
		return
	}
	if c.Snapshot().peer == other.Snapshot().peer {
		c.endpoint.adopt(other.binding())
	}
}

// Refresh serializes rediscovery and installs only a compatible live endpoint
// that serves the HTTP contract this client decodes.
func (c *Connection) Refresh(ctx context.Context) error {
	return c.binding().rediscoverEndpoint(ctx, true)
}

// Follow is Refresh for a pass-through proxy, which forwards bytes it never
// decodes: it installs a restarted daemon's address and token even when that
// daemon serves another API digest. Refusing it would leave the proxy dialling
// the dead daemon's port for as long as it runs.
func (c *Connection) Follow(ctx context.Context) error {
	return c.binding().rediscoverEndpoint(ctx, false)
}

func (b *endpointBinding) rediscoverEndpoint(ctx context.Context, checkAPI bool) error {
	if b == nil {
		return errors.New("not connected to Albedo")
	}
	b.refreshOnce.Do(func() { b.refreshGate = make(chan struct{}, 1) })
	select {
	case b.refreshGate <- struct{}{}:
	case <-ctx.Done():
		return ctx.Err()
	}
	defer func() { <-b.refreshGate }()
	if err := ctx.Err(); err != nil {
		return err
	}
	if b.rediscover == nil {
		return errors.New("daemon rediscovery is unavailable")
	}
	snap, err := b.rediscover(ctx)
	if err != nil {
		return err
	}
	if snap.peer != b.snapshot().peer {
		return errors.New("rediscovery changed mesh target")
	}
	candidate := &endpointBinding{}
	if err := candidate.attach(ctx, snap); err != nil {
		return err
	}
	defer candidate.client().CloseIdleConnections()
	// A daemon restarted under this client may serve another contract.
	if checkAPI {
		if err := candidate.checkAPI(); err != nil {
			return err
		}
	}
	b.adopt(candidate)
	return nil
}

// HTTPClient returns the reusable HTTP client owned by this Connection.
// Address and token updates retain the same client and pool.
func (c *Connection) HTTPClient() *http.Client {
	return c.endpoint.client()
}

func (b *endpointBinding) client() *http.Client {
	b.httpOnce.Do(func() { b.httpClient = newHTTPClient(b.snapshot().peer) })
	return b.httpClient
}

// retryPolicy controls application recovery. Audited read-only GET requests
// may also be recovered internally by net/http on a reused connection.
type retryPolicy uint8

const (
	noRecovery retryPolicy = iota
	readRecovery
	authRecovery
	receiptRecovery
)

type operation struct {
	BuildRequest protocol.RequestBuilder
	Handle       *OperationHandle
	Body         any
	Name         string
	Method       string
	Path         string
	Policy       retryPolicy
	Headers      http.Header
	Validator    *string
	Timeout      time.Duration
	Capability   string
	// Statuses are the accepted success statuses, only 200 when empty.
	Statuses []int
}

func (b *endpointBinding) operationEndpoint(op operation) (ConnectionSnapshot, error) {
	if b == nil {
		return ConnectionSnapshot{}, errors.New("not connected to Albedo")
	}
	state := b.state.Load()
	if state == nil {
		return ConnectionSnapshot{}, errors.New("not connected to Albedo")
	}
	if op.Capability != "" {
		if state.capabilities == nil {
			return ConnectionSnapshot{}, &ProtocolError{Code: "not_attached", Operation: op.Name, Cause: errors.New("attach to the daemon before invoking optional APIs")}
		}
		if state.capabilities[op.Capability] < 1 {
			feature := "for this command"
			if op.Capability == "provider_auth" {
				feature = "for provider sign-in"
			}
			return ConnectionSnapshot{}, &UpgradeRequiredError{Feature: feature}
		}
	}
	return state.endpoint, nil
}

func (b *endpointBinding) capability(name string) int64 {
	if state := b.state.Load(); state != nil {
		return state.capabilities[name]
	}
	return 0
}

func newHTTPClient(peer mesh.Target) *http.Client {
	transport := &http.Transport{Proxy: http.ProxyFromEnvironment}
	if peer.ID != "" {
		transport = peer.Transport()
	}
	return &http.Client{
		Transport:     codingTransport{base: transport},
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse },
	}
}

// PeerUnavailable excludes HTTP refusals, even if reading the refusal body
// or a subsequent rediscovery also hit a network failure.
func PeerUnavailable(err error) bool {
	if _, rejected := errors.AsType[*APIError](err); rejected {
		return false
	}
	if _, invalid := errors.AsType[*ProtocolError](err); invalid {
		return false
	}
	_, dial := errors.AsType[*url.Error](err)
	return dial || isConnectionError(err) || errors.Is(err, context.DeadlineExceeded)
}

func isConnectionError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	if errors.Is(err, io.EOF) ||
		errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, syscall.ECONNREFUSED) ||
		errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.EPIPE) ||
		errors.Is(err, net.ErrClosed) {
		return true
	}
	_, ok := errors.AsType[*net.OpError](err)
	return ok
}

// The most of a success or an error body this client reads.
const (
	responseBytes      = 1 << 20
	errorResponseBytes = 64 << 10
)

// operationRequest binds the address and credentials to one immutable snapshot.
func operationRequest(ctx context.Context, snapshot ConnectionSnapshot, operation operation, payload []byte) (*http.Request, error) {
	var reader io.Reader
	if payload != nil {
		reader = bytes.NewReader(payload)
	}
	base := snapshot.requestBase()
	var req *http.Request
	var err error
	if operation.BuildRequest != nil {
		req, err = operation.BuildRequest(base, reader)
		if err == nil {
			req = req.WithContext(ctx)
		}
	} else {
		req, err = http.NewRequestWithContext(ctx, operation.Method, strings.TrimSuffix(base, "/")+operation.Path, reader)
	}
	if err != nil {
		return nil, err
	}
	if req.Header.Get("Content-Type") == "" {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Accept", "application/json")
	for name, values := range operation.Headers {
		req.Header[name] = slices.Clone(values)
	}
	if observed, conditional := req.Header["If-Match"]; conditional && strings.TrimSpace(observed[0]) == "" {
		return nil, errors.New("this change requires the resource's observed ETag; refresh it first")
	}
	if snapshot.Token != "" {
		req.Header.Set("Authorization", "Bearer "+snapshot.Token)
	}
	// A mutation must never become replayable through net/http's pooled-connection retry.
	// Explicit application recovery constructs a fresh request from payload instead.
	if operation.Policy != readRecovery {
		req.GetBody = nil
	}
	return req, nil
}

type rawBody []byte

func encodeOperation(operation operation) ([]byte, error) {
	if operation.Body == nil {
		return nil, nil
	}
	if raw, ok := operation.Body.(rawBody); ok {
		return raw, nil
	}
	return json.Marshal(operation.Body)
}

func (b *endpointBinding) recoverOperation(ctx context.Context, operation operation, snapshot ConnectionSnapshot, failure error, attempt int) (bool, error) {
	if attempt != 0 || operation.Policy == noRecovery {
		return false, nil
	}
	apiError, rejected := errors.AsType[*APIError](failure)
	authRefusal := rejected && apiError.StatusCode == http.StatusUnauthorized && apiError.Code == "authentication_required"
	if !authRefusal && (operation.Policy != readRecovery || !isConnectionError(failure)) {
		return false, nil
	}
	if b.rediscover == nil {
		return false, nil
	}
	if err := b.rediscoverEndpoint(ctx, true); err != nil {
		return false, errors.Join(failure, err)
	}
	latest := b.snapshot()
	return !authRefusal || latest.Port != snapshot.Port || latest.Token != snapshot.Token, nil
}

func uncertainOperation(operation operation, failure error) error {
	if operation.Policy == readRecovery || operation.Method == http.MethodGet {
		return failure
	}
	return &UncertainOutcomeError{Operation: operation.Name, Cause: failure, Handle: operation.Handle}
}

// requestBytes owns every response until its bounded body has been read. It
// records the method of the request it built on operation.
func (b *endpointBinding) requestBytes(ctx context.Context, operation *operation) ([]byte, error) {
	payload, err := encodeOperation(*operation)
	if err != nil {
		return nil, err
	}
	for attempt := range 2 {
		req, snapshot, err := b.prepareOperationRequest(ctx, *operation, payload)
		if err != nil {
			return nil, err
		}
		operation.Method = req.Method
		res, err := b.client().Do(req)
		if err != nil {
			recovered, retryErr := b.retryOrJoinCanceled(ctx, *operation, snapshot, err, attempt)
			if recovered {
				continue
			}
			return nil, uncertainOperation(*operation, retryErr)
		}
		body, success, err := readOperationResponse(res, *operation)
		_ = res.Body.Close()
		if err == nil {
			return body, nil
		}
		recovered, retryErr := b.retryOrJoinCanceled(ctx, *operation, snapshot, err, attempt)
		if recovered {
			continue
		}
		if success || res.StatusCode >= 500 {
			return nil, uncertainOperation(*operation, retryErr)
		}
		return nil, retryErr
	}
	panic("unreachable retry budget")
}

func (b *endpointBinding) prepareOperationRequest(ctx context.Context, operation operation, payload []byte) (*http.Request, ConnectionSnapshot, error) {
	if canceled := ctx.Err(); canceled != nil {
		return nil, ConnectionSnapshot{}, canceled
	}
	snapshot, err := b.operationEndpoint(operation)
	if err != nil {
		return nil, ConnectionSnapshot{}, err
	}
	sent, encoding := b.requestBody(payload)
	req, err := operationRequest(ctx, snapshot, operation, sent)
	if err != nil {
		return nil, ConnectionSnapshot{}, err
	}
	if encoding != "" {
		req.Header.Set("Content-Encoding", encoding)
	}
	if canceled := ctx.Err(); canceled != nil {
		return nil, ConnectionSnapshot{}, canceled
	}
	return req, snapshot, nil
}

func (b *endpointBinding) retryOrJoinCanceled(ctx context.Context, operation operation, snapshot ConnectionSnapshot, failure error, attempt int) (bool, error) {
	if canceled := ctx.Err(); canceled != nil {
		return false, errors.Join(failure, canceled)
	}
	recovered, recoveryErr := b.recoverOperation(ctx, operation, snapshot, failure, attempt)
	if recoveryErr != nil {
		return false, recoveryErr
	}
	if recovered {
		return true, nil
	}
	if canceled := ctx.Err(); canceled != nil {
		return false, errors.Join(failure, canceled)
	}
	return false, failure
}

func readOperationResponse(res *http.Response, operation operation) ([]byte, bool, error) {
	if res.StatusCode == http.StatusOK && len(operation.Statuses) == 0 || slices.Contains(operation.Statuses, res.StatusCode) {
		if operation.Validator != nil {
			*operation.Validator = res.Header.Get("ETag")
		}
		body, err := readBounded(res.Body, responseBytes)
		if err != nil && operation.Policy != readRecovery {
			err = &ProtocolError{Code: "invalid_response", Operation: operation.Name, Cause: err}
		}
		return body, true, err
	}
	if res.StatusCode >= 200 && res.StatusCode < 300 && operation.Policy != readRecovery {
		return nil, false, invalidResponse(operation, "status", fmt.Errorf("unexpected HTTP status %d", res.StatusCode))
	}
	return nil, false, readHTTPError(res)
}

func readHTTPError(res *http.Response) error {
	body, err := readBounded(res.Body, errorResponseBytes)
	if err != nil {
		return &APIError{StatusCode: res.StatusCode, Cause: err}
	}
	return decodeAPIError(res.StatusCode, body)
}

func readBounded(r io.Reader, limit int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("response exceeds this client's read limit (%d bytes)", limit)
	}
	return data, nil
}

// execute sends op and decodes its answer after requestBytes finishes recovery.
// An answer that decode refuses leaves a mutation's outcome uncertain.
func execute(ctx context.Context, conn *Connection, op operation, decode func([]byte) error) error {
	if conn == nil {
		return errors.New("not connected to Albedo")
	}
	ctx, cancel := context.WithTimeout(ctx, op.timeout())
	defer cancel()
	body, err := conn.binding().requestBytes(ctx, &op)
	if err != nil {
		return err
	}
	if err = decode(body); err != nil {
		field := ""
		if detail, ok := errors.AsType[*responseFieldError](err); ok {
			field = detail.field
		} else if detail, ok := errors.AsType[*json.UnmarshalTypeError](err); ok {
			field = detail.Field
		}
		return invalidResponse(op, field, err)
	}
	return nil
}

// requestJSON sends op and reads its answer as a generated type, whose required
// fields decodeRequired checks before any check runs.
func requestJSON[T any](ctx context.Context, conn *Connection, op operation, checks ...func(T) error) (T, error) {
	var result, none T
	err := execute(ctx, conn, op, func(data []byte) error {
		if err := decodeRequired(data, &result); err != nil {
			return err
		}
		for _, check := range checks {
			if err := check(result); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return none, err
	}
	return result, nil
}

// requestAs is requestJSON for an answer the client keeps in its own type.
func requestAs[Wire, T any](ctx context.Context, conn *Connection, op operation, convert func(Wire) (T, error)) (T, error) {
	var result T
	_, err := requestJSON(ctx, conn, op, func(wire Wire) error {
		var err error
		result, err = convert(wire)
		return err
	})
	return result, err
}

// expect refuses an answer as invalid in field unless valid accepts it.
func expect[T any](field string, valid func(T) bool) func(T) error {
	return func(answer T) error {
		if !valid(answer) {
			return fieldError(field)
		}
		return nil
	}
}

// requestPages sends op once for each page of its collection. The operation's
// request builder reads cursor, and next is where a page names the one after it.
func requestPages[Page any](ctx context.Context, conn *Connection, op operation, cursor **string, next func(Page) *string, checks ...func(Page) error) iter.Seq2[Page, error] {
	return pages(func(token *string) (Page, *string, error) {
		*cursor = token
		page, err := requestJSON(ctx, conn, op, checks...)
		return page, next(page), err
	})
}

// requestDone sends op for its status alone, 204 unless op accepts others.
func requestDone(ctx context.Context, conn *Connection, op operation) error {
	if len(op.Statuses) == 0 {
		op.Statuses = []int{http.StatusNoContent}
	}
	return execute(ctx, conn, op, func([]byte) error { return nil })
}

// timeout is how long one attempt may take: the operation's own, else 20 s.
func (o operation) timeout() time.Duration {
	if o.Timeout > 0 {
		return o.Timeout
	}
	return 20 * time.Second
}

func object(data []byte) (map[string]json.RawMessage, error) {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(data, &fields); err != nil {
		return nil, err
	}
	if fields == nil {
		return nil, errors.New("expected an object")
	}
	return fields, nil
}

// Request bodies at least this large are compressed when the daemon
// advertises zstd_requests; smaller ones are not worth a frame.
const compressedRequestBytes = 16 * 1024

// The window a frame declares is the memory the decoder must hold for it, and
// below 2 MiB klauspost allocates twice that: the daemon compresses with a
// 64 KiB window (albedo_http_api's zstd_params), so the decoder a session's
// stream keeps for the life of the client costs about 200 KiB. This cap only
// refuses a frame no daemon of ours sends; level 1's default window is
// 512 KiB, which is what a daemon that predates the 64 KiB window declares.
const zstdWindowBytes = 8 << 20

// EncodeAll is safe for concurrent use; one encoder amortises its tables
// across every request body.
var zstdEncoder, _ = zstd.NewWriter(nil, zstd.WithEncoderLevel(zstd.SpeedFastest), zstd.WithEncoderConcurrency(1))

// Decoders are the expensive half: a fresh one allocates its frame state per
// response. Each body borrows one for its exclusive use and hands it back
// when it closes.
var zstdDecoders = sync.Pool{New: func() any {
	decoder, _ := zstd.NewReader(nil, zstd.WithDecoderConcurrency(1), zstd.WithDecoderMaxWindow(zstdWindowBytes))
	return decoder
}}

// requestBody returns the payload to send and its Content-Encoding, empty
// for identity.
func (b *endpointBinding) requestBody(payload []byte) ([]byte, string) {
	if len(payload) < compressedRequestBytes || b.capability("zstd_requests") < 1 {
		return payload, ""
	}
	return zstdEncoder.EncodeAll(payload, nil), "zstd"
}

// codingTransport asks for zstd responses and decodes them, the way
// net/http does for gzip when no Accept-Encoding is set.
type codingTransport struct{ base http.RoundTripper }

func (transport codingTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.Header.Get("Accept-Encoding") == "" {
		req = req.Clone(req.Context())
		req.Header.Set("Accept-Encoding", "zstd")
	}
	res, err := transport.base.RoundTrip(req)
	if err != nil || !strings.EqualFold(res.Header.Get("Content-Encoding"), "zstd") {
		return res, err
	}
	decoder, ok := zstdDecoders.Get().(*zstd.Decoder)
	if !ok {
		_ = res.Body.Close()
		return nil, errors.New("unexpected zstd decoder pool value")
	}
	// A frame that is not zstd fails on the first Read, as it does for any
	// streamed decoder; only a closed decoder fails here.
	if err := decoder.Reset(res.Body); err != nil {
		decoder.Close()
		_ = res.Body.Close()
		return nil, err
	}
	res.Body = &zstdBody{decoder: decoder, body: res.Body}
	res.Header.Del("Content-Encoding")
	res.Header.Del("Content-Length")
	res.ContentLength = -1
	res.Uncompressed = true
	return res, nil
}

func (transport codingTransport) CloseIdleConnections() {
	if closer, ok := transport.base.(interface{ CloseIdleConnections() }); ok {
		closer.CloseIdleConnections()
	}
}

type zstdBody struct {
	decoder  *zstd.Decoder
	body     io.ReadCloser
	released bool
}

func (body *zstdBody) Read(target []byte) (int, error) {
	if body.released {
		return 0, io.ErrClosedPipe
	}
	return body.decoder.Read(target)
}

func (body *zstdBody) Close() error {
	if body.released {
		return nil
	}
	body.released = true
	err := body.body.Close()
	// Detach the closed body before the decoder is reused for another stream.
	_ = body.decoder.Reset(nil)
	zstdDecoders.Put(body.decoder)
	return err
}

// UpgradeRequiredError identifies a feature missing from the running daemon.
type UpgradeRequiredError struct {
	Feature string
}

func (e *UpgradeRequiredError) Error() string {
	return "The running daemon needs an update " + e.Feature + ". Wait for active work to finish, run albedo daemon --stop, then launch the updated Albedo."
}

// APIError retains the HTTP status and daemon error code independently of copy.
type APIError struct {
	Cause      error
	Code       string
	Message    string
	StatusCode int
	Decision   json.RawMessage
}

func (e *APIError) Error() string {
	if e.Message != "" {
		return e.Message
	}
	if e.Cause != nil {
		return fmt.Sprintf("HTTP %d: %v", e.StatusCode, e.Cause)
	}
	if status := http.StatusText(e.StatusCode); status != "" {
		return fmt.Sprintf("HTTP %d: %s", e.StatusCode, status)
	}
	return fmt.Sprintf("HTTP %d", e.StatusCode)
}

func (e *APIError) Unwrap() error { return e.Cause }

// DaemonRestarting reports whether the daemon refused because it is going
// away or not serving yet, so the one that serves next may answer.
func (e *APIError) DaemonRestarting() bool {
	return e.Code == "daemon_stopping" || e.Code == "daemon_unavailable"
}

func decodeAPIError(status int, body []byte) error {
	var data struct {
		Code     string          `json:"code"`
		Detail   string          `json:"detail"`
		Title    string          `json:"title"`
		Decision json.RawMessage `json:"decision"`
	}
	apiErr := &APIError{StatusCode: status}
	if err := json.Unmarshal(body, &data); err != nil {
		return apiErr
	}
	apiErr.Code, apiErr.Message, apiErr.Decision = data.Code, data.Detail, data.Decision
	if apiErr.Message == "" {
		apiErr.Message = data.Title
	}
	return apiErr
}

// UncertainOutcomeError means the daemon may have applied a mutation. Callers
// must reconcile its result before asking the user to submit it again.
type UncertainOutcomeError struct {
	Cause     error
	Operation string
	Handle    *OperationHandle
}

func (e *UncertainOutcomeError) Error() string {
	if e.Handle != nil {
		return e.Operation + " admission is uncertain; operation " + e.Handle.ID() + " can be queried"
	}
	var apiErr *APIError
	if errors.As(e.Cause, &apiErr) && apiErr.Message != "" {
		return e.Operation + ": " + apiErr.Message + " (may have been accepted; check its result before trying again)"
	}
	return e.Operation + " may have been accepted; check its result before trying again"
}

func (e *UncertainOutcomeError) Unwrap() error { return e.Cause }

// StreamFailureKind tells subscribers whether reconnecting can make progress.
type StreamFailureKind uint8

const (
	StreamTransient StreamFailureKind = iota
	StreamTerminal
	StreamProtocol
)

// StreamError preserves the cause while defining subscription recovery.
type StreamError struct {
	Kind  StreamFailureKind
	Cause error
}

func (e *StreamError) Error() string { return e.Cause.Error() }

func (e *StreamError) Unwrap() error { return e.Cause }

// CompatibilityError describes a live daemon that cannot serve this client.
type CompatibilityError struct {
	Version             int
	MissingCapabilities []string
}

func (e *CompatibilityError) Error() string {
	if e.Version != ProtocolVersion {
		return fmt.Sprintf("daemon protocol %d is incompatible with this client; required protocol is %d. Stop the daemon with a matching client (albedo daemon --stop), then relaunch this client", e.Version, ProtocolVersion)
	}
	return fmt.Sprintf("daemon protocol %d is incompatible with this client; required protocol is %d; missing capabilities: %v", e.Version, ProtocolVersion, e.MissingCapabilities)
}

// ProtocolError identifies an invalid successful API response.
type ProtocolError struct {
	Cause     error
	Code      string
	Operation string
	Field     string
}

func (e *ProtocolError) Error() string {
	if e.Field == "" {
		return fmt.Sprintf("invalid response for %s: %v", e.Operation, e.Cause)
	}
	return fmt.Sprintf("invalid response for %s (%s): %v", e.Operation, e.Field, e.Cause)
}

func (e *ProtocolError) Unwrap() error { return e.Cause }

func invalidResponse(operation operation, field string, cause error) error {
	return uncertainOperation(operation, &ProtocolError{Code: "invalid_response", Operation: operation.Name, Field: field, Cause: cause})
}

type responseFieldError struct {
	cause error
	field string
}

func (e *responseFieldError) Error() string { return e.field + ": " + e.cause.Error() }

func fieldError(field string) error {
	return &responseFieldError{field: field, cause: errors.New("required field is missing or invalid")}
}

const ProtocolVersion = 5

type ServerInfo struct {
	Capabilities map[string]int64
	State        string
	InstanceID   string
	Build        string
	Digest       string
	APIDigest    string
	Notices      []ServerNotice
	Pid          int
	Protocol     int
}
type ServerNotice struct{ ID, Kind, Message string }

func decodeServer(body []byte) (ServerInfo, error) {
	var server protocol.Server
	if err := decodeRequired(body, &server); err != nil {
		return ServerInfo{}, &ProtocolError{Code: "invalid_server", Operation: "read server", Cause: err}
	}
	if server.InstanceID == "" || server.Protocol <= 0 || server.Capabilities == nil || (server.State != "ready" && server.State != "draining") {
		return ServerInfo{}, &ProtocolError{Code: "invalid_server", Operation: "read server", Cause: errors.New("missing daemon identity, protocol, state, or capabilities")}
	}
	var pid int
	if server.Pid != nil {
		if *server.Pid <= 0 || *server.Pid > math.MaxInt32 {
			return ServerInfo{}, &ProtocolError{Code: "invalid_server", Operation: "read server", Cause: errors.New("invalid daemon process id")}
		}
		pid = int(*server.Pid)
	}
	notices := make([]ServerNotice, len(server.Notices))
	for i, notice := range server.Notices {
		notices[i] = ServerNotice(notice)
	}
	return ServerInfo{Pid: pid, State: server.State, Protocol: int(server.Protocol), InstanceID: server.InstanceID, Capabilities: server.Capabilities, Build: value(server.Build), Digest: value(server.Digest), APIDigest: value(server.APIDigest), Notices: notices}, nil
}

type GlobalExtension = protocol.GlobalExtension

// GlobalExtensions lists installed extensions and their global enablement,
// independently of any session override.
func GlobalExtensions(ctx context.Context, conn *Connection) ([]GlobalExtension, error) {
	settings, err := requestJSON[protocol.ExtensionSettingsRead](ctx, conn, operation{Name: "read global extensions", BuildRequest: protocol.NewGetExtensionSettingsRequest(), Policy: readRecovery})
	return settings.Inventory, err
}

func ProbeServer(ctx context.Context, conn *Connection) (ServerInfo, error) {
	if conn == nil {
		return ServerInfo{}, errors.New("not connected to Albedo")
	}
	return conn.binding().probeServer(ctx)
}

func (b *endpointBinding) probeServer(ctx context.Context) (ServerInfo, error) {
	body, err := b.requestBytes(ctx, &operation{Name: "read server", BuildRequest: protocol.NewGetServerRequest(), Policy: noRecovery})
	if err != nil {
		return ServerInfo{}, err
	}
	return decodeServer(body)
}

func CheckCompatible(server ServerInfo) error {
	failure := &CompatibilityError{Version: server.Protocol}
	for _, name := range []string{"durable_inputs", "session_replay", "collection_invalidation", "tool_progress"} {
		minimum := int64(1)
		if name == "session_replay" {
			minimum = 2
		}
		if server.Capabilities[name] < minimum {
			failure.MissingCapabilities = append(failure.MissingCapabilities, name)
		}
	}
	if server.Protocol != ProtocolVersion || len(failure.MissingCapabilities) > 0 {
		return failure
	}
	if server.State != "ready" {
		return &APIError{StatusCode: 503, Code: "server_draining", Message: "the daemon is draining"}
	}
	return nil
}

// AttachPeer always reprobes the same peer on rediscovery, even if its
// display name has since been assigned to another machine.
func AttachPeer(ctx context.Context, peer mesh.Target) (*Connection, error) {
	if !mesh.ValidID(peer.ID) {
		return nil, errors.New("invalid mesh target")
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	snapshot := ConnectionSnapshot{peer: peer}
	conn, err := Attach(ctx, snapshot, func(context.Context) (ConnectionSnapshot, error) { return snapshot, nil })
	if err != nil {
		return nil, err
	}
	if err = CheckAPI(conn); err != nil {
		return nil, err
	}
	return conn, nil
}

func Attach(ctx context.Context, snapshot ConnectionSnapshot, rediscover Rediscovery) (*Connection, error) {
	conn := &Connection{endpoint: endpointBinding{rediscover: rediscover}}
	if err := conn.binding().attach(ctx, snapshot); err != nil {
		return nil, err
	}
	return conn, nil
}

func (b *endpointBinding) attach(ctx context.Context, snapshot ConnectionSnapshot) error {
	if snapshot.peer.ID != "" {
		if snapshot.Token != "" || snapshot.Port != 0 {
			return errors.New("mesh endpoints cannot use local credentials")
		}
	} else if snapshot.Port < 1 || snapshot.Port > 65535 || snapshot.Token == "" {
		return &ProtocolError{Code: "invalid_endpoint", Operation: "attach daemon", Cause: errors.New("daemon endpoint requires a valid port and token")}
	}
	b.initialize(snapshot)
	server, err := b.probeServer(ctx)
	if err == nil {
		err = CheckCompatible(server)
	}
	if err == nil && snapshot.InstanceID != "" {
		changedInstance := server.InstanceID != snapshot.InstanceID
		changedPID := snapshot.Pid > 0 && server.Pid > 0 && server.Pid != snapshot.Pid
		if changedInstance || changedPID {
			err = &ProtocolError{Code: "target_changed", Operation: "attach daemon", Cause: errors.New("daemon identity changed since discovery")}
		}
	}
	if err != nil {
		b.client().CloseIdleConnections()
		return err
	}
	snapshot.Version, snapshot.Build, snapshot.Digest, snapshot.InstanceID = server.Protocol, server.Build, server.Digest, server.InstanceID
	b.state.Store(&connectionState{endpoint: snapshot, capabilities: maps.Clone(server.Capabilities), apiDigest: server.APIDigest})

	return nil
}

// APIMismatchError names a daemon serving a different HTTP contract than the
// one this client was generated from, whose responses its decoders may reject.
type APIMismatchError struct{ Daemon, Client string }

func (e *APIMismatchError) Error() string {
	return fmt.Sprintf("This CLI and the running daemon use different APIs (daemon %.12s, CLI %.12s). Use the CLI and daemon from the same release or source checkout. If the running daemon is older, stop it with albedo daemon --stop when work finishes, then start Albedo from the matching build.", e.Daemon, e.Client)
}

// CheckAPI refuses an attached daemon that reports another contract digest.
// Daemons that predate the digest report none and are not refused. Stopping a
// daemon does not need it, so only connections that use the API check.
func CheckAPI(conn *Connection) error {
	return conn.binding().checkAPI()
}

func (b *endpointBinding) checkAPI() error {
	state := b.state.Load()
	if state == nil || state.apiDigest == "" || state.apiDigest == protocol.APIDigest {
		return nil
	}
	return &APIMismatchError{Daemon: state.apiDigest, Client: protocol.APIDigest}
}

// StopDaemon drains the daemon. Its kernels keep running for the next daemon
// unless stopKernels ends them too.
func StopDaemon(ctx context.Context, conn *Connection, stopKernels bool) error {
	instanceID := conn.Snapshot().InstanceID
	if instanceID == "" {
		server, err := ProbeServer(ctx, conn)
		if err != nil {
			return err
		}
		instanceID = server.InstanceID
	}
	request := protocol.ShutdownRequest{InstanceID: instanceID}
	// Older daemons reject unknown fields, so a plain stop leaves this one out.
	// Saving every session's variables takes longer than a plain stop's
	// default drain, so it asks for the longest one the daemon allows.
	if stopKernels {
		longest := int64(30_000)
		request.StopKernels, request.TimeoutMs = &stopKernels, &longest
	}
	_, err := requestJSON(ctx, conn, operation{Name: "stop daemon", BuildRequest: protocol.NewShutdownServerRequest(), Body: request, Policy: noRecovery, Statuses: []int{http.StatusAccepted}},
		expect("shutdown", func(reply protocol.Shutdown) bool { return reply.InstanceID == instanceID && reply.State == "draining" }))
	return err
}

// WaitForExit waits up to 35 seconds for a local daemon process to exit.
func WaitForExit(parent context.Context, pid int) error {
	if pid <= 0 {
		return errors.New("cannot wait for a daemon without its process id")
	}
	ctx, cancel := context.WithTimeout(parent, 35*time.Second)
	defer cancel()
	process, err := os.FindProcess(pid)
	if err != nil {
		return err
	}
	defer func() { _ = process.Release() }()
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	for {
		err := process.Signal(syscall.Signal(0))
		if errors.Is(err, os.ErrProcessDone) || errors.Is(err, syscall.ESRCH) {
			return nil
		}
		if err != nil && !errors.Is(err, syscall.EPERM) {
			return fmt.Errorf("checking daemon %d: %w", pid, err)
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("daemon %d did not exit after shutdown; check daemon.log before retrying: %w", pid, ctx.Err())
		case <-ticker.C:
		}
	}
}

// BuildIdentity identifies daemon code by its label and content digest.
type BuildIdentity struct {
	Build  string
	Digest string
}

// BuildMismatch offers a restart unless matching digests, or matching labels
// when digests are unavailable, establish that the code is the same.
func BuildMismatch(running, selected BuildIdentity) bool {
	if running.Digest != "" && selected.Digest != "" {
		return running.Digest != selected.Digest
	}
	if running.Build != "" && selected.Build != "" {
		return running.Build != selected.Build
	}
	return true
}

// A Connection multiplexes its live follows over one GET /events socket.
// One reader goroutine routes each frame by key into that follow's bounded
// queue, and the follow's caller decodes batches from its own goroutine, so a
// slow consumer delays only itself. A follow whose queue fills is ended with
// a transient failure, as the daemon ends a follow it cannot keep up with:
// its caller resumes from the last batch it fully consumed. Losing the socket
// ends every follow the same way. The socket closes when its last follow
// leaves.
const (
	// followQueueBatches and followQueueBytes bound what one follow holds
	// between the reader and its consumer.
	followQueueBatches = 64
	followQueueBytes   = 4 << 20
	// socketReadWait is three missed 15 second daemon keepalives.
	socketReadWait  = 45 * time.Second
	handshakeBytes  = 64 << 10
	refusalBodyWait = 500 * time.Millisecond
)

var errFollowBehind = errors.New("event follow fell behind its daemon; resuming from the last consumed batch")

// Failure codes that a later follow may get past: the daemon refuses them
// with HTTP 429 or 503, which a later attempt can clear.
var transientFollowFailures = map[string]bool{
	"follow_limit":              true,
	"request_unavailable":       true,
	"snapshot_too_large":        true,
	"active_output_unavailable": true,
	"content_unavailable":       true,
	"storage_failed":            true,
	"daemon_unavailable":        true,
	"daemon_stopping":           true,
}

type eventSocketDialer func(context.Context, *endpointBinding) (*websocket.Conn, error)

type eventHub struct {
	dial     eventSocketDialer // nil dials the daemon; tests replace it
	socket   *eventSocket
	openGate chan struct{}
	openOnce sync.Once
	keys     uint64
}

type eventSocket struct {
	ws      *websocket.Conn
	follows map[string]*eventFollow
	mu      sync.Mutex
	closed  bool
}

type eventFollow struct {
	err    error
	queue  chan []byte
	done   chan struct{}
	key    string
	queued atomic.Int64
}

// followCommand is a subscribe command without its key.
type followCommand struct {
	AfterGeneration *string `json:"after_generation,omitempty"`
	AfterSeq        *int64  `json:"after_seq,omitempty"`
	Tail            *int64  `json:"tail,omitempty"`
	Type            string  `json:"type"`
	SessionID       string  `json:"session_id,omitempty"`
}

type eventCommand struct {
	followCommand

	Key string `json:"key"`
}

// followEvents subscribes command and passes each batch to consume until the
// daemon ends the follow (nil), consume fails, ctx ends, or the follow fails.
// accepted runs once, when the first batch arrives and before it is consumed.
func (c *Connection) followEvents(ctx context.Context, command followCommand, accepted func(), consume func([]byte) error) error {
	if c == nil {
		return errors.New("not connected to Albedo")
	}
	follow, socket, err := c.events.open(ctx, c.binding(), command)
	if err != nil {
		return err
	}
	defer socket.release(follow)
	return follow.consume(ctx, accepted, consume)
}

func (f *eventFollow) consume(ctx context.Context, accepted func(), consume func([]byte) error) error {
	for {
		batch, err := f.next(ctx)
		if batch == nil {
			return err
		}
		if accepted != nil {
			accepted()
			accepted = nil
		}
		err = consume(batch)
		f.queued.Add(-int64(len(batch)))
		if err != nil {
			return err
		}
	}
}

// next returns the next queued batch, or nil with the follow's outcome once
// every batch queued before it ended has been returned.
func (f *eventFollow) next(ctx context.Context) ([]byte, error) {
	select {
	case batch := <-f.queue:
		return batch, nil
	default:
	}
	select {
	case batch := <-f.queue:
		return batch, nil
	case <-f.done:
		select {
		case batch := <-f.queue:
			return batch, nil
		default:
			return nil, f.err
		}
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (h *eventHub) open(ctx context.Context, binding *endpointBinding, command followCommand) (*eventFollow, *eventSocket, error) {
	h.openOnce.Do(func() { h.openGate = make(chan struct{}, 1) })
	select {
	case h.openGate <- struct{}{}:
	case <-ctx.Done():
		return nil, nil, ctx.Err()
	}
	defer func() { <-h.openGate }()
	for range 2 {
		if err := ctx.Err(); err != nil {
			return nil, nil, err
		}
		socket, err := h.socketForFollow(ctx, binding)
		if err != nil {
			return nil, nil, err
		}
		h.keys++
		follow := &eventFollow{key: strconv.FormatUint(h.keys, 10), queue: make(chan []byte, followQueueBatches), done: make(chan struct{})}
		encoded, err := json.Marshal(eventCommand{followCommand: command, Key: follow.key})
		if ctxErr := ctx.Err(); ctxErr != nil {
			if h.socket == nil {
				_ = socket.ws.NetConn().Close()
			}
			return nil, nil, ctxErr
		}
		if !socket.add(follow) {
			// The socket closed between its last follow leaving and this one.
			h.socket = nil
			continue
		}
		if h.socket == nil {
			h.socket = socket
			go socket.read(h)
		}
		if err == nil {
			err = socket.ws.WriteText(encoded)
		}
		if err != nil {
			failure := streamFailure(StreamTransient, err)
			socket.fail(failure)
			return nil, nil, failure
		}
		return follow, socket, nil
	}
	return nil, nil, streamFailure(StreamTransient, errors.New("event socket closed while subscribing"))
}

// socketForFollow runs under openGate. A newly dialed socket is published only
// once open registers a follow on it.
func (h *eventHub) socketForFollow(ctx context.Context, binding *endpointBinding) (*eventSocket, error) {
	if h.socket != nil {
		return h.socket, nil
	}
	dial := h.dial
	if dial == nil {
		dial = dialEventSocket
	}
	ws, err := dial(ctx, binding)
	if err != nil {
		return nil, classifyStreamFailure(err)
	}
	return &eventSocket{ws: ws, follows: map[string]*eventFollow{}}, nil
}

func (h *eventHub) forget(socket *eventSocket) {
	h.openGate <- struct{}{}
	if h.socket == socket {
		h.socket = nil
	}
	<-h.openGate
}

func (s *eventSocket) add(follow *eventFollow) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return false
	}
	s.follows[follow.key] = follow
	return true
}

// release stops a follow its caller left and closes the socket after the last.
func (s *eventSocket) release(follow *eventFollow) {
	s.mu.Lock()
	_, live := s.follows[follow.key]
	delete(s.follows, follow.key)
	idle := !s.closed && len(s.follows) == 0
	if idle {
		s.closed = true
	}
	s.mu.Unlock()
	switch {
	case idle:
		_ = s.ws.Close()
	case live:
		s.stop(follow.key)
	}
}

func (s *eventSocket) stop(key string) {
	encoded, err := json.Marshal(map[string]string{"key": key, "type": "stop"})
	if err == nil {
		// The reader goroutine must not wait on a write.
		go func() { _ = s.ws.WriteText(encoded) }()
	}
}

func (s *eventSocket) read(hub *eventHub) {
	defer hub.forget(s)
	for {
		_ = s.ws.NetConn().SetReadDeadline(time.Now().Add(socketReadWait))
		message, err := s.ws.ReadMessage()
		if err == nil {
			err = s.route(message)
		}
		if err != nil {
			s.fail(socketFailure(err))
			return
		}
	}
}

func socketFailure(err error) error {
	if _, ok := errors.AsType[*StreamError](err); ok {
		return err
	}
	if errors.Is(err, websocket.ErrProtocol) {
		return streamFailure(StreamProtocol, err)
	}
	return streamFailure(StreamTransient, fmt.Errorf("event socket lost: %w", err))
}

// fail ends every follow with err and closes the socket.
func (s *eventSocket) fail(err error) {
	s.mu.Lock()
	follows := s.follows
	s.follows = map[string]*eventFollow{}
	s.closed = true
	s.mu.Unlock()
	for _, follow := range follows {
		follow.finish(err)
	}
	_ = s.ws.NetConn().Close()
}

func (f *eventFollow) finish(err error) {
	f.err = err
	close(f.done)
}

type eventFrame struct {
	Failure *struct {
		Code   string `json:"code"`
		Detail string `json:"detail"`
	} `json:"failure"`
	Key   *string         `json:"key"`
	Type  string          `json:"type"`
	Batch json.RawMessage `json:"batch"`
	End   bool            `json:"end"`
}

// route delivers one daemon frame. Frames for a key with no follow belong to
// one this client already left and are dropped.
func (s *eventSocket) route(message []byte) error {
	var frame eventFrame
	if err := json.Unmarshal(message, &frame); err != nil {
		return streamFailure(StreamProtocol, fmt.Errorf("event frame: %w", err))
	}
	if frame.Key == nil {
		if frame.Type != "pong" {
			return streamFailure(StreamProtocol, fieldError("event frame key"))
		}
		return nil
	}
	parts := 0
	for _, present := range []bool{frame.Batch != nil, frame.End, frame.Failure != nil} {
		if present {
			parts++
		}
	}
	if parts != 1 || frame.Failure != nil && frame.Failure.Code == "" {
		return streamFailure(StreamProtocol, fieldError("event frame"))
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	follow, ok := s.follows[*frame.Key]
	if !ok {
		if *frame.Key == "" {
			return streamFailure(StreamProtocol, fmt.Errorf("daemon refused an event command: %s", frame.Failure.Detail))
		}
		return nil
	}
	switch {
	case frame.Batch != nil:
		if follow.offer(frame.Batch) {
			return nil
		}
		delete(s.follows, follow.key)
		follow.finish(streamFailure(StreamTransient, errFollowBehind))
		s.stop(follow.key)
	case frame.End:
		delete(s.follows, follow.key)
		follow.finish(nil)
	default:
		delete(s.follows, follow.key)
		follow.finish(followFailure(frame.Failure.Code, frame.Failure.Detail))
	}
	return nil
}

// offer queues batch unless the follow already holds its bound.
func (f *eventFollow) offer(batch []byte) bool {
	size := int64(len(batch))
	if f.queued.Load()+size > followQueueBytes {
		return false
	}
	select {
	case f.queue <- batch:
		f.queued.Add(size)
		return true
	default:
		return false
	}
}

func followFailure(code, detail string) error {
	failure := &APIError{Code: code, Message: detail}
	if transientFollowFailures[code] {
		return streamFailure(StreamTransient, failure)
	}
	return streamFailure(StreamTerminal, failure)
}

// dialEventSocket opens GET /events with the connection's credentials,
// rediscovering the daemon once as a read would.
func dialEventSocket(ctx context.Context, binding *endpointBinding) (*websocket.Conn, error) {
	op := operation{Name: "watch events", Method: http.MethodGet, Policy: readRecovery}
	for attempt := range 2 {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		snapshot, err := binding.operationEndpoint(op)
		if err != nil {
			return nil, err
		}
		ws, err := handshakeEventSocket(ctx, snapshot)
		if err == nil {
			return ws, nil
		}
		recovered, retryErr := binding.retryOrJoinCanceled(ctx, op, snapshot, err, attempt)
		if !recovered {
			return nil, retryErr
		}
	}
	panic("unreachable retry budget")
}

func handshakeEventSocket(ctx context.Context, snapshot ConnectionSnapshot) (*websocket.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	address := net.JoinHostPort("127.0.0.1", strconv.Itoa(snapshot.Port))
	dial := (&net.Dialer{}).DialContext
	if snapshot.peer.ID != "" {
		dial = snapshot.peer.Dial
	}
	raw, err := dial(ctx, "tcp", address)
	if err != nil {
		return nil, err
	}
	deadline, _ := ctx.Deadline()
	_ = raw.SetDeadline(deadline)
	stopWatch := context.AfterFunc(ctx, func() { _ = raw.SetDeadline(time.Unix(1, 0)) })
	ws, err := upgradeEventSocket(raw, snapshot)
	if !stopWatch() || err != nil {
		_ = raw.Close()
		if ctx.Err() != nil {
			return nil, errors.Join(err, ctx.Err())
		}
		return nil, err
	}
	_ = raw.SetDeadline(time.Time{})
	return ws, nil
}

func upgradeEventSocket(raw net.Conn, snapshot ConnectionSnapshot) (*websocket.Conn, error) {
	key, err := websocket.NewKey()
	if err != nil {
		return nil, err
	}
	req, err := protocol.NewGetEventsRequest()(snapshot.requestBase(), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Upgrade", "websocket")
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Sec-WebSocket-Key", key)
	req.Header.Set("Sec-WebSocket-Version", "13")
	if snapshot.Token != "" {
		req.Header.Set("Authorization", "Bearer "+snapshot.Token)
	}
	if failure := req.Write(raw); failure != nil {
		return nil, failure
	}
	reader := bufio.NewReader(raw)
	res, err := http.ReadResponse(reader, req)
	if err != nil {
		return nil, err
	}
	if res.StatusCode != http.StatusSwitchingProtocols {
		defer func() { _ = res.Body.Close() }()
		// The status alone classifies a refusal whose body never finishes.
		_ = raw.SetReadDeadline(time.Now().Add(refusalBodyWait))
		return nil, handshakeRefusal(res)
	}
	if !strings.EqualFold(res.Header.Get("Upgrade"), "websocket") || !headerHasToken(res.Header, "Connection", "upgrade") || res.Header.Get("Sec-WebSocket-Accept") != websocket.AcceptKey(key) {
		return nil, streamFailure(StreamProtocol, errors.New("daemon answered GET /events with an invalid WebSocket handshake"))
	}
	return websocket.NewConn(raw, reader, true), nil
}

func handshakeRefusal(res *http.Response) error {
	failure := &APIError{StatusCode: res.StatusCode}
	if body, err := readBounded(res.Body, handshakeBytes); err == nil {
		if decoded, ok := errors.AsType[*APIError](decodeAPIError(res.StatusCode, body)); ok {
			failure = decoded
		}
	}
	if failure.Code == "" && res.StatusCode == http.StatusUnauthorized && strings.HasPrefix(res.Header.Get("WWW-Authenticate"), "Bearer") {
		failure.Code = "authentication_required"
	}
	return failure
}

func headerHasToken(header http.Header, name, token string) bool {
	for _, value := range header.Values(name) {
		for part := range strings.SplitSeq(value, ",") {
			if strings.EqualFold(strings.TrimSpace(part), token) {
				return true
			}
		}
	}
	return false
}

func value[T any](pointer *T) T {
	if pointer != nil {
		return *pointer
	}
	var zero T
	return zero
}

func timestampMilliseconds(value string) *int64 {
	parsed, err := time.Parse(time.RFC3339Nano, value)
	if err != nil {
		return nil
	}
	return new(parsed.UnixMilli())
}

func timestampSeconds(value string) *int64 {
	parsed, err := time.Parse(time.RFC3339Nano, value)
	if err != nil {
		return nil
	}
	return new(parsed.Unix())
}

func intPointer(value *int64) *int {
	if value == nil {
		return nil
	}
	return new(int(*value))
}

func decodeRequired(data []byte, target any, names ...string) error {
	data = bytes.TrimSpace(data)
	if len(data) == 0 || data[0] != '{' {
		return fieldError("object")
	}
	kind := reflect.TypeOf(target).Elem()
	generated := kind.PkgPath() == reflect.TypeFor[protocol.Session]().PkgPath()
	if generated || len(names) > 0 {
		var tree any
		decoder := json.NewDecoder(bytes.NewReader(data))
		decoder.UseNumber()
		if err := decoder.Decode(&tree); err != nil {
			return err
		}
		fields, ok := tree.(map[string]any)
		if !ok {
			return fieldError("object")
		}
		for _, name := range names {
			if _, ok := fields[name]; !ok {
				return fieldError(name)
			}
		}
		if generated {
			if err := validateWireValue(tree, kind); err != nil {
				return err
			}
		}
	}
	return json.Unmarshal(data, target)
}

// Validate one parsed tree so nested required members and nulls never become
// Go zero values. Raw unions are decoded by their discriminated adapters.
func validateWireValue(value any, kind reflect.Type) error {
	if kind == reflect.TypeFor[json.RawMessage]() {
		return nil
	}
	if kind.Kind() == reflect.Pointer {
		if value == nil {
			return nil
		}
		return validateWireValue(value, kind.Elem())
	}
	if value == nil {
		return fieldError("null " + kind.String())
	}
	if kind.Kind() == reflect.Struct {
		return validateWireStruct(value, kind)
	}
	if kind.Kind() == reflect.Slice {
		return validateWireSlice(value, kind.Elem())
	}
	if kind.Kind() == reflect.Map {
		return validateWireMap(value, kind.Elem())
	}
	return nil
}

func validateWireStruct(value any, kind reflect.Type) error {
	fields, ok := value.(map[string]any)
	if !ok {
		return fieldError("object")
	}
	for field := range kind.Fields() {
		if err := validateWireStructField(field, fields); err != nil {
			return err
		}
	}
	return nil
}

func validateWireStructField(field reflect.StructField, fields map[string]any) error {
	name, options, _ := strings.Cut(field.Tag.Get("json"), ",")
	if name == "" || name == "-" {
		return nil
	}
	child, present := fields[name]
	if !present {
		if !strings.Contains(options, "omitempty") {
			return fieldError(name)
		}
		return nil
	}
	if child == nil && field.Type != reflect.TypeFor[json.RawMessage]() {
		if field.Tag.Get("nullable") != "true" {
			return fieldError(name)
		}
		return nil
	}
	if err := validateWireValue(child, field.Type); err != nil {
		return fmtField(name, err)
	}
	return nil
}

func validateWireSlice(value any, elemType reflect.Type) error {
	items, ok := value.([]any)
	if !ok {
		return fieldError("array")
	}
	for _, item := range items {
		if err := validateWireValue(item, elemType); err != nil {
			return err
		}
	}
	return nil
}

func validateWireMap(value any, elemType reflect.Type) error {
	fields, ok := value.(map[string]any)
	if !ok {
		return fieldError("object")
	}
	for _, child := range fields {
		if err := validateWireValue(child, elemType); err != nil {
			return err
		}
	}
	return nil
}
func fmtField(name string, err error) error { return errors.New(name + ": " + err.Error()) }

// optionalText omits unset optional request fields.
func optionalText(text string) *string {
	if text == "" {
		return nil
	}
	return &text
}

// pages yields each page fetch returns until one names no next page. It ends
// after yielding an error, which a page naming an earlier one is too.
func pages[Page any](fetch func(next *string) (Page, *string, error)) iter.Seq2[Page, error] {
	return func(yield func(Page, error) bool) {
		var cursor *string
		seen := map[string]bool{}
		for {
			page, next, err := fetch(cursor)
			if err == nil && next != nil && seen[*next] {
				err = fieldError("page cursor")
			}
			if !yield(page, err) || err != nil || next == nil {
				return
			}
			seen[*next] = true
			cursor = next
		}
	}
}

// The transfer types use the generated OpenAPI contract types.
type (
	// TransferPreflight says whether a session can move to another daemon,
	// and why not when it cannot.
	TransferPreflight = protocol.TransferPreflight
	// RunsThere is whether one moving session can run on the target with its
	// own profile and model.
	RunsThere = protocol.TransferRunsThere
	// Move is one session's transfer to another daemon, as the source daemon
	// drives it.
	Move = protocol.Move
	// MoveBinding is one schedule, heartbeat, webhook or discord bot that a
	// move in checklist disarms on the daemon it leaves.
	MoveBinding = protocol.MoveBinding
	// SessionMovePending marks a session whose move waits in checklist: the
	// target is live and this copy still runs until the move is finished.
	SessionMovePending = protocol.SessionMovePending
)

// The refusals of a target that can't take what the source sends; each
// detail is the target's own words, naming the first thing it lacks.
const (
	// TransferTargetOlder is a target too old for a table, column or
	// version the source sends. Moves go only from an older daemon to a
	// newer one.
	TransferTargetOlder = "transfer_target_older"
	// TransferUnsupported is a target without an extension or table the
	// source sends, at staging: it is older, or the extension failed to load
	// there, and a target from before TransferExtensionUnavailable can't say
	// which.
	TransferUnsupported = "transfer_unsupported"
	// TransferExtensionUnavailable is a target whose extension is built in
	// but failed to load, so updating albedo there is not the remedy.
	TransferExtensionUnavailable = "transfer_extension_unavailable"
)

// SessionMoved is the record a moved session keeps on the daemon it left.
type SessionMoved = protocol.SessionMoved

// Computers reads the linked computers and the one asking to join.
func Computers(ctx context.Context, conn *Connection) (protocol.MeshMembership, error) {
	return requestJSON[protocol.MeshMembership](ctx, conn, operation{Name: "read linked computers", BuildRequest: protocol.NewGetMeshMembershipRequest(), Policy: readRecovery})
}

// joinWithin outlasts the daemon's own wait for the other computer.
const joinWithin = 50 * time.Second

// InviteComputer creates a ticket. An empty name keeps the hostname.
func InviteComputer(ctx context.Context, conn *Connection, name string) (protocol.MeshInvitation, error) {
	return requestJSON[protocol.MeshInvitation](ctx, conn, operation{Name: "create ticket", BuildRequest: protocol.NewPostMeshInvitationRequest(), Body: protocol.MeshInvitationRequest{Name: optionalText(name)}, Policy: noRecovery, Timeout: joinWithin})
}

func JoinComputer(ctx context.Context, conn *Connection, ticket, name string) (protocol.MeshJoin, error) {
	return requestJSON[protocol.MeshJoin](ctx, conn, operation{Name: "join computer", BuildRequest: protocol.NewPostMeshJoinRequest(), Body: protocol.MeshJoinRequest{Ticket: ticket, Name: optionalText(name)}, Policy: noRecovery, Timeout: joinWithin})
}

func AcceptComputer(ctx context.Context, conn *Connection, code string) (protocol.MeshMachine, error) {
	return requestJSON[protocol.MeshMachine](ctx, conn, operation{Name: "link computer", BuildRequest: protocol.NewPostMeshAcceptRequest(), Body: protocol.MeshAcceptRequest{Code: code}, Policy: noRecovery, Timeout: joinWithin})
}

func RemoveComputer(ctx context.Context, conn *Connection, id string) (protocol.MeshMachine, error) {
	return requestJSON[protocol.MeshMachine](ctx, conn, operation{Name: "remove computer", BuildRequest: protocol.NewDeleteMeshMachineRequest(id), Policy: noRecovery})
}

func Replicate(ctx context.Context, conn *Connection, id string, peers []string) (protocol.MeshReplication, error) {
	return requestJSON[protocol.MeshReplication](ctx, conn, operation{Name: "set replication", BuildRequest: protocol.NewPutMeshReplicationRequest(id), Body: protocol.MeshReplicationRequest{Peers: peers}, Policy: noRecovery})
}

func GitStatus(ctx context.Context, conn *Connection, session, remote string) (protocol.MeshGitStatus, error) {
	return handoff[protocol.MeshGitStatus](ctx, conn, protocol.MeshGitStatusRequest{Op: "git-status", Session: session, Remote: &remote})
}

func GitHandoff(ctx context.Context, conn *Connection, req protocol.MeshGitHandoffRequest) (protocol.MeshGitHandoff, error) {
	req.Op = "git-handoff"
	return handoff[protocol.MeshGitHandoff](ctx, conn, req)
}

func handoff[T any](ctx context.Context, conn *Connection, req any) (T, error) {
	return requestJSON[T](ctx, conn, operation{Name: "git handoff", BuildRequest: protocol.NewPostMeshHandoffRequest(), Body: req, Policy: noRecovery, Timeout: 190 * time.Second})
}

// PreflightTransfer asks whether session id can move to target
// ([user@]host:/abs). The daemon answers within about ten seconds.
func PreflightTransfer(ctx context.Context, conn *Connection, id, target string) (TransferPreflight, error) {
	return requestJSON[TransferPreflight](ctx, conn, operation{Name: "check transfer", BuildRequest: protocol.NewGetTransferPreflightRequest(&protocol.GetTransferPreflightParams{SessionID: id, Target: target}), Policy: noRecovery, Timeout: 15 * time.Second})
}

// MoveToDaemon starts moving session id and its descendants to the daemon on
// target's host. profiles names the target profile, by session id, for each
// session whose own profile the target lacks.
func MoveToDaemon(ctx context.Context, conn *Connection, id, transferID, target string, profiles map[string]string) (Move, error) {
	return requestJSON[Move](ctx, conn, operation{Name: "move session", Body: protocol.MoveSessionToDaemonJSONRequestBody{TransferID: transferID, Target: target, Profiles: profiles}, BuildRequest: protocol.NewMoveSessionToDaemonRequest(id), Policy: noRecovery, Statuses: []int{200, 202}})
}

// GetTransfer reads a move's state.
func GetTransfer(ctx context.Context, conn *Connection, transferID string) (Move, error) {
	return requestJSON[Move](ctx, conn, operation{Name: "read transfer", BuildRequest: protocol.NewGetTransferRequest(transferID), Policy: readRecovery})
}

// FinishTransfer disarms a move's bindings here and marks its sessions moved.
// It returns the move after the attempt: active, or still in checklist with
// each binding's status and the error when some could not be disarmed.
func FinishTransfer(ctx context.Context, conn *Connection, transferID string) (Move, error) {
	return requestJSON[Move](ctx, conn, operation{Name: "finish move", BuildRequest: protocol.NewFinishTransferRequest(transferID), Policy: noRecovery})
}
