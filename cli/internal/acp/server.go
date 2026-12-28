// Package acp serves editor requests over the Agent Client Protocol.
package acp

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"path/filepath"
	"slices"
	"sync"
	"time"
	"unicode/utf8"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	sdk "github.com/coder/acp-go-sdk"
)

type Backend interface {
	Catalog(context.Context) (app.ACPSettings, error)
	Refresh(context.Context, string, app.ACPSettings) (app.ACPSettings, error)
	Settings(context.Context, string) (app.ACPSettings, error)
	SetModel(context.Context, string, string) error
	SetEffort(context.Context, string, string) error
	SetContextWindow(context.Context, string, *int) error
	SetCompactionStrategy(context.Context, string, *string) error
	Compact(context.Context, string) (daemon.CompactionResult, error)
	Delete(context.Context, string) error
	List(context.Context, *string, *string) (protocol.SessionPage, error)
	History(context.Context, string, daemon.ACPHistoryCursor, int64) ([]daemon.StreamEvent, daemon.ACPHistoryCursor, error)
	Cancel(context.Context, string, string) (protocol.InputCancellation, error)
	New(context.Context, string, []protocol.ACPMCPServer) (protocol.ACPAttachment, error)
	Resume(context.Context, string, string, []protocol.ACPMCPServer) (protocol.ACPAttachment, error)
	Prepare(string, []json.RawMessage, string) (*daemon.OperationHandle, error)
	Submit(context.Context, *daemon.OperationHandle) error
	Renew(context.Context, string) error
	Release(context.Context, string) error
	Observer(string, protocol.Cursor) *daemon.ChatClient
}

type Connector func(context.Context, string) (Backend, error)

func AppConnector(service *app.Service) Connector {
	return func(ctx context.Context, token string) (Backend, error) { return service.ConnectACP(ctx, token) }
}

// sessionIO is the editor transport and daemon client shared by the adapter
// and its attached sessions. Routing and attachment ownership stay with adapter.
type sessionIO struct {
	diagnostics io.Writer
	cancel      context.CancelFunc
	writer      *writer
}

type adapter struct {
	sessionIO

	backend           Backend
	ctx               context.Context
	connect           Connector
	sessions          map[string]*session
	attachmentTails   map[string]chan struct{}
	recoveringPrompts map[string]*request
	watch             streamFunc
	token             string
	workers           sync.WaitGroup
	setupMu           sync.Mutex
	mu                sync.Mutex
	v2                bool
	used              bool
	initialized       bool // owned by the stdio reader
	capabilities      clientCapabilities
}

func Run(ctx context.Context, input io.Reader, output, diagnostics io.Writer, version string, connect Connector) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	token := make([]byte, 32)
	if _, err := rand.Read(token); err != nil {
		return err
	}
	a := &adapter{
		cancel: cancel, writer: newWriter(output), diagnostics: diagnostics,
		ctx: ctx, connect: connect, token: base64.RawURLEncoding.EncodeToString(token), sessions: map[string]*session{},
	}
	return a.serve(input, version)
}

func (a *adapter) serve(input io.Reader, version string) error {
	go a.writer.run(a.ctx)
	lines, readDone := startLineScanner(a.ctx, input)
	defer a.release(a.ctx)
	for {
		select {
		case <-a.ctx.Done():
			return writerOrContextError(a.ctx, a.writer)
		case <-a.writer.done:
			return writerOrContextError(a.ctx, a.writer)
		case err := <-readDone:
			if err != nil {
				return err
			}
			return flushWriterOnEOF(a.ctx, a.writer)
		case line := <-lines:
			a.dispatchLine(line, version)
		}
	}
}

func startLineScanner(ctx context.Context, input io.Reader) (<-chan []byte, <-chan error) {
	lines := make(chan []byte)
	readDone := make(chan error, 1)
	go func() {
		scanner := bufio.NewScanner(input)
		scanner.Buffer(make([]byte, 4096), 100*1024*1024)
		for scanner.Scan() {
			line := slices.Clone(scanner.Bytes())
			select {
			case lines <- line:
			case <-ctx.Done():
				return
			}
		}
		readDone <- scanner.Err()
	}()
	return lines, readDone
}

func writerOrContextError(ctx context.Context, out *writer) error {
	if failure := out.failure(); failure != nil {
		return failure
	}
	return ctx.Err()
}

