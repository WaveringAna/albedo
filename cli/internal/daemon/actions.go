package daemon

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/url"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"albedo/cli/internal/daemon/protocol"

	"github.com/google/uuid"
)

const completedActionTimeout = 200 * time.Second

type ReloadRequest struct{ Target string }

type SessionReloadResult struct {
	protocol.ReloadResult
}
type (
	KernelUpgradeResult protocol.KernelUpgradeResult
	KernelRestartResult protocol.KernelRestartResult
	CompactionResult    protocol.CompactionResult
)

func ReloadSession(ctx context.Context, conn *Connection, id string, request ReloadRequest) (SessionReloadResult, error) {
	var w protocol.ReloadResult
	err := executeMutation(ctx, conn, operation{Name: "reload session", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewReloadSessionRequestWithBody(base, id, "application/json", body)
	}, Body: protocol.ReloadRequest{Target: optionalText(request.Target)}, Policy: noRecovery, Timeout: completedActionTimeout}, []int{200}, func(data []byte, _ int) error {
		if err := decodeRequired(data, &w); err != nil {
			return err
		}
		if w.CachePolicy != nil && (w.CachePolicy.State != "refreshed" && w.CachePolicy.State != "failed" || (w.CachePolicy.State == "failed") != (w.CachePolicy.Failure != nil)) {
			return fieldError("cache policy reload outcome")
		}
		return nil
	})
	return SessionReloadResult{ReloadResult: w}, err
}

func (r SessionReloadResult) Message() string {
	var message strings.Builder
	base := "Reload completed."
	if r.Session != nil {
		if r.Session.State != "applied" {
			base = "Session reload " + r.Session.State + "."
		}
		if r.Session.RestartRequired {
			base += " Kernel restart required."
		}
		if r.Session.Failure != nil {
			base = r.Session.Failure.Detail
		}
	}
	message.WriteString(base)
	if r.Session != nil {
		for _, warning := range r.Session.Warnings {
			message.WriteByte(' ')
			message.WriteString(warning.Detail)
		}
	}
	for _, model := range r.Models {
		if model.Failure != nil {
			message.WriteByte(' ')
			message.WriteString(model.Failure.Detail)
		}
	}
	if r.CachePolicy != nil && r.CachePolicy.Failure != nil {
		message.WriteString(" Cache policy reload failed: ")
		message.WriteString(r.CachePolicy.Failure.Detail)
	}
	return message.String()
}

func UpgradeKernel(ctx context.Context, conn *Connection, id string) (KernelUpgradeResult, error) {
	var w protocol.KernelUpgradeResult
	err := executeMutation(ctx, conn, operation{Name: "upgrade kernel", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewUpgradeKernelRequestWithBody(base, id, "application/json", body)
	}, Body: struct{}{}, Policy: noRecovery, Timeout: completedActionTimeout}, []int{200}, func(data []byte, _ int) error {
		return decodeRequired(data, &w)
	})
	return KernelUpgradeResult(w), err
}

func (r KernelUpgradeResult) Message() string {
	var message strings.Builder
	fmt.Fprintf(&message, "Kernel %s; %d background jobs stopped.", r.State, len(r.StoppedJobs))
	for _, warning := range r.Warnings {
		message.WriteByte(' ')
		message.WriteString(warning.Detail)
	}
	if r.Failure != nil {
		message.WriteByte(' ')
		message.WriteString(r.Failure.Detail)
	}
	return message.String()
}

func RestartKernel(ctx context.Context, conn *Connection, id string) (KernelRestartResult, error) {
	var w protocol.KernelRestartResult
	err := executeMutation(ctx, conn, operation{Name: "restart kernel", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewRestartKernelRequestWithBody(base, id, "application/json", body)
	}, Body: struct{}{}, Policy: noRecovery, Timeout: completedActionTimeout}, []int{200}, func(data []byte, _ int) error {
		return decodeRequired(data, &w)
	})
	return KernelRestartResult(w), err
}

func (r KernelRestartResult) Message() string {
	return fmt.Sprintf("Kernel restarted; %d background jobs stopped, %d cells ended.", len(r.StoppedJobs), len(r.EndedCells))
}

func CompactSession(ctx context.Context, conn *Connection, id, strategy string) (CompactionResult, error) {
	return CompactSessionWithToken(ctx, conn, id, strategy, "")
}

type compactionClient struct{ session, token string }

type pendingCompaction struct {
	mu       sync.Mutex
	handle   *OperationHandle
	strategy string
}

// CompactSessionWithToken lets an ACP attachment holder compact its own session.
func CompactSessionWithToken(ctx context.Context, conn *Connection, id, strategy, token string) (CompactionResult, error) {
	ctx, cancel := context.WithTimeout(ctx, completedActionTimeout)
	defer cancel()
	key := compactionClient{id, token}
	pending, err := conn.acquirePendingCompaction(key)
	if err != nil {
		return CompactionResult{}, err
	}
	defer pending.mu.Unlock()
	resumed, err := conn.ensurePendingCompactionHandle(key, pending, strategy)
	if err != nil {
		return CompactionResult{}, err
	}
	handle := pending.handle
	if strategy != pending.strategy {
		return CompactionResult{}, fmt.Errorf("resolve compaction %s before changing its intent", handle.ID())
	}
	receipt, submitted, err := startOrResumeCompaction(ctx, conn, handle, resumed)
	if err != nil {
		if shouldClearPendingCompaction(submitted, err) {
			conn.retireCompaction(key, pending)
		}
		return CompactionResult{}, err
	}
	receipt, err = waitForCompactionReceipt(ctx, conn, handle, receipt)
	if err != nil {
		return CompactionResult{}, err
	}
	conn.retireCompaction(key, pending)
	if receipt.State == "interrupted" {
		return CompactionResult{}, fmt.Errorf("compaction %s was interrupted; inspect context before starting another action", handle.ID())
	}
	if receipt.Result == nil {
		return CompactionResult{}, fieldError("compaction result")
	}
	return CompactionResult(*receipt.Result), nil
}

func (c *Connection) retireCompaction(key compactionClient, pending *pendingCompaction) {
	c.compactions.CompareAndDelete(key, pending)
}

func (c *Connection) forgetAttachmentCompaction(session, token string) {
	c.compactions.Delete(compactionClient{session: session, token: token})
}

func (c *Connection) acquirePendingCompaction(key compactionClient) (*pendingCompaction, error) {
	entry, _ := c.compactions.LoadOrStore(key, &pendingCompaction{})
	pending, ok := entry.(*pendingCompaction)
	if !ok {
		return nil, errors.New("invalid pending compaction state")
	}
	if !pending.mu.TryLock() {
		return nil, errors.New("compaction is already being observed")
	}
	if active, loaded := c.compactions.Load(key); !loaded || active != pending {
		pending.mu.Unlock()
		return nil, errors.New("compaction has already been observed")
	}
	return pending, nil
}

func (c *Connection) ensurePendingCompactionHandle(key compactionClient, pending *pendingCompaction, strategy string) (bool, error) {
	if pending.handle != nil {
		return true, nil
	}
	handle, err := NewCompaction(key.session, strategy, key.token)
	if err != nil {
		c.compactions.CompareAndDelete(key, pending)
		return false, err
	}
	pending.handle = handle
	pending.strategy = strategy
	return false, nil
}

func startOrResumeCompaction(ctx context.Context, conn *Connection, handle *OperationHandle, resumed bool) (protocol.CompactionReceipt, bool, error) {
	if !resumed {
		receipt, err := SubmitCompaction(ctx, conn, handle)
		return receipt, true, err
	}
	receipt, err := ReadCompaction(ctx, conn, handle)
	if api, ok := errors.AsType[*APIError](err); ok && api.Code == "compaction_unknown" {
		receipt, err = SubmitCompaction(ctx, conn, handle)
		return receipt, true, err
	}
	return receipt, false, err
}

func shouldClearPendingCompaction(submitted bool, err error) bool {
	if !submitted {
		return false
	}
	_, uncertain := errors.AsType[*UncertainOutcomeError](err)
	return !uncertain && !IsOperationExpired(err)
}

func waitForCompactionReceipt(ctx context.Context, conn *Connection, handle *OperationHandle, receipt protocol.CompactionReceipt) (protocol.CompactionReceipt, error) {
	if receipt.State != "running" {
		return receipt, nil
	}
	receipt, err := waitForCompactionOverEvents(ctx, conn, handle, receipt)
	if err != nil {
		return protocol.CompactionReceipt{}, err
	}
	for delay := 200 * time.Millisecond; receipt.State == "running"; delay = min(2*time.Second, delay*2) {
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return protocol.CompactionReceipt{}, uncertainOperation(handle.operation, ctx.Err())
		case <-timer.C:
		}
		receipt, err = ReadCompaction(ctx, conn, handle)
		if err != nil {
			return protocol.CompactionReceipt{}, uncertainOperation(handle.operation, err)
		}
	}
	return receipt, nil
}

var errCompactionSettled = errors.New("compaction settled")

// waitForCompactionOverEvents rereads the receipt whenever the session's
// follow says the compaction may have changed. It returns the receipt as it
// stands when the follow cannot start or ends, and polling takes over.
func waitForCompactionOverEvents(ctx context.Context, conn *Connection, handle *OperationHandle, receipt protocol.CompactionReceipt) (protocol.CompactionReceipt, error) {
	targetURL := "/sessions/" + handle.sessionID + "/compactions/" + handle.id
	var readErr error
	_ = conn.followEvents(ctx, followCommand{Type: "session", SessionID: handle.sessionID, Tail: new(int64(0))}, nil, func(batch []byte) error {
		if !batchSignalsCompaction(batch, targetURL) {
			return nil
		}
		if receipt, readErr = ReadCompaction(ctx, conn, handle); readErr != nil {
			return readErr
		}
		if receipt.State != "running" {
			return errCompactionSettled
		}
		return nil
	})
	if readErr != nil {
		return protocol.CompactionReceipt{}, uncertainOperation(handle.operation, readErr)
	}
	return receipt, nil
}

func batchSignalsCompaction(raw []byte, targetURL string) bool {
	var wire struct {
		Events []struct {
			Type string          `json:"type"`
			Data json.RawMessage `json:"data"`
		} `json:"events"`
	}
	if json.Unmarshal(raw, &wire) != nil {
		return false
	}
	for _, event := range wire.Events {
		if event.Type == "reset" || event.Type == "failure" {
			return true
		}
		if event.Type != "invalidate" {
			continue
		}
		var data struct {
			Kind string `json:"kind"`
			URL  string `json:"url"`
		}
		if json.Unmarshal(event.Data, &data) == nil && data.Kind == "compaction" && data.URL == targetURL {
			return true
		}
	}
	return false
}

// NewCompaction freezes an identity and intent that can be retained across an
// uncertain response. SubmitCompaction may repeat only this same handle.
func NewCompaction(session, strategy, token string) (*OperationHandle, error) {
	id, err := operationID()
	if err != nil {
		return nil, err
	}
	params := &protocol.PutCompactionParams{}
	if token != "" {
		params.AlbedoAttachmentToken = &token
	}
	handle := &OperationHandle{id: id, sessionID: session, kind: "compaction", attachmentToken: token}
	handle.operation = operation{Name: "compact session", Body: protocol.CompactionRequest{Strategy: optionalText(strategy)}, Policy: noRecovery, Handle: handle, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPutCompactionRequestWithBody(base, session, id, params, "application/json", body)
	}}
	return handle, nil
}

func ReadCompaction(ctx context.Context, conn *Connection, handle *OperationHandle) (protocol.CompactionReceipt, error) {
	var receipt protocol.CompactionReceipt
	if handle == nil || handle.kind != "compaction" {
		return receipt, errors.New("compaction handle required")
	}
	err := executeRead(ctx, conn, operation{Name: "read compaction", Policy: readRecovery, BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		params := &protocol.GetCompactionParams{AlbedoAttachmentToken: optionalText(handle.attachmentToken)}
		return protocol.NewGetCompactionRequest(base, handle.sessionID, handle.id, params)
	}}, func(data []byte) error { return decodeCompaction(data, handle, &receipt) })
	return receipt, err
}

func decodeCompaction(data []byte, handle *OperationHandle, receipt *protocol.CompactionReceipt) error {
	if err := decodeRequired(data, receipt); err != nil {
		return err
	}
	if receipt.ID != handle.id || receipt.SessionID != handle.sessionID {
		return fieldError("compaction identity")
	}
	switch receipt.State {
	case "running", "interrupted":
		if receipt.Result != nil {
			return fieldError("compaction result")
		}
	case "completed":
		if receipt.Result == nil {
			return fieldError("compaction result")
		}
	default:
		return fieldError("compaction state")
	}
	return nil
}

func SubmitCompaction(ctx context.Context, conn *Connection, handle *OperationHandle) (protocol.CompactionReceipt, error) {
	if handle == nil || handle.kind != "compaction" {
		return protocol.CompactionReceipt{}, errors.New("compaction handle required")
	}
	return executeReceipt(ctx, conn, handle, []int{200, 202}, func(data []byte, _ int) (protocol.CompactionReceipt, error) {
		var receipt protocol.CompactionReceipt
		err := decodeCompaction(data, handle, &receipt)
		return receipt, err
	}, func(ctx context.Context) (protocol.CompactionReceipt, bool, error) {
		receipt, err := ReadCompaction(ctx, conn, handle)
		return receipt, err == nil, err
	})
}

func (r CompactionResult) Message() string {
	message := "Context " + r.State + "."
	if r.Observation != nil {
		message += fmt.Sprintf(" %d entries evicted.", r.Observation.EvictedEntries)
	}
	if r.Failure != nil {
		message += " " + r.Failure.Detail
	}
	return message
}

// Binding keys are canonical JSON pointers. Reject ancestor assignments before
// resolving optional values so omission cannot make an ambiguous form valid.
func validateBodyBindings(bindings map[string]protocol.Binding) error {
	for pointer := range bindings {
		if err := validateBodyBindingPointer(pointer, bindings); err != nil {
			return err
		}
	}
	return nil
}

func validateBodyBindingPointer(pointer string, bindings map[string]protocol.Binding) error {
	if !strings.HasPrefix(pointer, "/") {
		return errors.New("body binding keys must be JSON pointers")
	}
	for i := 0; i < len(pointer); i++ {
		switch pointer[i] {
		case '~':
			if i+1 == len(pointer) || pointer[i+1] != '0' && pointer[i+1] != '1' {
				return fmt.Errorf("invalid JSON pointer escape in %q", pointer)
			}
			i++
		case '/':
			if i > 0 {
				if _, exists := bindings[pointer[:i]]; exists {
					return errors.New("overlapping body bindings")
				}
			}
		}
	}
	return nil
}

func bindingText(raw json.RawMessage) (string, error) {
	var text string
	if json.Unmarshal(raw, &text) == nil {
		return text, nil
	}
	var scalar any
	if json.Unmarshal(raw, &scalar) != nil {
		return "", errors.New("invalid binding value")
	}
	switch scalar.(type) {
	case bool, float64:
		return string(raw), nil
	}
	return "", errors.New("path, query, and header bindings require scalar values")
}

func resolveBinding(raw, row, form, session json.RawMessage) (json.RawMessage, error) {
	var binding struct {
		Source  string          `json:"source"`
		Value   json.RawMessage `json:"value"`
		Pointer string          `json:"pointer"`
	}
	if err := json.Unmarshal(raw, &binding); err != nil {
		return nil, err
	}
	if binding.Source == "literal" {
		if binding.Value == nil {
			return nil, errors.New("literal binding requires a value")
		}
		return binding.Value, nil
	}
	target, err := selectBindingTarget(binding.Source, row, form, session)
	if err != nil {
		return nil, err
	}
	if binding.Pointer == "" {
		return target, nil
	}
	return resolveBindingPointer(target, binding.Pointer, binding.Source)
}

func selectBindingTarget(source string, row, form, session json.RawMessage) (json.RawMessage, error) {
	var target json.RawMessage
	switch source {
	case "row":
		target = row
	case "form":
		target = form
	case "session":
		target = session
	default:
		return nil, errors.New("unknown binding source")
	}
	if target == nil {
		return nil, errors.New("action requires its displayed row or session")
	}
	return target, nil
}

func resolveBindingPointer(raw json.RawMessage, pointer, source string) (json.RawMessage, error) {
	if !strings.HasPrefix(pointer, "/") {
		return nil, errors.New("invalid JSON pointer")
	}
	current := raw
	for token := range strings.SplitSeq(pointer[1:], "/") {
		unescaped := strings.ReplaceAll(strings.ReplaceAll(token, "~1", "/"), "~0", "~")
		var err error
		current, err = stepBindingPointer(current, unescaped, source)
		if err != nil {
			return nil, err
		}
	}
	return current, nil
}

func stepBindingPointer(raw json.RawMessage, token, source string) (json.RawMessage, error) {
	if len(raw) > 0 && raw[0] == '[' {
		return stepArrayBindingPointer(raw, token)
	}
	return stepObjectBindingPointer(raw, token, source)
}