func flushWriterOnEOF(ctx context.Context, out *writer) error {
	barrier := out.flush()
	select {
	case <-barrier:
		return nil
	case <-out.done:
		return out.failure()
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (a *adapter) dispatchLine(line []byte, version string) {
	message, failure := parse(line)
	if failure != nil {
		if failure.Code == -32602 && message.ID == nil {
			return
		}
		a.respond(message.ID, nil, failure)
		return
	}
	a.handle(message, version)
}

func (a *adapter) handle(message request, version string) {
	switch {
	case message.Method == "":
		return
	case message.Method == methodInitialize && message.ID != nil:
		a.initialize(message, version)
	case !a.initialized:
		if message.ID != nil {
			a.respond(message.ID, nil, problem(-32600, "not_initialized", "Initialize the connection first"))
		}
	case message.Method == methodCancel && message.ID == nil:
		a.cancelNotification(message)
	case message.ID == nil:
		return
	default:
		a.dispatchRoute(message)
	}
}

type requestRoute struct {
	run     func(request)
	worker  bool
	ordered bool
}

func (a *adapter) routeForMethod(name method) requestRoute {
	switch name {
	case methodAuthenticate:
		return requestRoute{run: a.refuseAuthentication}
	case methodList:
		return requestRoute{run: a.list, worker: true}
	case methodNew:
		return requestRoute{run: a.setup, worker: true}
	case methodResume, methodLoad:
		return requestRoute{run: a.setup, worker: true, ordered: true}
	case methodConfig:
		return requestRoute{run: a.setConfigOption, worker: true, ordered: true}
	case methodClose:
		return requestRoute{run: a.closeSession, worker: true, ordered: true}
	case methodDelete:
		return requestRoute{run: a.deleteSession, worker: true, ordered: true}
	case methodPrompt:
		return requestRoute{run: a.prompt}
	case methodInitialize, methodCancel:
		// Initialization and cancel notifications are handled by handle.
		return requestRoute{}
	default:
		return requestRoute{}
	}
}

func (a *adapter) refuseAuthentication(message request) {
	a.respond(message.ID, nil, invalidParams("No authentication methods are available"))
}

func (a *adapter) dispatchRoute(message request) {
	a.used = true
	route := a.routeForMethod(message.Method)
	if route.run == nil || a.v2 && (message.Method == methodLoad || message.Method == methodAuthenticate) {
		a.respond(message.ID, nil, unknownMethod())
		return
	}
	switch {
	case route.ordered:
		// Reserve the session's place on the reader before starting a worker.
		a.workers.Go(a.reserve(message, route.run))
	case route.worker:
		a.workers.Go(func() { route.run(message) })
	default:
		route.run(message)
	}
}

func (a *adapter) initialize(message request, version string) {
	var params struct {
		ProtocolVersion *int `json:"protocolVersion"`
	}
	if json.Unmarshal(message.Params, &params) != nil || params.ProtocolVersion == nil || *params.ProtocolVersion < 0 || *params.ProtocolVersion > 65535 {
		a.respond(message.ID, nil, invalidParams("protocolVersion must be an integer between 0 and 65535"))
		return
	}
	if a.used && (a.v2 || *params.ProtocolVersion >= 2) {
		a.respond(message.ID, nil, problem(-32600, "already_initialized", "Connection already in use"))
		return
	}
	if *params.ProtocolVersion == 0 {
		p := problem(-32022, "unsupported_version", "Unsupported protocol version")
		p.Data["requested"] = 0
		p.Data["supported"] = []int{1, 2}
		a.respond(message.ID, nil, p)
		return
	}
	a.mu.Lock()
	if !a.used {
		a.v2 = *params.ProtocolVersion >= 2
	}
	a.initialized = true
	a.capabilities = decodeClientCapabilities(message.Params)
	a.mu.Unlock()
	if message.ID != nil {
		if a.v2 {
			a.respond(message.ID, initializeV2(version), nil)
		} else {
			a.respond(message.ID, initialize(version), nil)
		}
	}
}

func (out *sessionIO) response(id json.RawMessage, result any, failure error) map[string]any {
	if id == nil {
		id = json.RawMessage("null")
	}
	message := map[string]any{"jsonrpc": "2.0", "id": id}
	if failure == nil {
		message["result"] = result
		return message
	}
	var rpc *rpcError
	if !errors.As(failure, &rpc) {
		rpc = internalError(failure.Error())
		if api, ok := errors.AsType[*daemon.APIError](failure); ok {
			rpc = daemonProblem(api)
		}
		if mismatch, ok := errors.AsType[*daemon.CompatibilityError](failure); ok {
			rpc = problem(-32603, "daemon_incompatible", mismatch.Error()+" Use matching Albedo builds for the daemon and editor, then relaunch the ACP adapter.")
		}
		if mismatch, ok := errors.AsType[*daemon.APIMismatchError](failure); ok {
			rpc = problem(-32603, "daemon_incompatible", fmt.Sprintf("Daemon API %.12s differs from editor adapter API %.12s. Use matching Albedo builds, then relaunch the ACP adapter.", mismatch.Daemon, mismatch.Client))
		}
	}
	message["error"] = rpc
	return message
}

func missingSession(err error) bool {
	api, ok := errors.AsType[*daemon.APIError](err)
	return ok && (api.Code == "session_not_found" || api.Code == "not_found")
}

func daemonProblem(api *daemon.APIError) *rpcError {
	switch api.Code {
	case "provider_missing", "provider_unconfigured":
		rpc := problem(-32000, "provider_missing", "No model provider is configured.")
		rpc.Data["instruction"] = "Run `albedo login` in a terminal, then try again."
		return rpc
	case "session_not_found", "not_found":
		return problem(-32002, "session_not_found", api.Message)
	case "daemon_incompatible":
		return problem(-32603, api.Code, api.Message)
	}
	if api.StatusCode >= 500 {
		return problem(-32603, api.Code, api.Message)
	}
	return problem(-32602, api.Code, api.Message)
}

func (out *sessionIO) respond(id json.RawMessage, result any, failure error) {
	out.send(out.response(id, result, failure))
}

func (out *sessionIO) send(message any) {
	_, _ = out.enqueue(message, false)
}

func (out *sessionIO) enqueue(message any, barrier bool) (<-chan struct{}, error) {
	written, err := out.writer.enqueue(message, barrier)
	if err != nil {
		out.cancel()
	}
	return written, err
}

func (out *sessionIO) writerDone() <-chan struct{} { return out.writer.done }

func (out *sessionIO) writerFailure() error { return out.writer.failure() }

func (out *sessionIO) sendText(chunk textChunk) {
	if err := out.writer.enqueueText(chunk); err != nil {
		out.cancel()
	}
}

func (out *sessionIO) sendNotice(messages func(int) []any) {
	if err := out.writer.enqueueNotice(messages); err != nil {
		out.cancel()
	}
}

type newSessionResult struct {
	Options   any    `json:"configOptions"`
	SessionID string `json:"sessionId,omitempty"`
}

func (a *adapter) setup(message request) {
	params, servers, replay, failure := a.parseSetupRequest(message)
	if failure != nil {
		a.respond(message.ID, nil, failure)
		return
	}
	if err := a.connectBackend(); err != nil {
		a.respond(message.ID, nil, err)
		return
	}
	catalog, err := a.backend.Catalog(a.ctx)
	if err != nil {
		a.respond(message.ID, nil, err)
		return
	}
	attachment, prior, err := a.attachSession(message.Method, params, servers)
	if err != nil {
		a.respond(message.ID, nil, err)
		return
	}
	settings, err := a.backend.Refresh(a.ctx, attachment.SessionID, catalog)
	if err != nil {
		setupFailed(a.backend, prior, attachment.SessionID)
		a.respond(message.ID, nil, err)
		return
	}
	a.stopPrior(attachment.SessionID)
	loading := message.Method == methodLoad || a.v2 && message.Method == methodResume
	current := a.buildAttachedSession(attachment, params.cwd, servers, settings, replay, loading)
	a.activateAttachedSession(message, current, loading)
}

func (a *adapter) parseSetupRequest(message request) (setupParams, []protocol.ACPMCPServer, bool, error) {
	var replay bool
	if a.v2 {
		var failure error
		replay, failure = v2Setup(message)
		if failure != nil {
			return setupParams{}, nil, false, failure
		}
	}
	params, refusal := parseSetup(message)
	if refusal != nil {
		return setupParams{}, nil, false, refusal
	}
	servers, refusal := a.decodeMCPServers(params.mcpServers)
	if refusal != nil {
		return setupParams{}, nil, false, refusal
	}
	return params, servers, replay, nil
}

func (a *adapter) attachSession(reqMethod method, params setupParams, servers []protocol.ACPMCPServer) (protocol.ACPAttachment, *session, error) {
	if reqMethod == methodNew {
		attachment, err := a.backend.New(a.ctx, params.cwd, servers)
		return attachment, nil, err
	}
	prior := a.pausePrior(params.sessionID)
	attachment, err := a.backend.Resume(a.ctx, params.sessionID, params.cwd, servers)
	if missingSession(err) {
		err = noSession(params.sessionID)
	}
	if err != nil && prior != nil {
		prior.resumeObservation()
	}
	return attachment, prior, err
}

func (a *adapter) buildAttachedSession(
	attachment protocol.ACPAttachment,
	cwd string,
	servers []protocol.ACPMCPServer,
	settings app.ACPSettings,
	replay, loading bool,
) *session {
	current := a.newSession(attachment)
	a.reportSettings(attachment.SessionID, settings)
	current.configureAttachment(cwd, servers, settings, a.v2, replay, loading)
	return current
}

func (s *session) configureAttachment(cwd string, servers []protocol.ACPMCPServer, settings app.ACPSettings, v2, replay, loading bool) {
	s.cwd, s.servers = cwd, servers
	s.settings = settings
	s.v2 = v2
	s.replayV2 = replay
	if s.v2 && !replay {
		s.keyHistoryCutoff = s.historyCutoff
	}
	if s.v2 {
		for _, id := range s.inherited {
			s.rememberInput(id)
		}
	}
	if loading {
		s.pauseObservation()
		for id := range s.boundaries {
			s.withheld[id] = true
		}
	}
}

func (s *session) configureEditor(capabilities clientCapabilities, v2 bool) {
	s.compactionEnabled = capabilities.compaction
	s.notices = capabilities.notices
	s.planUpdates = v2 || capabilities.plan
}

func (a *adapter) activateAttachedSession(message request, current *session, loading bool) {
	a.mu.Lock()
	current.configureEditor(a.capabilities, a.v2)
	a.sessions[current.id] = current
	if loading {
		current.start()
		a.mu.Unlock()
		if err := current.load(message); err != nil {
			a.discard(current)
			a.respond(message.ID, nil, err)
		}
		return
	}
	result := newSessionResult{Options: current.wireOptions(configOptions(current.settings))}
	if message.Method == methodNew {
		result.SessionID = current.id
	}
	a.respond(message.ID, result, nil)
	current.announceWarnings()
	current.start()
	a.mu.Unlock()
}

func setupFailed(backend Backend, prior *session, id string) {
	if prior != nil {
		prior.resumeObservation()
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = backend.Release(ctx, id)
}

func (a *adapter) discard(current *session) {
	current.stop()
	a.mu.Lock()
	if a.sessions[current.id] == current {
		delete(a.sessions, current.id)
	}
	a.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = a.backend.Release(ctx, current.id)
}

func (a *adapter) prompt(message request) {
	var params struct {
		SessionID string            `json:"sessionId"`
		Prompt    []json.RawMessage `json:"prompt"`
	}
	if err := decodeParams(message.Params, &params); err != nil {
		a.respond(message.ID, nil, invalidParams(err.Error()))
		return
	}
	blocks, err := translatePrompt(params.Prompt)
	if err != nil {
		a.respond(message.ID, nil, invalidParams(err.Error()))
		return
	}
	// Ordinary prompts and cancellation stay on the reader. Only a prompt
	// waiting for reattachment needs a worker and an ordered setup slot.
	a.mu.Lock()
	current := a.sessions[params.SessionID]
	switch {
	case current == nil:
		a.mu.Unlock()
		a.respond(message.ID, nil, noSession(params.SessionID))
		return
	case a.recoveringPrompts[params.SessionID] != nil:
		a.mu.Unlock()
		a.respond(message.ID, nil, refuseBusy("A prompt is waiting for reconnection"))
		return
	case current.prompt(message, blocks):
		a.mu.Unlock()
		return
	}
	if a.recoveringPrompts == nil {
		a.recoveringPrompts = make(map[string]*request)
	}
	a.recoveringPrompts[params.SessionID] = &message
	a.mu.Unlock()
	a.workers.Go(a.reserve(message, func(_ request) {
		a.mu.Lock()
		pending := a.recoveringPrompts[params.SessionID] == &message
		a.mu.Unlock()
		if !pending {
			return
		}
		current, err := a.forInput(params.SessionID)
		a.mu.Lock()
		defer a.mu.Unlock()
		if a.recoveringPrompts[params.SessionID] != &message {
			return // cancelled before admission
		}
		delete(a.recoveringPrompts, params.SessionID)
		if err != nil {
			a.respond(message.ID, nil, err)
		} else if !current.prompt(message, blocks) {
			a.respond(message.ID, nil, uncertain("The session disconnected again; retry this prompt"))
		}
	}))
}

func (a *adapter) cancelNotification(message request) {
	var params struct {
		SessionID string `json:"sessionId"`
	}
	if decodeParams(message.Params, &params) != nil {
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if pending := a.recoveringPrompts[params.SessionID]; pending != nil {
		delete(a.recoveringPrompts, params.SessionID)
		a.respond(pending.ID, promptCancelled(), nil)
	}
	if current := a.sessions[params.SessionID]; current != nil {
		current.cancelPrompt()
	}
}

func (a *adapter) closeSession(message request) {
	id, failure := a.sessionParam(message)
	if failure != nil {
		a.respond(message.ID, nil, failure)
		return
	}
	if !fullSessionID(id) {
		a.respond(message.ID, struct{}{}, nil)
		return
	}
	ctx, cancel := context.WithTimeout(a.ctx, 3*time.Second)
	defer cancel()
	if current := a.attached(id); current != nil {
		if err := current.cancelForClose(ctx); err != nil {
			a.respond(message.ID, nil, err)
			return
		}
	}
	a.detach(id)
	if err := a.backend.Release(ctx, id); err != nil && !missingSession(err) {
		a.respond(message.ID, nil, err)
		return
	}
	a.respond(message.ID, struct{}{}, nil)
}

func (a *adapter) deleteSession(message request) {
	id, failure := a.sessionParam(message)
	if failure != nil {
		a.respond(message.ID, nil, failure)
		return
	}
	// Delete first: a refused or partial delete must leave the editor's session
	// usable, so detaching is the last thing a successful delete does.
	if !fullSessionID(id) {
		a.respond(message.ID, struct{}{}, nil)
		return
	}
	if a.v2 {
		if s := a.attached(id); s != nil {
			ctx, cancel := context.WithTimeout(a.ctx, 3*time.Second)
			defer cancel()
			if err := s.cancelForClose(ctx); err != nil {
				a.respond(message.ID, nil, err)
				return
			}
		}
	}
	if err := a.backend.Delete(a.ctx, id); err != nil && !missingSession(err) {
		a.respond(message.ID, nil, err)
		return
	}
	a.detach(id)
	a.respond(message.ID, struct{}{}, nil)
}

func (a *adapter) sessionParam(message request) (string, error) {
	var params struct {
		SessionID string `json:"sessionId"`
	}
	if decodeParams(message.Params, &params) != nil || params.SessionID == "" {
		return "", invalidParams("A full session ID is required")
	}
	if fullSessionID(params.SessionID) {
		if err := a.connectBackend(); err != nil {
			return "", err
		}
	}
	return params.SessionID, nil
}

func (a *adapter) detach(id string) {
	a.mu.Lock()
	current := a.sessions[id]
	delete(a.sessions, id)
	a.mu.Unlock()
	if current == nil {
		return
	}
	current.mu.Lock()
	current.fail("The editor closed this session")
	current.stop()
	current.mu.Unlock()
}

func (a *adapter) release(ctx context.Context) {
	a.cancel()
	a.workers.Wait()
	a.mu.Lock()
	defer a.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Second)
	defer cancel()
	for id, current := range a.sessions {
		current.stop()
		_ = a.backend.Release(ctx, id)
	}
}

func (a *adapter) reserve(message request, run func(request)) func() {
	var params struct {
		SessionID string `json:"sessionId"`
	}
	_ = json.Unmarshal(message.Params, &params)
	a.mu.Lock()
	if a.attachmentTails == nil {
		a.attachmentTails = map[string]chan struct{}{}
	}
	prior := a.attachmentTails[params.SessionID]
	done := make(chan struct{})
	a.attachmentTails[params.SessionID] = done
	a.mu.Unlock()
	return func() {
		if prior != nil {
			<-prior
		}
		defer func() {
			a.mu.Lock()
			if a.attachmentTails[params.SessionID] == done {
				delete(a.attachmentTails, params.SessionID)
			}
			close(done)
			a.mu.Unlock()
		}()
		run(message)
	}
}

func (a *adapter) connectBackend() error {
	a.setupMu.Lock()
	defer a.setupMu.Unlock()
	if a.backend != nil {
		return nil
	}
	backend, err := a.connect(a.ctx, a.token)
	if err != nil {
		return err
	}
	a.backend = backend
	return nil
}

// reportSettings says why a selector may be shorter than expected: a provider
// catalogue that could not be read, or a model with no reasoning levels.
func (a *adapter) reportSettings(id string, settings app.ACPSettings) {
	for _, note := range settings.Notes {
		a.note("session %s: %s", id, note)
	}
	if settings.Model != "" && len(settings.EffortLevels()) == 0 {
		a.note("session %s: model %s reports no reasoning levels", id, settings.Model)
	}
}

func (out *sessionIO) writeDiagnostic(message string) {
	if out.diagnostics != nil {
		_, _ = fmt.Fprintln(out.diagnostics, message)
	}
}

func (out *sessionIO) note(format string, args ...any) {
	if out.diagnostics == nil {
		return
	}
	_, _ = fmt.Fprintf(out.diagnostics, "acp: "+format+"\n", args...)
}

func (a *adapter) attached(id string) *session {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.sessions[id]
}

func (a *adapter) stopPrior(id string) {
	a.mu.Lock()
	prior := a.sessions[id]
	delete(a.sessions, id)
	a.mu.Unlock()
	if prior != nil {
		prior.mu.Lock()
		prior.fail("Attachment resumed by this connection")
		prior.stop()
		prior.mu.Unlock()
	}
}

func (a *adapter) pausePrior(id string) *session {
	prior := a.attached(id)
	if prior != nil {
		prior.pauseObservation()
	}
	return prior
}

type method string

const (
	methodInitialize   method = sdk.AgentMethodInitialize
	methodAuthenticate method = sdk.AgentMethodAuthenticate
	methodPrompt       method = sdk.AgentMethodSessionPrompt
	methodCancel       method = sdk.AgentMethodSessionCancel
	methodList         method = sdk.AgentMethodSessionList
	methodNew          method = sdk.AgentMethodSessionNew
	methodResume       method = sdk.AgentMethodSessionResume
	methodLoad         method = sdk.AgentMethodSessionLoad
	methodClose        method = sdk.AgentMethodSessionClose
	methodDelete       method = sdk.AgentMethodSessionDelete
	methodConfig       method = sdk.AgentMethodSessionSetConfigOption
)

type rpcError struct {
	Data    map[string]any `json:"data,omitempty"`
	Message string         `json:"message"`
	Code    int            `json:"code"`
}

func (e *rpcError) Error() string { return e.Message }

func problem(code int, reason, message string) *rpcError {
	return &rpcError{Code: code, Message: message, Data: map[string]any{"reason": reason}}
}

type request struct {
	Result  json.RawMessage `json:"result"`
	Error   json.RawMessage `json:"error"`
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  method          `json:"method"`
	Params  json.RawMessage `json:"params"`
}

func parse(line []byte) (request, *rpcError) {
	var message request
	if !utf8.Valid(line) || !json.Valid(line) {
		return message, problem(-32700, "parse_error", "Malformed JSON")
	}
	if json.Unmarshal(line, &message) != nil || message.JSONRPC != "2.0" {
		return request{}, problem(-32600, "invalid_request", "Invalid JSON-RPC request")
	}
	if message.Method == "" {
		if message.ID == nil || (message.Result == nil) == (message.Error == nil) {
			return request{}, problem(-32600, "invalid_request", "Invalid JSON-RPC response")
		}
		return message, nil
	}
	if message.ID != nil {
		var value any
		decoder := json.NewDecoder(bytes.NewReader(message.ID))
		decoder.UseNumber()
		if decoder.Decode(&value) != nil {
			return request{}, problem(-32600, "invalid_request", "Invalid request id")
		}
		switch value.(type) {
		case string, json.Number:
		default:
			return request{}, problem(-32600, "invalid_request", "Invalid request id")
		}
	}
	if len(message.Params) > 0 && message.Params[0] != '{' {
		return message, problem(-32602, "invalid_params", "Parameters must be an object")
	}
	return message, nil
}

func initialize(version string) sdk.InitializeResponse {
	return sdk.InitializeResponse{
		ProtocolVersion: sdk.ProtocolVersionNumber,
		AgentCapabilities: sdk.AgentCapabilities{
			LoadSession: true, PromptCapabilities: sdk.PromptCapabilities{Image: true, EmbeddedContext: true},
			McpCapabilities: sdk.McpCapabilities{Http: true},
			SessionCapabilities: sdk.SessionCapabilities{
				Resume: &sdk.SessionResumeCapabilities{},
				List:   &sdk.SessionListCapabilities{},
				Close:  &sdk.SessionCloseCapabilities{},
				Delete: &sdk.SessionDeleteCapabilities{},
			},
		},
		AuthMethods: []sdk.AuthMethod{},
		AgentInfo:   &sdk.Implementation{Name: "albedo", Title: new("albedo"), Version: version},
	}
}

type clientCapabilities struct {
	compaction bool
	notices    bool
	plan       bool
}

func decodeClientCapabilities(params json.RawMessage) clientCapabilities {
	var payload struct {
		ClientCapabilities struct {
			Plan    json.RawMessage `json:"plan"`
			Session struct {
				Compaction json.RawMessage `json:"compaction"`
				Notices    json.RawMessage `json:"notices"`
			} `json:"session"`
		} `json:"clientCapabilities"`
	}
	if json.Unmarshal(params, &payload) != nil {
		return clientCapabilities{}
	}
	session := payload.ClientCapabilities.Session
	return clientCapabilities{
		plan:       advertised(payload.ClientCapabilities.Plan),
		compaction: advertised(session.Compaction),
		notices:    advertised(session.Notices),
	}
}

// advertised is whether a capability is given as an object.
func advertised(capability json.RawMessage) bool {
	return len(capability) > 0 && capability[0] == '{'
}

func decodeParams(raw json.RawMessage, target any) error {
	if len(raw) == 0 || string(raw) == "null" {
		return errors.New("missing parameters")
	}
	return json.Unmarshal(raw, target)
}

const (
	resumeForPrompt = "Resume the session before sending another prompt"
	resumeForConfig = "Resume the session before changing its configuration"
)

func invalidParams(message string) *rpcError { return problem(-32602, "invalid_params", message) }
func refuseBusy(message string) *rpcError    { return problem(-32602, "busy", message) }

func unknownMethod() *rpcError {
	return problem(-32601, "method_not_found", "Unknown method")
}

func noSession(id string) *rpcError {
	err := problem(-32002, "session_not_found", "Session not found")
	err.Data["sessionId"] = id
	return err
}

func uncertain(message string) *rpcError {
	return problem(-32603, "observation_uncertain", message)
}

func internalError(message string) *rpcError {
	return problem(-32603, "internal_error", message)
}

type setupParams struct {
	cwd        string
	sessionID  string
	mcpServers []json.RawMessage
}

func parseSetup(message request) (setupParams, *rpcError) {
	var raw struct {
		Cwd        string            `json:"cwd"`
		SessionID  string            `json:"sessionId"`
		MCPServers []json.RawMessage `json:"mcpServers"`
	}
	if decodeParams(message.Params, &raw) != nil || !filepath.IsAbs(raw.Cwd) {
		return setupParams{}, invalidParams("cwd must be absolute")
	}
	if message.Method != methodNew && !fullSessionID(raw.SessionID) {
		if raw.SessionID == "" {
			return setupParams{}, invalidParams("A session ID is required")
		}
		return setupParams{}, noSession(raw.SessionID)
	}
	return setupParams{cwd: raw.Cwd, sessionID: raw.SessionID, mcpServers: raw.MCPServers}, nil
}

func (a *adapter) decodeMCPServers(raw []json.RawMessage) ([]protocol.ACPMCPServer, *rpcError) {
	servers := make([]protocol.ACPMCPServer, 0, len(raw))
	names := make(map[string]bool, len(raw))
	for i, item := range raw {
		server, keep, refusal := a.decodeMCPServer(i, item, names)
		if refusal != nil {
			return nil, refusal
		}
		if keep {
			servers = append(servers, server)
		}
	}
	return servers, nil
}

func (a *adapter) decodeMCPServer(index int, item json.RawMessage, names map[string]bool) (protocol.ACPMCPServer, bool, *rpcError) {
	var fields map[string]json.RawMessage
	var name string
	if json.Unmarshal(item, &fields) != nil || json.Unmarshal(fields["name"], &name) != nil || name == "" {
		return protocol.ACPMCPServer{}, false, invalidParams(fmt.Sprintf("mcpServers[%d].name must be a non-empty string", index))
	}
	if names[name] {
		return protocol.ACPMCPServer{}, false, problem(-32602, "mcp_overlay_conflict", fmt.Sprintf("Duplicate editor MCP server %q", name))
	}
	names[name] = true
	transport, refusal := a.resolveMCPTransport(name, fields)
	if refusal != nil {
		return protocol.ACPMCPServer{}, false, refusal
	}
	switch transport {
	case "sse":
		a.note("skipping MCP server %q: unsupported sse transport", name)
		return protocol.ACPMCPServer{}, false, nil
	case "http":
		server, err := decodeHTTP(name, fields)
		return server, err == nil, err
	default:
		server, err := decodeStdio(name, fields)
		return server, err == nil, err
	}
}

func (a *adapter) resolveMCPTransport(name string, fields map[string]json.RawMessage) (string, *rpcError) {
	if a.v2 {
		var kind string
		if json.Unmarshal(fields["type"], &kind) != nil || (kind != "stdio" && kind != "http") {
			return "", invalidParams(fmt.Sprintf("MCP server %q has an unsupported transport", name))
		}
		// Optional collections have an empty default in v2.
		for _, key := range []string{"args", "env", "headers"} {
			if fields[key] == nil {
				fields[key] = json.RawMessage("[]")
			}
		}
		return kind, nil
	}
	kind, present := fields["type"]
	if !present {
		return "", nil
	}
	var transport string
	if json.Unmarshal(kind, &transport) != nil || (transport != "http" && transport != "sse") {
		return "", invalidParams(fmt.Sprintf("MCP server %q has an unrecognized type", name))
	}
	return transport, nil
}

func decodeStdio(name string, fields map[string]json.RawMessage) (protocol.ACPMCPServer, *rpcError) {
	server := protocol.ACPMCPServer{Name: name, Args: []string{}, Env: []protocol.ACPEnvVariable{}}
	invalid := func(reason string) (protocol.ACPMCPServer, *rpcError) {
		return protocol.ACPMCPServer{}, invalidParams(fmt.Sprintf("MCP server %q: %s", name, reason))
	}
	if json.Unmarshal(fields["command"], &server.Command) != nil || !filepath.IsAbs(server.Command) {
		return invalid("command must be an absolute path")
	}
	var args []*string
	if json.Unmarshal(fields["args"], &args) != nil {
		return invalid("args must be an array of strings")
	}
	for i, arg := range args {
		if arg == nil {
			return invalid(fmt.Sprintf("args[%d] must be a string", i))
		}
		server.Args = append(server.Args, *arg)
	}
	var env []struct {
		Value *string `json:"value"`
		Name  string  `json:"name"`
	}
	if json.Unmarshal(fields["env"], &env) != nil {
		return invalid("env must contain string name/value pairs")
	}
	seen := make(map[string]bool, len(env))
	for i, pair := range env {
		if pair.Name == "" || pair.Value == nil || seen[pair.Name] {
			return invalid(fmt.Sprintf("env[%d] requires a unique non-empty name and a string value", i))
		}
		seen[pair.Name] = true
		server.Env = append(server.Env, protocol.ACPEnvVariable{Name: pair.Name, Value: *pair.Value})
	}
	return server, nil
}

func decodeHTTP(name string, fields map[string]json.RawMessage) (protocol.ACPMCPServer, *rpcError) {
	server := protocol.ACPMCPServer{Name: name, Type: "http", Headers: []protocol.ACPHTTPHeader{}}
	invalid := func(reason string) (protocol.ACPMCPServer, *rpcError) {
		return protocol.ACPMCPServer{}, invalidParams(fmt.Sprintf("MCP server %q: %s", name, reason))
	}
	if json.Unmarshal(fields["url"], &server.URL) != nil || server.URL == "" {
		return invalid("url must be a non-empty string")
	}
	var headers []struct {
		Value *string `json:"value"`
		Name  string  `json:"name"`
	}
	if json.Unmarshal(fields["headers"], &headers) != nil {
		return invalid("headers must contain string name/value pairs")
	}
	for i, pair := range headers {
		if pair.Name == "" || pair.Value == nil {
			return invalid(fmt.Sprintf("headers[%d] requires a non-empty name and a string value", i))
		}
		server.Headers = append(server.Headers, protocol.ACPHTTPHeader{Name: pair.Name, Value: *pair.Value})
	}
	return server, nil
}