func stepArrayBindingPointer(raw json.RawMessage, token string) (json.RawMessage, error) {
	var array []json.RawMessage
	if err := json.Unmarshal(raw, &array); err != nil {
		return nil, err
	}
	index, err := strconv.Atoi(token)
	if err != nil || index < 0 || index >= len(array) {
		return nil, errors.New("binding array index is missing")
	}
	return array[index], nil
}

func stepObjectBindingPointer(raw json.RawMessage, token, source string) (json.RawMessage, error) {
	var object map[string]json.RawMessage
	if err := json.Unmarshal(raw, &object); err != nil {
		return nil, errors.New("binding pointer does not name an object field")
	}
	value, exists := object[token]
	if !exists {
		if source == "form" {
			return nil, &missingFormBindingError{Field: token}
		}
		return nil, fmt.Errorf("binding field %q is missing", token)
	}
	return value, nil
}

func setBodyPointer(root map[string]any, pointer string, value any) error {
	if !strings.HasPrefix(pointer, "/") {
		return errors.New("body binding keys must be JSON pointers")
	}
	tokens := strings.Split(pointer[1:], "/")
	current := root
	for i, token := range tokens {
		token = strings.ReplaceAll(strings.ReplaceAll(token, "~1", "/"), "~0", "~")
		if i == len(tokens)-1 {
			current[token] = value
			return nil
		}
		child, ok := current[token].(map[string]any)
		if !ok {
			if _, exists := current[token]; exists {
				return errors.New("overlapping body bindings")
			}
			child = map[string]any{}
			current[token] = child
		}
		current = child
	}
	return nil
}

type missingFormBindingError struct{ Field string }

func (e *missingFormBindingError) Error() string { return "form field " + e.Field + " is omitted" }

// OperationHandle freezes the chosen resource ID and exact admission payload.
// Retries always use this same input or session resource.
type OperationHandle struct {
	id              string
	operation       operation
	kind            string
	sessionID       string
	attachmentToken string
	// kept on the handle. a retry puts the same upload ids again.
	uploads []upload
}

type upload struct {
	id    string
	image ImageAttachment
}

func (handle *OperationHandle) ID() string       { return handle.id }
func (handle *OperationHandle) IsCreation() bool { return handle.kind == "creation" }

func operationID() (string, error) {
	id, err := uuid.NewV7()
	if err != nil {
		return "", fmt.Errorf("create resource ID: %w", err)
	}
	return id.String(), nil
}

// a clip can be 20 MiB, which a remote daemon takes a while to receive.
const uploadTimeout = 2 * time.Minute

func messageUploads(images []ImageAttachment) ([]protocol.MessageImage, []upload, error) {
	named := make([]protocol.MessageImage, len(images))
	uploads := make([]upload, len(images))
	for i, image := range images {
		id, err := operationID()
		if err != nil {
			return nil, nil, err
		}
		named[i], err = json.Marshal(protocol.UploadReference{Upload: id})
		if err != nil {
			return nil, nil, err
		}
		uploads[i] = upload{id: id, image: image}
	}
	return named, uploads, nil
}

// a repeat of an id with the same bytes is fine. a retry can resend.
func putUploads(ctx context.Context, conn *Connection, session string, uploads []upload) error {
	for _, item := range uploads {
		data, err := base64.StdEncoding.DecodeString(item.image.Data)
		if err != nil {
			return fmt.Errorf("attachment is not base64: %w", err)
		}
		err = executeMutation(ctx, conn, operation{Name: "upload attachment", Body: rawBody(data), Policy: authRecovery, Timeout: uploadTimeout, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewPutUploadRequestWithBody(base, session, item.id, string(item.image.MimeType), body)
		}}, []int{http.StatusOK}, func([]byte, int) error { return nil })
		// the message itself was never sent, its outcome is not in doubt.
		if uncertain, ok := errors.AsType[*UncertainOutcomeError](err); ok {
			err = uncertain.Cause
		}
		if err != nil {
			return err
		}
	}
	return nil
}

func NewSubmission(session string, fields SubmissionRequest) (*OperationHandle, error) {
	id := fields.SubmissionID
	if id == "" {
		var err error
		id, err = operationID()
		if err != nil {
			return nil, err
		}
	}
	kind := fields.Type
	if kind == "" || kind == "user" {
		kind = "message"
	}
	var body any
	var pending []upload
	switch kind {
	case "message":
		if fields.Content == nil {
			return nil, errors.New("message input requires text")
		}
		named, uploads, err := messageUploads(fields.Images)
		if err != nil {
			return nil, err
		}
		pending = uploads
		body = protocol.MessageInputRequest{Kind: kind, Text: *fields.Content, Images: named, Pastes: fields.Pastes, ClientID: optionalText(fields.ClientID)}
	case "continue":
		body = protocol.ContinueInputRequest{Kind: kind, ClientID: optionalText(fields.ClientID)}
	case "skill":
		body = protocol.SkillInputRequest{Kind: kind, CandidateID: fields.Name, CatalogRevision: fields.CatalogRevision, Arguments: fields.Arguments, ClientID: optionalText(fields.ClientID)}
	case "command":
		body = protocol.CommandInputRequest{Kind: kind, CommandID: fields.Name, Arguments: fields.CommandArguments, ClientID: optionalText(fields.ClientID)}
	default:
		return nil, fmt.Errorf("unknown input kind %q", kind)
	}
	payload, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	handle := &OperationHandle{id: id, kind: kind, sessionID: session, uploads: pending}
	handle.operation = operation{Name: "admit input", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPutInputRequestWithBody(base, session, id, &protocol.PutInputParams{}, "application/json", body)
	}, Body: json.RawMessage(payload), Policy: receiptRecovery, Handle: handle}
	return handle, nil
}

func NewCreation(fields CreateSessionRequest) (*OperationHandle, error) {
	kind := fields.Kind
	if kind == "" {
		kind = "new"
	}
	var body any
	switch kind {
	case "new":
		request := protocol.NewSessionRequest{Kind: kind, Workspace: fields.Workspace, Name: optionalText(fields.Name), AssistantName: fields.AssistantName, Prompts: fields.Prompts, ProviderProfile: optionalText(fields.Provider), Model: optionalText(fields.Model), Effort: optionalText(fields.Effort), CyberAccess: optionalText(fields.CyberAccess)}
		if fields.ContextWindow > 0 {
			request.ContextWindow = &fields.ContextWindow
		}
		body = request
	case "fork":
		body = protocol.ForkSessionRequest{Kind: kind, SourceSessionID: fields.SourceSessionID, CheckpointID: fields.CheckpointID, Name: optionalText(fields.Name)}
	case "side_question":
		body = protocol.SideQuestionSessionRequest{Kind: kind, SourceSessionID: fields.SourceSessionID, SideQuestionID: fields.SideQuestionID, Name: optionalText(fields.Name)}
	case "child":
		inputID, err := operationID()
		if err != nil {
			return nil, err
		}
		body = protocol.ChildSessionRequest{Kind: kind, ParentID: fields.ParentID, Address: fields.Address, Name: fields.Name, InitialInputID: inputID, Task: fields.Task, Model: optionalText(fields.Model), Effort: optionalText(fields.Effort)}
	default:
		return nil, fmt.Errorf("unknown creation kind %q", kind)
	}
	payload, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	id, err := operationID()
	if err != nil {
		return nil, err
	}
	handle := &OperationHandle{id: id, kind: "creation", sessionID: id}
	handle.operation = operation{Name: "create session", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewCreateSessionRequestWithBody(base, id, &protocol.CreateSessionParams{IfNoneMatch: "*"}, "application/json", body)
	}, Body: json.RawMessage(payload), Headers: http.Header{"If-None-Match": {"*"}}, Policy: receiptRecovery, Handle: handle}
	if kind == "side_question" {
		handle.operation.Capability = "side_questions"
	}
	return handle, nil
}

type InputReceipt protocol.Input

func (receipt InputReceipt) Rejection() error {
	if receipt.Admission != "rejected" {
		return nil
	}
	err := &APIError{StatusCode: int(receipt.HTTPStatus)}
	if receipt.Problem != nil {
		err.Code, err.Message = receipt.Problem.Code, receipt.Problem.Detail
		if err.Message == "" {
			err.Message = receipt.Problem.Title
		}
	}
	return err
}

func (receipt InputReceipt) Pending() bool { return value(receipt.Delivery) == "pending" }

func (receipt InputReceipt) Settled() bool {
	return value(receipt.Delivery) == "committed" || value(receipt.Delivery) == "cancelled"
}

func (receipt InputReceipt) InputOrder() int64 { return value(receipt.AcceptanceOrder) }

func (receipt InputReceipt) BlockingDetail() string {
	if receipt.BlockingReason != nil {
		return receipt.BlockingReason.Detail
	}
	return ""
}

func GetInput(ctx context.Context, conn *Connection, session, id string) (InputReceipt, error) {
	var input protocol.Input
	err := executeRead(ctx, conn, operation{Name: "read input", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewGetInputRequest(base, session, id)
	}, Policy: readRecovery}, func(data []byte) error {
		if err := decodeRequired(data, &input); err != nil {
			return err
		}
		if input.ID != id || input.SessionID != session {
			return fieldError("input identity")
		}
		return validInput(input)
	})
	if err != nil {
		return InputReceipt{}, err
	}
	return InputReceipt(input), nil
}

func validInput(input protocol.Input) error {
	if input.ID == "" || input.SessionID == "" {
		return fieldError("input identity")
	}
	switch input.Kind {
	case "message", "continue", "skill", "command", "acp_prompt":
	default:
		return fieldError("input kind")
	}
	switch input.Admission {
	case "accepted":
		return validAcceptedInput(input)
	case "rejected":
		return validRejectedInput(input)
	default:
		return fieldError("input admission")
	}
}

func validAcceptedInput(input protocol.Input) error {
	if input.HTTPStatus != http.StatusAccepted || input.AcceptedAt == nil || input.AcceptanceOrder == nil || *input.AcceptanceOrder < 1 || input.Problem != nil {
		return fieldError("input admission")
	}
	switch value(input.Delivery) {
	case "pending", "committed", "cancelled":
		return nil
	default:
		return fieldError("input admission")
	}
}

func validRejectedInput(input protocol.Input) error {
	valid := input.HTTPStatus >= 400 &&
		input.HTTPStatus <= 599 &&
		input.Problem != nil &&
		input.Delivery == nil &&
		input.AcceptedAt == nil &&
		input.AcceptanceOrder == nil &&
		input.Turn == nil
	if !valid {
		return fieldError("input admission")
	}
	return nil
}

func ResolveOperation(ctx context.Context, conn *Connection, handle *OperationHandle) (InputReceipt, error) {
	return GetInput(ctx, conn, handle.sessionID, handle.id)
}

// A found outcome is authoritative even when it rejects the input. A failed
// lookup leaves admission uncertain and may permit replay of the frozen request.
func executeReceipt[T any](ctx context.Context, conn *Connection, handle *OperationHandle, statuses []int, decode func([]byte, int) (T, error), resolve func(context.Context) (T, bool, error)) (T, error) {
	var result T
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	for attempt := range 2 {
		err := executeMutation(ctx, conn, handle.operation, statuses, func(body []byte, status int) error {
			var decodeErr error
			result, decodeErr = decode(body, status)
			return decodeErr
		})
		if err == nil {
			return result, nil
		}
		if !isRetriableReceiptError(handle, err) {
			return result, err
		}
		if ctx.Err() != nil {
			return result, uncertainOperation(handle.operation, err)
		}
		resolved, found, lookupErr := resolve(ctx)
		if found {
			return resolved, lookupErr
		}
		if IsOperationExpired(lookupErr) {
			return result, uncertainOperation(handle.operation, lookupErr)
		}
		if isAuthoritativeCreationLookupError(handle, lookupErr) {
			return result, lookupErr
		}
		if attempt == 1 {
			return result, uncertainOperation(handle.operation, err)
		}
	}
	panic("unreachable admission retry budget")
}

func isRetriableReceiptError(handle *OperationHandle, err error) bool {
	if _, uncertain := errors.AsType[*UncertainOutcomeError](err); uncertain {
		return true
	}
	api, ok := errors.AsType[*APIError](err)
	return ok && handle.kind == "creation" && api.StatusCode == http.StatusPreconditionFailed
}

func isAuthoritativeCreationLookupError(handle *OperationHandle, err error) bool {
	if handle.kind != "creation" {
		return false
	}
	api, ok := errors.AsType[*APIError](err)
	if !ok {
		return false
	}
	if api.Code == "creation_conflict" {
		return true
	}
	return len(api.Decision) > 0 &&
		api.StatusCode >= http.StatusBadRequest &&
		api.StatusCode < http.StatusInternalServerError &&
		api.StatusCode != http.StatusNotFound
}

func ResolveCreation(ctx context.Context, conn *Connection, handle *OperationHandle) (Session, error) {
	submitted, ok := handle.operation.Body.(json.RawMessage)
	if !ok {
		return Session{}, fieldError("creation request")
	}
	session, err := GetSession(ctx, conn, handle.id)
	if err != nil {
		if api, ok := errors.AsType[*APIError](err); ok && len(api.Decision) > 0 {
			var decision protocol.CreationDecision
			if parseErr := decodeRequired(api.Decision, &decision); parseErr != nil {
				return Session{}, &ProtocolError{Code: "invalid_response", Operation: "read creation decision", Cause: parseErr}
			}
			if decision.Kind != "creation" || decision.SessionID != handle.ID() {
				return Session{}, fieldError("creation decision identity")
			}
			if decision.Creation != nil && !sameCreationIntent(submitted, decision.Creation.Submitted) {
				return Session{}, &APIError{StatusCode: http.StatusConflict, Code: "creation_conflict", Message: "the session ID belongs to another creation intent"}
			}
		}
		return Session{}, err
	}
	if session.wire.Creation == nil {
		return Session{}, fieldError("creation")
	}
	if !sameCreationIntent(submitted, session.wire.Creation.Submitted) {
		return Session{}, &APIError{StatusCode: http.StatusConflict, Code: "creation_conflict", Message: "the session ID belongs to another creation intent"}
	}

	return session, nil
}

func IsOperationExpired(err error) bool {
	api, ok := errors.AsType[*APIError](err)
	return ok && (api.StatusCode == http.StatusGone || api.Code == "identity_expired")
}

func sameCreationIntent(expected, stored json.RawMessage) bool {
	var left, right map[string]any
	if json.Unmarshal(expected, &left) != nil || json.Unmarshal(stored, &right) != nil {
		return false
	}
	var optional []string
	switch left["kind"] {
	case "new":
		optional = []string{"name", "provider_profile", "model", "effort"}
	case "fork":
		optional = []string{"name"}
	case "side_question":
		optional = []string{"name"}
	case "child":
		optional = []string{"model", "effort"}
	}
	for _, key := range optional {
		if _, ok := left[key]; !ok {
			left[key] = nil
		}
	}
	// Only new-session intent has daemon-normalized Standard mode.
	if left["kind"] == "new" {
		if left["cyber_access"] == nil {
			delete(left, "cyber_access")
		}
		if right["cyber_access"] == nil {
			delete(right, "cyber_access")
		}
	}
	return reflect.DeepEqual(left, right)
}

type SendResult struct {
	OperationID     string `json:"operationId"`
	OK              bool   `json:"ok"`
	Queued          bool   `json:"queued"`
	AcceptanceOrder int64
}

// SubmissionRequest keeps message text and continuation content distinct:
// an empty message has a Content pointer, while a continuation has none.
type SubmissionRequest struct {
	CatalogRevision  string
	CommandArguments json.RawMessage
	Content          *string
	Images           []ImageAttachment
	Pastes           []string
	Type             string
	ClientID         string
	SubmissionID     string
	Name             string
	Arguments        string
}

func Submit(ctx context.Context, conn *Connection, id string, payload SubmissionRequest) (SendResult, error) {
	handle, err := NewSubmission(id, payload)
	if err != nil {
		return SendResult{}, err
	}
	return SubmitOperation(ctx, conn, handle)
}

func SubmitOperation(ctx context.Context, conn *Connection, handle *OperationHandle) (SendResult, error) {
	if err := putUploads(ctx, conn, handle.sessionID, handle.uploads); err != nil {
		return SendResult{}, err
	}
	return executeReceipt(ctx, conn, handle, []int{http.StatusAccepted}, func(body []byte, status int) (SendResult, error) {
		result, err := decodeSubmission(body, status)
		if err == nil && result.OperationID != handle.ID() {
			return result, fieldError("operationId")
		}
		return result, err
	}, func(ctx context.Context) (SendResult, bool, error) {
		receipt, err := ResolveOperation(ctx, conn, handle)
		if err != nil {
			return SendResult{}, false, err
		}
		result, err := submissionResult(receipt)
		return result, true, err
	})
}

// InterruptSession stops whatever runs when the daemon handles the request,
// with every input accepted by then.
func InterruptSession(ctx context.Context, conn *Connection, id string) (bool, error) {
	interrupted, _, err := interrupt(ctx, conn, id, protocol.InterruptRequest{})
	return interrupted, err
}

// interruptCaptured stops only the run and inputs the caller observed, and
// also returns the ids of the queued inputs the daemon cancelled with the run.
func interruptCaptured(ctx context.Context, conn *Connection, id string, runID *string, inputOrder int64) (bool, []string, error) {
	return interrupt(ctx, conn, id, protocol.InterruptRequest{RunID: runID, ThroughInputOrder: &inputOrder})
}

func interrupt(ctx context.Context, conn *Connection, id string, request protocol.InterruptRequest) (bool, []string, error) {
	var result protocol.Interruption
	err := executeMutation(ctx, conn, operation{Name: "interrupt session", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewInterruptSessionRequestWithBody(base, id, "application/json", body)
	}, Body: request, Policy: noRecovery}, []int{200}, func(data []byte, _ int) error {
		if err := decodeRequired(data, &result); err != nil {
			return err
		}
		switch result.State {
		case "requested", "already_ended":
			return nil
		}
		return fieldError("interruption state")
	})
	return result.State == "requested", result.CancelledInputIDs, err
}

func (c *ChatClient) PrepareTurn(content string, images []ImageAttachment, pastes []string, continuation bool) (*OperationHandle, error) {
	payload := SubmissionRequest{ClientID: c.clientID, Content: &content, Type: "user", Images: images, Pastes: pastes}
	if continuation {
		payload.Type, payload.Content = "continue", nil
	}
	return NewSubmission(c.agentID, payload)
}

func (c *ChatClient) SubmitOperation(ctx context.Context, handle *OperationHandle) (*SendResult, error) {
	result, err := SubmitOperation(ctx, c.conn, handle)
	if err != nil {
		return nil, err
	}
	return &result, nil
}

func (c *ChatClient) ResolveOperation(ctx context.Context, handle *OperationHandle) (InputReceipt, error) {
	return ResolveOperation(ctx, c.conn, handle)
}

func (c *ChatClient) Send(ctx context.Context, content string, images []ImageAttachment) (*SendResult, error) {
	handle, err := c.PrepareTurn(content, images, nil, false)
	if err != nil {
		return nil, err
	}
	return c.SubmitOperation(ctx, handle)
}

func (c *ChatClient) CancelSubmission(ctx context.Context, submissionID string) (string, error) {
	result, err := c.CancelInput(ctx, submissionID, "")
	outcome := result.Result
	if outcome == "cancelled" {
		outcome = "cancelled_queued"
	}
	return outcome, err
}

func decodeSubmission(data []byte, _ int) (SendResult, error) {
	var input protocol.Input
	if err := decodeRequired(data, &input); err != nil {
		return SendResult{}, err
	}
	if err := validInput(input); err != nil {
		return SendResult{}, err
	}
	return submissionResult(InputReceipt(input))
}

func submissionResult(input InputReceipt) (SendResult, error) {
	if err := input.Rejection(); err != nil {
		return SendResult{}, err
	}
	return SendResult{OK: true, Queued: input.Pending(), OperationID: input.ID, AcceptanceOrder: input.InputOrder()}, nil
}

func (c *ChatClient) PrepareCommand(commandID string, arguments map[string]json.RawMessage) (*OperationHandle, error) {
	payload, err := json.Marshal(arguments)
	if err != nil {
		return nil, err
	}
	return NewSubmission(c.agentID, SubmissionRequest{ClientID: c.clientID, Type: "command", Name: commandID, CommandArguments: payload})
}

func (c *ChatClient) InterruptObserved(ctx context.Context, status AgentStatus) (bool, []string, error) {
	return interruptCaptured(ctx, c.conn, c.agentID, status.RunID, status.InputOrder)
}

// HoldQueuedInput holds one of your waiting messages while you edit it and
// returns the lease in milliseconds. Renew the hold before it lapses.
func (c *ChatClient) HoldQueuedInput(ctx context.Context, id string) (int64, error) {
	var result struct {
		LeaseMs int64 `json:"lease_ms"`
	}
	err := executeMutation(ctx, c.conn, operation{Name: "hold queued message", Body: struct{}{}, Policy: noRecovery, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewHoldInputRequestWithBody(base, c.agentID, id, "application/json", body)
	}}, []int{200}, func(data []byte, _ int) error {
		if err := decodeRequired(data, &result); err != nil {
			return err
		}
		if result.LeaseMs <= 0 {
			return fieldError("lease_ms")
		}
		return nil
	})
	return result.LeaseMs, err
}

// ReleaseQueuedInput lets a held message be read as it was.
func (c *ChatClient) ReleaseQueuedInput(ctx context.Context, id string) error {
	return executeMutation(ctx, c.conn, operation{Name: "release queued message", Policy: noRecovery, BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewReleaseInputRequest(base, c.agentID, id)
	}}, []int{204}, func(_ []byte, _ int) error { return nil })
}

// EditQueuedInput replaces a waiting message in place with the message sent.
func (c *ChatClient) EditQueuedInput(ctx context.Context, id, text string, images []ImageAttachment, pastes []string) error {
	named, uploads, err := messageUploads(images)
	if err != nil {
		return err
	}
	if err = putUploads(ctx, c.conn, c.agentID, uploads); err != nil {
		return err
	}
	body := protocol.MessageInputRequest{Kind: "message", Text: text, Images: named, Pastes: pastes}
	var result struct {
		Input protocol.Input `json:"input"`
	}
	return executeMutation(ctx, c.conn, operation{Name: "edit queued message", Body: body, Policy: noRecovery, BuildRequest: func(base string, reader io.Reader) (*http.Request, error) {
		return protocol.NewEditInputRequestWithBody(base, c.agentID, id, "application/json", reader)
	}}, []int{200}, func(data []byte, _ int) error {
		if err := decodeRequired(data, &result); err != nil {
			return err
		}
		if result.Input.ID != id {
			return fieldError("input identity")
		}
		return validInput(result.Input)
	})
}

// CancelQueuedInput takes a waiting message out of the queue without touching
// the running turn. A message the turn already read fails with
// queue_item_not_found.
func (c *ChatClient) CancelQueuedInput(ctx context.Context, id string) error {
	return executeMutation(ctx, c.conn, operation{Name: "cancel queued message", Policy: noRecovery, BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewDropQueuedRequestWithBody(base, c.agentID, id, "application/json", strings.NewReader("{}"))
	}}, []int{200}, func(_ []byte, _ int) error { return nil })
}

// IsAPICode reports whether err is a daemon refusal with the given code.
func IsAPICode(err error, code string) bool {
	api, ok := errors.AsType[*APIError](err)
	return ok && api.Code == code
}

const maxShellOutputBytes = 16 << 20

// ShellCommand and ShellOutputPage use the generated OpenAPI contract types.
type (
	ShellCommand    = protocol.ShellCommand
	ShellOutputPage = protocol.ShellCommandOutput
)

func ShellCommandErrorText(c ShellCommand) string {
	if c.Error == nil {
		return ""
	}
	return *c.Error
}

func NewShellCommandID() (string, error) { return operationID() }

func validShellCommand(c ShellCommand) error {
	if c.ID == "" || c.Command == "" || !utf8.ValidString(c.Output) || c.OutputBytes < int64(len(c.Output)) || c.OutputBytes > maxShellOutputBytes {
		return fieldError("shell command")
	}
	switch c.Status {
	case "running":
		if c.ExitCode != nil || c.HistorySeq != nil {
			return fieldError("shell command status")
		}
	case "completed", "cancelled", "interrupted", "failed":
	default:
		return fieldError("shell command status")
	}
	if c.HistorySeq != nil && *c.HistorySeq < 1 {
		return fieldError("shell command history sequence")
	}
	return nil
}

func decodeShellCommand(data []byte) (ShellCommand, error) {
	var envelope protocol.ShellCommandResponse
	if err := decodeRequired(data, &envelope, "shell_command"); err != nil {
		return ShellCommand{}, err
	}
	return envelope.ShellCommand, validShellCommand(envelope.ShellCommand)
}

// PutShellCommand uses the stable client UUIDv7 supplied by the caller. The same
// ID and command may safely be replayed after an uncertain transport failure.
func PutShellCommand(ctx context.Context, conn *Connection, session, id, command string) (ShellCommand, error) {
	var result ShellCommand
	err := executeMutation(ctx, conn, operation{Name: "run shell command", Method: http.MethodPut, Path: fmt.Sprintf("/sessions/%s/shell-commands/%s", url.PathEscape(session), url.PathEscape(id)), Body: protocol.PutShellCommandJSONRequestBody{Command: command}, Policy: noRecovery}, []int{200}, func(data []byte, _ int) error {
		var err error
		result, err = decodeShellCommand(data)
		if err == nil && (result.ID != id || result.Command != command) {
			return fieldError("shell command identity")
		}
		return err
	})
	return result, err
}

func GetShellCommand(ctx context.Context, conn *Connection, session, id string) (ShellCommand, error) {
	var result ShellCommand
	err := executeRead(ctx, conn, operation{Name: "read shell command", Method: http.MethodGet, Path: fmt.Sprintf("/sessions/%s/shell-commands/%s", url.PathEscape(session), url.PathEscape(id)), Policy: readRecovery}, func(data []byte) error {
		var err error
		result, err = decodeShellCommand(data)
		if err == nil && result.ID != id {
			return fieldError("shell command identity")
		}
		return err
	})
	return result, err
}

func StopShellCommand(ctx context.Context, conn *Connection, session, id string) (ShellCommand, error) {
	var result ShellCommand
	err := executeMutation(ctx, conn, operation{Name: "stop shell command", Method: http.MethodPost, Path: fmt.Sprintf("/sessions/%s/shell-commands/%s/stop", url.PathEscape(session), url.PathEscape(id)), Policy: noRecovery}, []int{200}, func(data []byte, _ int) error {
		var err error
		result, err = decodeShellCommand(data)
		if err == nil && result.ID != id {
			return fieldError("shell command identity")
		}
		return err
	})
	return result, err
}

func GetShellCommandOutput(ctx context.Context, conn *Connection, session, id string, offset int64, limit int) (ShellOutputPage, error) {
	var result ShellOutputPage
	if offset < 0 || offset > maxShellOutputBytes || limit < 4 || limit > 65536 {
		return result, fieldError("shell output page")
	}
	path := fmt.Sprintf("/sessions/%s/shell-commands/%s/output?offset=%d&limit=%d", url.PathEscape(session), url.PathEscape(id), offset, limit)
	err := executeRead(ctx, conn, operation{Name: "read shell output", Method: http.MethodGet, Path: path, Policy: readRecovery}, func(data []byte) error {
		if err := decodeRequired(data, &result, "text", "next_offset"); err != nil {
			return err
		}
		if !utf8.ValidString(result.Text) || len(result.Text) > limit || result.NextOffset != nil && *result.NextOffset != offset+int64(len(result.Text)) {
			return fieldError("shell output page")
		}
		return nil
	})
	return result, err
}

func (c *ChatClient) PutShellCommand(ctx context.Context, id, command string) (ShellCommand, error) {
	return PutShellCommand(ctx, c.conn, c.agentID, id, command)
}

func (c *ChatClient) GetShellCommand(ctx context.Context, id string) (ShellCommand, error) {
	return GetShellCommand(ctx, c.conn, c.agentID, id)
}

func (c *ChatClient) StopShellCommand(ctx context.Context, id string) (ShellCommand, error) {
	return StopShellCommand(ctx, c.conn, c.agentID, id)
}

func (c *ChatClient) GetShellCommandOutput(ctx context.Context, id string, offset int64, limit int) (ShellOutputPage, error) {
	return GetShellCommandOutput(ctx, c.conn, c.agentID, id, offset, limit)
}

// SideQuestion uses the generated OpenAPI contract type.
type SideQuestion = protocol.SideQuestion

const (
	maxSideQuestionBytes = 16384
	maxSideAnswerBytes   = 65536
)

func NewSideQuestionID() (string, error) { return operationID() }

func validSideQuestion(question SideQuestion) error {
	if err := validSideQuestionHeader(question); err != nil {
		return err
	}
	if question.ContinuationSessionID != nil && (*question.ContinuationSessionID == "" || question.Status != "answered") {
		return fieldError("side question continuation")
	}
	return validSideQuestionStatus(question)
}

func validSideQuestionHeader(question SideQuestion) error {
	invalid := question.ID == "" ||
		question.Question == "" ||
		len(question.Question) > maxSideQuestionBytes ||
		!utf8.ValidString(question.Question) ||
		strings.ContainsRune(question.Question, 0) ||
		question.AskedAt < 0
	if invalid {
		return fieldError("side question")
	}
	return nil
}

func validSideQuestionStatus(question SideQuestion) error {
	switch question.Status {
	case "running", "cancelled":
		if question.Answer != nil || question.Error != nil {
			return fieldError("side question status")
		}
		return nil
	case "answered":
		if !validAnsweredSideQuestion(question) {
			return fieldError("side question status")
		}
		return nil
	case "failed":
		if question.Answer != nil || question.Error == nil || *question.Error == "" {
			return fieldError("side question status")
		}
		return nil
	default:
		return fieldError("side question status")
	}
}

func validAnsweredSideQuestion(question SideQuestion) bool {
	return question.Answer != nil &&
		question.Error == nil &&
		utf8.ValidString(*question.Answer) &&
		len(*question.Answer) <= maxSideAnswerBytes
}

func decodeSideQuestion(data []byte) (SideQuestion, error) {
	var envelope protocol.SideQuestionEnvelope
	if err := decodeRequired(data, &envelope, "side_question"); err != nil {
		return SideQuestion{}, err
	}
	return envelope.SideQuestion, validSideQuestion(envelope.SideQuestion)
}

// AskSideQuestion uses the stable client UUIDv7 supplied by the caller. The
// same ID and question may safely be replayed after an uncertain failure.
func AskSideQuestion(ctx context.Context, conn *Connection, session, id, question string) (SideQuestion, error) {
	var result SideQuestion
	err := executeMutation(ctx, conn, operation{Capability: "side_questions", Name: "ask side question", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPutSideQuestionRequestWithBody(base, session, id, "application/json", body)
	}, Body: protocol.SideQuestionRequest{Question: question}, Policy: noRecovery}, []int{200}, func(data []byte, _ int) error {
		var err error
		result, err = decodeSideQuestion(data)
		if err == nil && (result.ID != id || result.Question != question) {
			return fieldError("side question identity")
		}
		return err
	})
	return result, err
}

func CancelSideQuestion(ctx context.Context, conn *Connection, session, id string) (SideQuestion, error) {
	var result SideQuestion
	err := executeMutation(ctx, conn, operation{Capability: "side_questions", Name: "cancel side question", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewCancelSideQuestionRequestWithBody(base, session, id, "application/json", body)
	}, Body: protocol.EmptyRequest{}, Policy: noRecovery}, []int{200}, func(data []byte, _ int) error {
		var err error
		result, err = decodeSideQuestion(data)
		if err == nil && result.ID != id {
			return fieldError("side question identity")
		}
		return err
	})
	return result, err
}

func (c *ChatClient) AskSideQuestion(ctx context.Context, id, question string) (SideQuestion, error) {
	return AskSideQuestion(ctx, c.conn, c.agentID, id, question)
}

func (c *ChatClient) CancelSideQuestion(ctx context.Context, id string) (SideQuestion, error) {
	return CancelSideQuestion(ctx, c.conn, c.agentID, id)
}

// SideQuestionsSupported reports whether the attached daemon advertises the
// side_questions capability. An unattached connection reports false.
func (c *ChatClient) SideQuestionsSupported() bool {
	return c.conn != nil && c.conn.binding().capability("side_questions") >= 2
}

// ContinueSideQuestion creates the continuation session frozen in handle.
func (c *ChatClient) ContinueSideQuestion(ctx context.Context, handle *OperationHandle) (Session, error) {
	return CreateSessionOperation(ctx, c.conn, handle)
}

// OpenSideQuestionContinuation reads the session a finished Continue created.
func (c *ChatClient) OpenSideQuestionContinuation(ctx context.Context, id string) (Session, error) {
	return GetSession(ctx, c.conn, id)
}

type linkConfiguration struct {
	Value protocol.LinkConfiguration
	ETag  string
}

func getLinkConfiguration(ctx context.Context, conn *Connection, workspace string) (linkConfiguration, error) {
	result := linkConfiguration{}
	params := protocol.GetLinkGroupParams{Workspace: workspace, View: new("configuration"), Limit: new(int64(200))}
	err := executeRead(ctx, conn, operation{Name: "read linked workspace membership", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewGetLinkGroupRequest(base, &params)
	}, Validator: &result.ETag, Policy: readRecovery}, func(data []byte) error {
		if err := decodeRequired(data, &result.Value); err != nil {
			return err
		}
		if result.Value.Workspace == "" || result.Value.GroupID == "" || result.ETag == "" {
			return fieldError("link configuration")
		}
		return nil
	})
	return result, err
}

// PrepareLinkMerge captures both groups before a person confirms their merge.
func PrepareLinkMerge(ctx context.Context, conn *Connection, session Session, otherWorkspace string) (*PageDocument, error) {
	current, err := getLinkConfiguration(ctx, conn, session.Workspace)
	if err != nil {
		return nil, err
	}
	other, err := getLinkConfiguration(ctx, conn, otherWorkspace)
	if err != nil {
		return nil, err
	}
	if current.Value.GroupID == other.Value.GroupID {
		return nil, errors.New("these workspaces already share a linked group")
	}
	params := protocol.MergeLinkGroupsParams{Workspace: current.Value.Workspace, IfMatch: current.ETag}
	request, err := protocol.NewMergeLinkGroupsRequestWithBody("", &params, "application/json", nil)
	if err != nil {
		return nil, err
	}
	var marshalErr error
	literal := func(v string) protocol.Binding {
		encoded, err := json.Marshal(struct {
			Source string `json:"source"`
			Value  string `json:"value"`
		}{Source: "literal", Value: v})
		if err != nil && marshalErr == nil {
			marshalErr = err
		}
		return protocol.Binding(encoded)
	}
	operation := protocol.ActionOperation{OperationID: "mergeLinkGroups", Method: request.Method, PathTemplate: request.URL.Path, Path: map[string]protocol.Binding{}, Query: map[string]protocol.Binding{"workspace": literal(current.Value.Workspace), "view": literal("configuration")}, Headers: map[string]protocol.Binding{"If-Match": literal(current.ETag)}, Body: map[string]protocol.Binding{"/other_workspace": literal(other.Value.Workspace), "/other_etag": literal(other.ETag)}, ResultSchema: json.RawMessage(`{}`)}
	if marshalErr != nil {
		return nil, marshalErr
	}
	doc := &PageDocument{Title: "Link workspace groups", Summary: "The complete groups will share memory and work after you confirm.", Session: &session, Rows: []PageRow{}, Actions: []PageAction{{ID: "merge", Key: "enter", Label: "link these groups", Confirmation: "Link both displayed workspace groups?", Confirm: true, Operation: operation}}}
	for _, group := range []linkConfiguration{current, other} {
		detail := strings.Join(group.Value.Members, "\n")
		if group.Value.Next != nil {
			detail += "\nAdditional members are omitted from this preview."
		}
		doc.Rows = append(doc.Rows, PageRow{ID: group.Value.GroupID, Text: group.Value.Workspace, Badge: fmt.Sprintf("%d shown", len(group.Value.Members)), Detail: detail, Tone: TonePlain})
	}
	return doc, nil
}

// questionsVia is how this client names itself when it settles a set, so the
// answer says where it was given.
var questionsVia = "terminal"

type QuestionOption struct {
	Label       string
	Description string
	// Start is set when the option is a suggested session, named by Label.
	Start *SuggestedStart
}

// SuggestedStart uses the generated OpenAPI contract type.
type SuggestedStart = protocol.SuggestedStart

type QuestionItem struct {
	ID          string
	Label       string
	Question    string
	Options     []QuestionOption
	Multi       bool
	Recommended []int
	Placeholder string
}

type QuestionSet struct {
	ID              string
	SessionID       string
	AskerName       string
	TargetSessionID *string
	TargetName      string
	Title           string
	Blocking        bool
	Status          string
	Questions       []QuestionItem
	Reason          string
	Revision        int64
	CreatedAt       int64
	UpdatedAt       int64
	SettledAt       *int64
}

func questionSetValue(raw protocol.QuestionSet) QuestionSet {
	qs := make([]QuestionItem, 0, len(raw.Questions))
	for _, item := range raw.Questions {
		opts := make([]QuestionOption, 0, len(item.Options))
		for _, opt := range item.Options {
			opts = append(opts, QuestionOption{
				Label:       opt.Label,
				Description: opt.Description,
				Start:       opt.Start,
			})
		}
		recs := make([]int, 0, len(item.Recommended))
		for _, idx := range item.Recommended {
			recs = append(recs, int(idx))
		}
		qs = append(qs, QuestionItem{
			ID:          item.ID,
			Label:       item.Label,
			Question:    item.Question,
			Options:     opts,
			Multi:       item.Multi,
			Recommended: recs,
			Placeholder: item.Placeholder,
		})
	}
	return QuestionSet{
		ID:              raw.ID,
		SessionID:       raw.SessionID,
		AskerName:       raw.AskerName,
		TargetSessionID: raw.TargetSessionID,
		TargetName:      raw.TargetName,
		Title:           raw.Title,
		Blocking:        raw.Blocking,
		Status:          raw.Status,
		Questions:       qs,
		Reason:          raw.Reason,
		Revision:        raw.Revision,
		CreatedAt:       raw.CreatedAt,
		UpdatedAt:       raw.UpdatedAt,
		SettledAt:       raw.SettledAt,
	}
}

// ListQuestions reads open user-facing question sets for this session.
func (c *ChatClient) ListQuestions(ctx context.Context) ([]QuestionSet, error) {
	if c == nil || c.conn == nil {
		return nil, nil
	}
	var payload protocol.QuestionSetList
	status := "open"
	err := executeRead(ctx, c.conn, operation{
		Name: "list session questions",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewListSessionQuestionsRequest(base, c.agentID, &protocol.ListSessionQuestionsParams{Status: &status})
		},
		Policy: readRecovery,
	}, func(data []byte) error {
		return json.Unmarshal(data, &payload)
	})
	if err != nil {
		return nil, err
	}
	sets := make([]QuestionSet, 0, len(payload.Sets))
	for _, raw := range payload.Sets {
		sets = append(sets, questionSetValue(raw))
	}
	return sets, nil
}

// AnswerQuestions submits answers to an open user-facing question set.
func (c *ChatClient) AnswerQuestions(ctx context.Context, setID string, revision int64, answers map[string]any) (QuestionSet, error) {
	var raw protocol.QuestionSet
	body := protocol.QuestionAnswerRequest{
		Answers:  answers,
		Revision: &revision,
		Via:      &questionsVia,
	}
	err := executeMutation(ctx, c.conn, operation{
		Name: "answer question set",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewAnswerQuestionSetRequest(base, setID, body)
		},
		Policy: noRecovery,
	}, []int{http.StatusOK}, func(data []byte, _ int) error {
		return json.Unmarshal(data, &raw)
	})
	if err != nil {
		return QuestionSet{}, err
	}
	return questionSetValue(raw), nil
}

// StartSuggestion starts one suggested session. When the daemon could not, the
// returned set's option holds the reason.
func (c *ChatClient) StartSuggestion(ctx context.Context, setID string, index int, note string) (QuestionSet, error) {
	var raw protocol.QuestionSet
	err := executeMutation(ctx, c.conn, operation{
		Name: "start suggested session",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewStartSuggestionRequest(base, setID, protocol.SuggestionStartRequest{Suggestion: int64(index), Note: &note, Via: &questionsVia})
		},
		Policy: noRecovery,
		// A new worktree of a large repository can take a while to check out.
		Timeout: 2 * time.Minute,
	}, []int{http.StatusOK}, func(data []byte, _ int) error {
		return json.Unmarshal(data, &raw)
	})
	if err != nil {
		return QuestionSet{}, err
	}
	return questionSetValue(raw), nil
}

// ReplyToSuggestion declines a suggested session, sends a note about it to the
// session that suggested it, or both.
func (c *ChatClient) ReplyToSuggestion(ctx context.Context, setID string, index int, note string, decline bool) (QuestionSet, error) {
	var raw protocol.QuestionSet
	err := executeMutation(ctx, c.conn, operation{
		Name: "reply to suggested session",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewReplyToSuggestionRequest(base, setID, protocol.SuggestionReplyRequest{Suggestion: int64(index), Note: &note, Decline: &decline, Via: &questionsVia})
		},
		Policy: noRecovery,
	}, []int{http.StatusOK}, func(data []byte, _ int) error {
		return json.Unmarshal(data, &raw)
	})
	if err != nil {
		return QuestionSet{}, err
	}
	return questionSetValue(raw), nil
}

// DismissQuestions dismisses an open user-facing question set without answering.
func (c *ChatClient) DismissQuestions(ctx context.Context, setID string, revision int64, reason string) (QuestionSet, error) {
	var raw protocol.QuestionSet
	body := protocol.QuestionDismissRequest{
		Revision: &revision,
		Via:      &questionsVia,
	}
	if reason != "" {
		body.Reason = &reason
	}
	err := executeMutation(ctx, c.conn, operation{
		Name: "dismiss question set",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewDismissQuestionSetRequest(base, setID, body)
		},
		Policy: noRecovery,
	}, []int{http.StatusOK}, func(data []byte, _ int) error {
		return json.Unmarshal(data, &raw)
	})
	if err != nil {
		return QuestionSet{}, err
	}
	return questionSetValue(raw), nil
}

type CommandResult struct {
	Effort     *EffortResult
	Tier       *TierResult
	CompactAt  *CompactAtResult
	LiveOutput *LiveOutputResult
	Page       *PageDocument
	Message    string
	Result     json.RawMessage
	Submitted  bool
}

func ListSessionCommands(ctx context.Context, conn *Connection, session string) ([]SessionCommand, error) {
	catalog, err := readCapabilityCatalog(ctx, conn, session, false)
	if err != nil {
		return nil, err
	}
	return catalog.Commands, nil
}

// InvokeDeclaredCommand follows the catalog's HTTP operation or admits its typed input.
func InvokeDeclaredCommand(ctx context.Context, conn *Connection, snapshot Session, command SessionCommand, arguments map[string]json.RawMessage) (CommandResult, error) {
	if command.Delivery == "input" {
		return invokeInputCommand(ctx, conn, snapshot.ID, command, arguments)
	}
	if command.Operation.OperationID == "putCompaction" {
		return invokeCompactionCommand(ctx, conn, snapshot.ID, command, arguments)
	}
	if command.Operation.PathTemplate == "" {
		return CommandResult{}, errors.New("the command has no declared HTTP operation")
	}
	data, err := executeBoundOperation(ctx, conn, command.Operation, nil, arguments, &snapshot)
	if err != nil {
		return CommandResult{}, err
	}
	if command.Delivery == "read" {
		page, err := readResultPage(data, command.Name, command.Description)
		if err != nil {
			return CommandResult{}, err
		}
		page.Session = &snapshot
		page.read = &pageRead{Name: command.Name, Description: command.Description, Operation: command.Operation, Form: maps.Clone(arguments)}
		return CommandResult{Result: data, Page: page}, nil
	}
	return extensionResult(data), nil
}

func invokeInputCommand(ctx context.Context, conn *Connection, sessionID string, command SessionCommand, arguments map[string]json.RawMessage) (CommandResult, error) {
	encoded, err := json.Marshal(arguments)
	if err != nil {
		return CommandResult{}, err
	}
	request := SubmissionRequest{Type: "command", Name: command.CommandID, CommandArguments: encoded}
	handle, err := NewSubmission(sessionID, request)
	if err != nil {
		return CommandResult{}, err
	}
	_, err = SubmitOperation(ctx, conn, handle)
	return CommandResult{Submitted: err == nil}, err
}

func invokeCompactionCommand(ctx context.Context, conn *Connection, sessionID string, command SessionCommand, arguments map[string]json.RawMessage) (CommandResult, error) {
	if command.Delivery != "mutation" || command.Operation.Method != http.MethodPut || command.Operation.PathTemplate != "/sessions/{session_id}/compactions/{action_id}" {
		return CommandResult{}, errors.New("invalid compaction operation declaration")
	}
	var strategy string
	if raw, ok := arguments["strategy"]; ok {
		if err := json.Unmarshal(raw, &strategy); err != nil {
			return CommandResult{}, err
		}
	}
	result, err := CompactSession(ctx, conn, sessionID, strategy)
	if err != nil {
		return CommandResult{}, err
	}
	encoded, err := json.Marshal(result)
	return CommandResult{Message: result.Message(), Result: encoded}, err
}

// ParseCommandArguments reads the text typed after a command name. Words fill
// the declared arguments in order and the last argument takes the rest of the
// line; a JSON object names them instead.
func ParseCommandArguments(command SessionCommand, text string) (map[string]json.RawMessage, error) {
	text = strings.TrimSpace(text)
	if len(command.Arguments) > 1 && strings.HasPrefix(text, "{") {
		return namedCommandArguments(command, text)
	}
	result := map[string]json.RawMessage{}
	for index, argument := range command.Arguments {
		word := text
		if index < len(command.Arguments)-1 {
			word, text = cutWord(text)
		} else {
			text = ""
		}
		if word == "" && !argument.Required {
			continue
		}
		value, err := actionFieldValue(argument.field, word)
		if err != nil {
			return nil, err
		}
		result[argument.Name] = value
	}
	if text != "" {
		return nil, errors.New(command.Name + " takes no arguments")
	}
	return result, nil
}

func cutWord(text string) (string, string) {
	end := strings.IndexFunc(text, unicode.IsSpace)
	if end < 0 {
		return text, ""
	}
	return text[:end], strings.TrimSpace(text[end:])
}

func namedCommandArguments(command SessionCommand, text string) (map[string]json.RawMessage, error) {
	result := map[string]json.RawMessage{}
	if err := json.Unmarshal([]byte(text), &result); err != nil {
		return nil, errors.New("this command accepts words in argument order or a JSON object with its declared argument names")
	}
	for _, field := range command.Arguments {
		raw, ok := result[field.Name]
		if ok {
			if err := validateFormValue(field.field, raw); err != nil {
				return nil, err
			}
		}
		if !ok && field.Required {
			return nil, errors.New("missing command argument: " + field.Name)
		}
	}
	for name := range result {
		known := false
		for _, field := range command.Arguments {
			known = known || field.Name == name
		}
		if !known {
			return nil, errors.New("unknown command argument: " + name)
		}
	}
	return result, nil
}

type CommandArgument struct {
	Name, Description, Type string
	Choices                 []string
	Required                bool
	field                   protocol.FormField
}
type SessionCommand struct {
	Page                                                          *bool
	Name, Description, Method, ID, Delivery, CommandID, SkillName string
	Arguments                                                     []CommandArgument
	UserTurn                                                      bool
	Operation                                                     protocol.ActionOperation
}

func decodeSessionCommand(raw json.RawMessage) (SessionCommand, error) {
	var discriminator struct {
		Delivery string `json:"delivery"`
	}
	if err := decodeRequired(raw, &discriminator, "delivery"); err != nil {
		return SessionCommand{}, err
	}
	var command protocol.HTTPCommand
	var commandID, skillName string
	if discriminator.Delivery == "input" {
		var input protocol.InputCommand
		if err := decodeRequired(raw, &input); err != nil {
			return SessionCommand{}, err
		}
		command = protocol.HTTPCommand{ID: input.ID, SlashName: input.SlashName, Description: input.Description, Arguments: input.Arguments, CallerPermissions: input.CallerPermissions, Delivery: input.Delivery}
		commandID = input.CommandID
		skillName = value(input.SkillName)
	} else if err := decodeRequired(raw, &command); err != nil {
		return SessionCommand{}, err
	}
	decoded, err := sessionCommandValue(command, commandID)
	decoded.SkillName = skillName
	return decoded, err
}

func sessionCommandValue(command protocol.HTTPCommand, commandID string) (SessionCommand, error) {
	if command.ID == "" || !strings.HasPrefix(command.SlashName, "/") || command.Arguments == nil {
		return SessionCommand{}, fieldError("command")
	}
	result := SessionCommand{
		ID:          command.ID,
		Name:        command.SlashName,
		Description: command.Description,
		Delivery:    command.Delivery,
		Operation:   command.Operation,
	}
	if err := applyCommandDelivery(&result, command, commandID); err != nil {
		return SessionCommand{}, err
	}
	page := isReadCommandPage(command)
	result.Page = &page
	result.Arguments = visibleCommandArguments(command.Arguments)
	return result, nil
}

func applyCommandDelivery(result *SessionCommand, command protocol.HTTPCommand, commandID string) error {
	switch command.Delivery {
	case "input":
		if commandID == "" {
			return fieldError("command ID")
		}
		result.CommandID = commandID
		result.Method = "PUT"
		result.UserTurn = true
		return nil
	case "read", "mutation":
		result.Method = command.Operation.Method
		return nil
	default:
		return fieldError("command delivery")
	}
}

func isReadCommandPage(command protocol.HTTPCommand) bool {
	if command.Delivery != "read" || len(command.Arguments) != 0 {
		return false
	}
	return strings.HasPrefix(command.Operation.PathTemplate, "/extensions/") ||
		command.SlashName == "/ttl" ||
		command.SlashName == "/requests"
}

func visibleCommandArguments(fields []protocol.FormField) []CommandArgument {
	var arguments []CommandArgument
	for _, field := range fields {
		if field.Type == "hidden" {
			continue
		}
		argument := CommandArgument{
			Name:        field.Name,
			Description: field.Description,
			Required:    field.Required,
			Type:        field.Type,
			field:       field,
		}
		for _, choice := range field.Choices {
			argument.Choices = append(argument.Choices, choice.Label)
		}
		arguments = append(arguments, argument)
	}
	return arguments
}
