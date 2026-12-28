package daemon

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/http"
	"net/url"
	"path"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon/protocol"

	"github.com/google/jsonschema-go/jsonschema"
)

type ExtensionSummary struct {
	Name, Title, Description, Quarantined, SessionETag, GlobalETag string
	// Shelf is where the extension is shown (memory, reach, channels,
	// providers, builtins); Summary is its one line, or empty.
	Shelf, Summary                              string
	Tools, PythonModules, Requires, Plugins     []string
	Enabled, Context, Overridden, GlobalEnabled bool
}

func ListExtensions(ctx context.Context, conn *Connection, session string) ([]ExtensionSummary, error) {
	catalog, err := GetCapabilityCatalog(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	configuration, err := GetSessionConfiguration(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	settings, err := GetSettings(ctx, conn)
	if err != nil {
		return nil, err
	}
	result := []ExtensionSummary{}
	for _, candidate := range catalog.Candidates {
		if candidate.Kind != "extensions" {
			continue
		}
		quarantine := ""
		if candidate.Quarantined {
			quarantine = value(candidate.Diagnostic).Detail
		}
		item := ExtensionSummary{Name: candidate.ID, Title: candidate.Title, Description: candidate.Description, Quarantined: quarantine, Enabled: candidate.EffectiveEnabled, Overridden: candidate.SessionOverride != nil, GlobalEnabled: candidate.GlobalPreference == nil || *candidate.GlobalPreference, Requires: candidate.Dependencies, SessionETag: configuration.ETag, GlobalETag: settings.ETags["extensions"]}
		if candidate.Extension != nil {
			item.Context = candidate.Extension.Context
			item.Tools = candidate.Extension.Tools
			item.PythonModules = candidate.Extension.PythonModules
			item.Plugins = candidate.Extension.Plugins
			item.Shelf = candidate.Extension.Shelf
			item.Summary = value(candidate.Extension.Summary)
		}
		result = append(result, item)
	}
	return result, nil
}

// ACPCompaction is the compaction choices this session has and the one it uses,
// empty when it follows the compiled default.
type ACPCompaction struct {
	Strategies []string
	Current    string
}

// CompactionStrategies lists the compaction extensions available to this session
// and names the one it currently uses.
func CompactionStrategies(ctx context.Context, conn *Connection, session string) (ACPCompaction, error) {
	installed, err := ListExtensions(ctx, conn, session)
	if err != nil {
		return ACPCompaction{}, err
	}
	state := ACPCompaction{Strategies: []string{}}
	for _, item := range installed {
		if item.Quarantined != "" || !slices.Contains(item.Plugins, "compaction") {
			continue
		}
		state.Strategies = append(state.Strategies, item.Name)
		if item.Enabled && item.Overridden && state.Current == "" {
			state.Current = item.Name
		}
	}
	slices.Sort(state.Strategies)
	return state, nil
}

// PatchSessionCompactionStrategy changes only this session's compaction
// extension selection; nil clears that selection.
func PatchSessionCompactionStrategy(ctx context.Context, conn *Connection, session string, strategy *string, token string) (ACPCompaction, error) {
	state, err := CompactionStrategies(ctx, conn, session)
	if err != nil {
		return ACPCompaction{}, err
	}
	if strategy != nil && !slices.Contains(state.Strategies, *strategy) {
		return ACPCompaction{}, fieldError("compaction strategy")
	}
	configuration, err := GetSessionConfiguration(ctx, conn, session)
	if err != nil {
		return ACPCompaction{}, err
	}
	changes := map[string]*bool{}
	for _, name := range state.Strategies {
		changes[name] = nil
		if strategy != nil {
			changes[name] = new(name == *strategy)
		}
	}
	body := protocol.SessionPatch{Selection: protocol.SetPatch(protocol.SelectionPatch{Extensions: protocol.SetNullablePatch(changes)})}
	params := &protocol.PatchSessionParams{IfMatch: configuration.ETag, AlbedoAttachmentToken: optionalText(token)}
	err = requestDone(ctx, conn, operation{Name: "set session compaction strategy", BuildRequest: protocol.NewPatchSessionRequest(session, params), Body: body, Policy: noRecovery, Statuses: []int{http.StatusOK}})
	if err != nil {
		return ACPCompaction{}, err
	}
	return CompactionStrategies(ctx, conn, session)
}

func SelectExtension(ctx context.Context, conn *Connection, session string, request CapabilitySelectionRequest) ([]ExtensionSummary, error) {
	if request.Scope == "global" {
		_, err := patchSettings[protocol.ExtensionSettingsChange](ctx, conn, "extensions", request.ETag, protocol.ExtensionSettingsPatch{Defaults: protocol.SetPatch(map[string]*bool{request.Name: request.Enabled})})
		if err != nil {
			return nil, err
		}
	} else {
		request.Kind = "extensions"
		if _, err := SetCapability(ctx, conn, session, request); err != nil {
			return nil, err
		}
	}
	return ListExtensions(ctx, conn, session)
}

const (
	TonePlain   = "plain"
	ToneActive  = "active"
	ToneWarning = "warning"
	ToneMuted   = "muted"
)

type (
	PageRow    = protocol.PageRow
	PageGlance = protocol.Glance
	// PageAction is a declared action. Row says one of its bindings reads the
	// selected row, so it needs one.
	PageAction struct {
		protocol.PageAction

		Row bool
	}
)

type PageDocument struct {
	Glance                *PageGlance
	Title, Summary, Empty string
	Rows                  []PageRow
	Actions               []PageAction
	Session               *Session
	read                  *pageRead
}
type pageRead struct {
	Name, Description string
	Operation         protocol.ActionOperation
	Row               *PageRow
	Form              map[string]json.RawMessage
}
type FormField = protocol.FormField

func pageValue(wire protocol.PageDescriptor) (*PageDocument, error) {
	if wire.Title == "" || wire.Rows == nil || wire.Actions == nil {
		return nil, fieldError("page descriptor")
	}
	result := &PageDocument{Title: wire.Title, Summary: wire.Summary, Empty: wire.EmptyState, Rows: wire.Rows, Actions: []PageAction{}, Glance: wire.Glance}
	for _, action := range wire.Actions {
		converted, err := pageActionValue(action)
		if err != nil {
			return nil, err
		}
		result.Actions = append(result.Actions, converted)
	}
	return result, nil
}

func pageActionValue(action protocol.PageAction) (PageAction, error) {
	if action.ID == "" || action.Operation.PathTemplate == "" {
		return PageAction{}, fieldError("page action")
	}
	usesRow, err := actionBindingsUseRow(action.Operation)
	if err != nil {
		return PageAction{}, err
	}
	for _, field := range action.Fields {
		if field.DefaultBinding != nil && field.DefaultBinding.Source == "row" {
			usesRow = true
		}
	}
	return PageAction{PageAction: action, Row: usesRow}, nil
}

func actionBindingsUseRow(op protocol.ActionOperation) (bool, error) {
	usesRow := false
	bindingGroups := []map[string]protocol.Binding{op.Body, op.Query, op.Path, op.Headers}
	for _, bindings := range bindingGroups {
		for _, raw := range bindings {
			var binding struct {
				Source string `json:"source"`
			}
			if err := json.Unmarshal(raw, &binding); err != nil {
				return false, fieldError("page action binding")
			}
			if binding.Source == "row" {
				usesRow = true
			}
		}
	}
	return usesRow, nil
}

func decodePageDocument(data []byte) (*PageDocument, error) {
	envelope, err := object(data)
	if err != nil {
		return nil, err
	}
	page, ok := envelope["page"]
	if !ok {
		return nil, fieldError("page")
	}
	var document protocol.PageDescriptor
	if err := decodeRequired(page, &document); err != nil {
		return nil, err
	}
	return pageValue(document)
}

func readResultPage(data []byte, name, description string) (*PageDocument, error) {
	result, err := dynamicValue(data)
	if err != nil {
		return nil, err
	}
	if object, ok := result.(map[string]any); ok {
		if _, described := object["page"]; described {
			return decodePageDocument(data)
		}
	}
	formatted, err := json.MarshalIndent(result, "", "  ")
	if err != nil {
		return nil, err
	}
	rows := []PageRow{{ID: "result", Text: "Result", Detail: new(string(formatted)), Tone: TonePlain}}
	if object, ok := result.(map[string]any); ok {
		if message, ok := object["message"].(string); ok && message != "" {
			summary, _, _ := strings.Cut(message, "\n")
			rows = append([]PageRow{{ID: "message", Text: summary, Detail: &message, Tone: TonePlain}}, rows...)
		}
	}
	return &PageDocument{Title: name, Summary: description, Rows: rows, Actions: []PageAction{}}, nil
}

func dynamicValue(data []byte) (any, error) {
	if !json.Valid(data) {
		return nil, fieldError("JSON value")
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	var result any
	err := decoder.Decode(&result)
	return result, err
}

// ParseActionField keeps values typed while the terminal edits their text representation.
func ParseActionField(field FormField, text string) (json.RawMessage, error) {
	if field.Type == "hidden" {
		if err := validateFormValue(field, field.Default); err != nil {
			return nil, err
		}
		return field.Default, nil
	}
	if text == "" {
		return emptyActionFieldValue(field)
	}
	return parseActionFieldByType(field, text)
}

func emptyActionFieldValue(field protocol.FormField) (json.RawMessage, error) {
	hasDefault := field.Default != nil && string(field.Default) != "null"
	if field.Type != "text" && field.Type != "secret" && hasDefault {
		if err := validateFormValue(field, field.Default); err != nil {
			return nil, err
		}
		return field.Default, nil
	}
	if !field.Required && !hasDefault {
		return nil, nil
	}
	if field.Required {
		return nil, fmt.Errorf("%s is required", field.Label)
	}
	return parseActionFieldByType(field, "")
}

func parseActionFieldByType(field protocol.FormField, text string) (json.RawMessage, error) {
	switch field.Type {
	case "text", "secret":
		data, err := json.Marshal(text)
		return data, err
	case "choice":
		return parseChoiceField(field, text)
	case "boolean":
		if text == "true" || text == "false" {
			return json.RawMessage(text), nil
		}
	case "integer":
		return parseIntegerField(field, text)
	case "hidden":
		return field.Default, nil
	}
	return nil, fmt.Errorf("invalid %s value", field.Label)
}

func parseChoiceField(field protocol.FormField, text string) (json.RawMessage, error) {
	for _, choice := range field.Choices {
		if choice.Label == text || string(choice.Value) == text {
			return choice.Value, nil
		}
	}
	return nil, fmt.Errorf("choose one of the values for %s", field.Label)
}

func parseIntegerField(field protocol.FormField, text string) (json.RawMessage, error) {
	var number int64
	if json.Unmarshal([]byte(text), &number) != nil {
		return nil, fmt.Errorf("invalid %s value", field.Label)
	}
	if !withinRange(field, number) {
		return nil, fmt.Errorf("%s is outside its permitted range", field.Label)
	}
	return json.RawMessage(text), nil
}

func withinRange(field FormField, number int64) bool {
	return (field.Minimum == nil || float64(number) >= *field.Minimum) && (field.Maximum == nil || float64(number) <= *field.Maximum)
}

// ResolveFormField applies only the descriptor's explicit displayed-value binding.
func ResolveFormField(field FormField, row *PageRow, session *Session) (FormField, error) {
	if field.DefaultBinding == nil {
		return field, nil
	}
	if field.DefaultBinding.Source != "row" && field.DefaultBinding.Source != "session" {
		return field, fmt.Errorf("invalid displayed default source for %s", field.Label)
	}
	resolve, err := actionBindingResolver(row, nil, session)
	if err != nil {
		return field, err
	}
	binding, err := json.Marshal(field.DefaultBinding)
	if err != nil {
		return field, err
	}
	resolved, err := resolve(binding)
	if err != nil {
		return field, err
	}
	if err := validateFormValue(field, resolved); err != nil {
		return field, err
	}
	field.Default = resolved
	return field, nil
}

func validateFormValue(field FormField, raw json.RawMessage) error {
	var valid bool
	switch field.Type {
	case "hidden":
		valid = json.Valid(raw)
	case "text", "secret":
		valid = validFormScalar[string](raw)
	case "boolean":
		valid = validFormScalar[bool](raw)
	case "integer":
		var number int64
		valid = validFormScalar[int64](raw) && json.Unmarshal(raw, &number) == nil && withinRange(field, number)
	case "choice":
		valid = choiceIndex(field, raw) >= 0
	}
	if !valid {
		return fmt.Errorf("invalid displayed default for %s", field.Label)
	}
	return nil
}

func validFormScalar[T any](raw json.RawMessage) bool {
	if string(raw) == "null" {
		return false
	}
	var parsed T
	return json.Unmarshal(raw, &parsed) == nil
}

// choiceIndex is where field offers the value raw holds, or -1.
func choiceIndex(field FormField, raw json.RawMessage) int {
	wanted, err := dynamicValue(raw)
	if err != nil {
		return -1
	}
	for index, choice := range field.Choices {
		if offered, err := dynamicValue(choice.Value); err == nil && reflect.DeepEqual(wanted, offered) {
			return index
		}
	}
	return -1
}

func FormChoiceDefault(field FormField) int {
	if field.Type == "boolean" {
		if string(field.Default) == "true" {
			return 1
		}
		return 0
	}
	return max(choiceIndex(field, field.Default), 0)
}

type PageActionRequest struct {
	Row     *PageRow
	Form    map[string]json.RawMessage
	Session *Session
	Action  PageAction
}

func LoadPage(ctx context.Context, conn *Connection, session, command string) (*PageDocument, error) {
	snapshot, err := GetSession(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	if command == "/ttl" || command == "/requests" {
		return loadPlatformInspector(ctx, conn, snapshot, command)
	}
	if command == "/links" {
		command = "/link"
	}
	commands, err := ListSessionCommands(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	for _, declared := range commands {
		if declared.Name != command || declared.Delivery != "read" {
			continue
		}
		doc, _, err := readPage(ctx, conn, &snapshot, &pageRead{Name: declared.Name, Description: declared.Description, Operation: declared.Operation, Form: map[string]json.RawMessage{}})
		return doc, err
	}
	return nil, fmt.Errorf("no declared page for %s", command)
}

// readPage runs a page's read, which the page keeps for its next refresh, and
// also returns the daemon's answer.
func readPage(ctx context.Context, conn *Connection, session *Session, read *pageRead) (*PageDocument, []byte, error) {
	payload, err := executeBoundOperation(ctx, conn, read.Operation, read.Row, read.Form, session)
	if err != nil {
		return nil, nil, err
	}
	doc, err := readResultPage(payload, read.Name, read.Description)
	if err != nil {
		return nil, nil, err
	}
	doc.Session, doc.read = session, read
	return doc, payload, nil
}

func RefreshPage(ctx context.Context, conn *Connection, session, command string, previous *PageDocument) (*PageDocument, error) {
	if previous == nil || previous.read == nil {
		return LoadPage(ctx, conn, session, command)
	}
	snapshot, err := GetSession(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	doc, _, err := readPage(ctx, conn, &snapshot, previous.read)
	return doc, err
}

func ExecutePageAction(ctx context.Context, conn *Connection, request PageActionRequest) (CommandResult, error) {
	form := request.Form
	if form == nil {
		form = map[string]json.RawMessage{}
	}
	if request.Action.Operation.Method == http.MethodGet {
		read := &pageRead{Name: request.Action.Label, Operation: request.Action.Operation, Form: maps.Clone(form)}
		if request.Row != nil {
			read.Row = new(*request.Row)
		}
		doc, payload, err := readPage(ctx, conn, request.Session, read)
		return CommandResult{Result: payload, Page: doc}, err
	}
	payload, err := executeBoundOperation(ctx, conn, request.Action.Operation, request.Row, form, request.Session)
	if err != nil {
		return CommandResult{}, err
	}
	return extensionResult(payload)
}

func executeBoundOperation(ctx context.Context, conn *Connection, declared protocol.ActionOperation, row *PageRow, form map[string]json.RawMessage, session *Session) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	resolve, err := actionBindingResolver(row, form, session)
	if err != nil {
		return nil, err
	}
	route, err := resolveActionRoute(declared, resolve)
	if err != nil {
		return nil, err
	}
	method := declared.Method
	statuses, err := actionSuccessStatuses(declared, method, route, session)
	if err != nil {
		return nil, err
	}
	query, headers, err := buildActionQueryAndHeaders(declared, method, resolve)
	if err != nil {
		return nil, err
	}
	var body any
	if actionNeedsBody(declared, method) {
		body, err = buildActionBody(declared, resolve)
		if err != nil {
			return nil, err
		}
	}
	if encoded := query.Encode(); encoded != "" {
		route += "?" + encoded
	}
	target := extensionAcknowledgmentTarget(declared.OperationID)
	var resultSchema *jsonschema.Resolved
	if hasActionResultSchema(declared, method, target) {
		resultSchema, err = compileActionResultSchema(declared.ResultSchema)
		if err != nil {
			return nil, err
		}
	}
	op := operation{
		Name:     "invoke " + declared.OperationID,
		Method:   method,
		Path:     route,
		Headers:  headers,
		Body:     body,
		Policy:   actionRetryPolicy(method),
		Statuses: statuses,
	}
	if method == http.MethodGet {
		return conn.binding().requestBytes(ctx, &op)
	}
	return executeBoundMutation(ctx, conn, op, resultSchema, target)
}

func actionNeedsBody(declared protocol.ActionOperation, method string) bool {
	// GET and DELETE take a body only when the action declares one.
	return (method != http.MethodGet && method != http.MethodDelete) || len(declared.Body) > 0
}

func actionRetryPolicy(method string) retryPolicy {
	if method == http.MethodGet {
		return readRecovery
	}
	return noRecovery
}

func hasActionResultSchema(declared protocol.ActionOperation, method string, target any) bool {
	if target != nil || method == http.MethodGet || len(declared.ResultSchema) == 0 {
		return false
	}
	return string(bytes.TrimSpace(declared.ResultSchema)) != "{}"
}

type bindingResolver func(protocol.Binding) (json.RawMessage, error)

func (resolve bindingResolver) text(binding protocol.Binding) (string, error) {
	resolved, err := resolve(binding)
	if err != nil {
		return "", err
	}
	return bindingText(resolved)
}

func actionBindingResolver(row *PageRow, form map[string]json.RawMessage, session *Session) (bindingResolver, error) {
	var rowData, sessionData json.RawMessage
	if row != nil {
		var err error
		if rowData, err = json.Marshal(row); err != nil {
			return nil, err
		}
	}
	if session != nil {
		var err error
		if sessionData, err = json.Marshal(session.wire); err != nil {
			return nil, err
		}
	}
	formData, err := json.Marshal(form)
	if err != nil {
		return nil, err
	}
	return func(raw protocol.Binding) (json.RawMessage, error) {
		return resolveBinding(raw, rowData, formData, sessionData)
	}, nil
}

func resolveActionRoute(declared protocol.ActionOperation, resolve bindingResolver) (string, error) {
	template := declared.PathTemplate
	if !strings.HasPrefix(template, "/") || strings.HasPrefix(template, "//") || strings.ContainsAny(template, "?#\\") || path.Clean(template) != template {
		return "", errors.New("unsafe declared action path")
	}
	route := template
	for name, binding := range declared.Path {
		text, err := resolve.text(binding)
		if err != nil {
			return "", err
		}
		if text == "" || text == "." || text == ".." || strings.ContainsAny(text, "/\\") {
			return "", errors.New("unsafe path binding")
		}
		route = strings.ReplaceAll(route, "{"+name+"}", url.PathEscape(text))
	}
	if strings.ContainsAny(route, "{}") {
		return "", errors.New("unresolved action path")
	}
	return route, nil
}

func actionSuccessStatuses(declared protocol.ActionOperation, method, route string, session *Session) ([]int, error) {
	if !isAllowedActionRoute(method, route, session) {
		return nil, errors.New("a page cannot edit platform credentials, defaults, or daemon lifecycle")
	}
	if !isSupportedActionMethod(method) {
		return nil, errors.New("unsupported declared action method")
	}
	return declaredSuccessStatuses(declared, method)
}

func isAllowedActionRoute(method, route string, session *Session) bool {
	if strings.HasPrefix(route, "/extensions/") || method == http.MethodGet {
		return true
	}
	if session == nil || session.ID == "" {
		return false
	}
	// Native fast-mode and title-generation edits are scoped to the captured session, not arbitrary platform writes.
	sessionPrefix := "/sessions/" + url.PathEscape(session.ID)
	if method == http.MethodPatch && route == sessionPrefix+"/fast-mode" {
		return true
	}
	return method == http.MethodPost && route == sessionPrefix+"/title-generation"
}

func isSupportedActionMethod(method string) bool {
	switch method {
	case http.MethodGet, http.MethodPut, http.MethodPost, http.MethodPatch, http.MethodDelete:
		return true
	default:
		return false
	}
}

func declaredSuccessStatuses(declared protocol.ActionOperation, method string) ([]int, error) {
	if declared.SuccessStatus != nil {
		status := int(*declared.SuccessStatus)
		if (status != http.StatusOK && status != http.StatusCreated) || (method == http.MethodGet && status != http.StatusOK) {
			return nil, errors.New("unsupported declared success status")
		}
		return []int{status}, nil
	}
	if method == http.MethodGet {
		return []int{http.StatusOK}, nil
	}
	return []int{http.StatusOK, http.StatusCreated}, nil
}

func buildActionQueryAndHeaders(declared protocol.ActionOperation, method string, resolve bindingResolver) (url.Values, http.Header, error) {
	query := url.Values{}
	for name, binding := range declared.Query {
		text, err := resolve.text(binding)
		if err != nil {
			if _, optional := errors.AsType[*missingFormBindingError](err); optional {
				continue
			}
			return nil, nil, err
		}
		query.Set(name, text)
	}
	headers := http.Header{}
	for name, binding := range declared.Headers {
		if !strings.EqualFold(name, "If-Match") {
			return nil, nil, errors.New("declared actions may only bind If-Match")
		}
		text, err := resolve.text(binding)
		if err != nil {
			return nil, nil, err
		}
		if text == "" {
			return nil, nil, errors.New("the displayed resource has no validator")
		}
		headers.Set("If-Match", text)
	}
	if method == http.MethodPatch {
		headers.Set("Content-Type", "application/merge-patch+json")
	}
	return query, headers, nil
}

func buildActionBody(declared protocol.ActionOperation, resolve bindingResolver) (map[string]any, error) {
	if err := validateBodyBindings(declared.Body); err != nil {
		return nil, err
	}
	fields := map[string]any{}
	for pointer, binding := range declared.Body {
		resolved, err := resolve(binding)
		if err != nil {
			if _, optional := errors.AsType[*missingFormBindingError](err); optional {
				continue
			}
			return nil, err
		}
		field, err := dynamicValue(resolved)
		if err != nil {
			return nil, err
		}
		if err := setBodyPointer(fields, pointer, field); err != nil {
			return nil, err
		}
	}
	return fields, nil
}

func compileActionResultSchema(raw json.RawMessage) (*jsonschema.Resolved, error) {
	var schema jsonschema.Schema
	if err := json.Unmarshal(raw, &schema); err != nil {
		return nil, fmt.Errorf("invalid declared result schema: %w", err)
	}
	resolved, err := schema.Resolve(&jsonschema.ResolveOptions{Loader: func(*url.URL) (*jsonschema.Schema, error) {
		return nil, errors.New("result schemas cannot retrieve external references")
	}})
	if err != nil {
		return nil, fmt.Errorf("invalid declared result schema: %w", err)
	}
	return resolved, nil
}

func executeBoundMutation(ctx context.Context, conn *Connection, op operation, resultSchema *jsonschema.Resolved, target any) ([]byte, error) {
	var payload []byte
	err := execute(ctx, conn, op, func(data []byte) error {
		if resultSchema != nil {
			result, err := dynamicValue(data)
			if err != nil {
				return err
			}
			if err := resultSchema.Validate(result); err != nil {
				return fmt.Errorf("declared result schema: %w", err)
			}
		}
		if target != nil {
			if err := decodeRequired(data, target); err != nil {
				return err
			}
		} else if !json.Valid(data) {
			return fieldError("extension operation result")
		}
		payload = slices.Clone(data)
		return nil
	})
	return payload, err
}

func extensionResult(data []byte) (CommandResult, error) {
	result := CommandResult{Result: data, Message: "Saved."}
	var envelope struct {
		Message           string                        `json:"message"`
		Notification      *protocol.Notification        `json:"notification"`
		Page              *protocol.PageDescriptor      `json:"page"`
		Notifications     []protocol.TargetNotification `json:"notifications"`
		NotificationCount int64                         `json:"notification_count"`
		Truncated         bool                          `json:"truncated"`
	}
	if err := json.Unmarshal(data, &envelope); err != nil {
		return CommandResult{}, fieldError("extension result")
	}
	if envelope.Message != "" {
		result.Message = envelope.Message
	}
	if envelope.Notification != nil && envelope.Notification.State == "failed" {
		result.Message = "Saved; notification failed: " + value(envelope.Notification.Detail)
	}
	for _, target := range envelope.Notifications {
		if target.Notification.State == "failed" {
			if result.Message == "Saved." {
				result.Message = "Saved; notifications failed:"
			}
			result.Message += " " + target.SessionID + ": " + value(target.Notification.Detail)
		}
	}
	if envelope.Truncated {
		result.Message += fmt.Sprintf(" Notification results show %d of %d sessions.", len(envelope.Notifications), envelope.NotificationCount)
	}
	if envelope.Page != nil {
		page, err := pageValue(*envelope.Page)
		if err != nil {
			return CommandResult{}, err
		}
		result.Page = page
	}
	return result, nil
}

// Built-in operations have typed contracts independent of their page layout.
// Additional extensions describe their own result schema in the catalog.
func extensionAcknowledgmentTarget(operationID string) any {
	switch operationID {
	case "mergeLinkGroups", "unlinkWorkspace":
		return new(protocol.LinkChange)
	case "deleteWork", "deletePaperclips", "deleteSchedule":
		return new(protocol.ExtensionDeletion)
	case "createWork", "patchWork":
		return new(protocol.WorkChange)
	case "createPaperclips", "patchPaperclips":
		return new(protocol.PaperclipChange)
	case "createSchedule", "patchSchedule":
		return new(protocol.ScheduleChange)
	default:
		return nil
	}
}

// PreparedPageAction captures the descriptor and target observed before a shortcut runs.
type PreparedPageAction struct {
	Page    *PageDocument
	Request PageActionRequest
}

type pageShortcut struct {
	action, id, field, text string
}

// pageShortcuts gives each page's verbs the action they run and the field the
// text after them fills.
var pageShortcuts = map[string]map[string]pageShortcut{
	"/work": {
		"add":    {action: "create", field: "title"},
		"edit":   {action: "edit", field: "title"},
		"status": {action: "edit", field: "status"},
		"remove": {action: "delete"},
	},
	"/paperclips": {
		"acknowledge": {action: "acknowledge"},
		"dismiss":     {action: "dismiss"},
		"reply":       {action: "reply", field: "reply"},
		"resolve":     {action: "resolve", field: "resolution"},
		"remove":      {action: "delete"},
	},
}

func parsePageShortcut(command, text string) (pageShortcut, error) {
	verb, rest, _ := strings.Cut(strings.TrimSpace(text), " ")
	shortcut := pageShortcuts[command][verb]
	shortcut.text = strings.TrimSpace(rest)
	if shortcut.action == "" {
		return shortcut, fmt.Errorf("unknown %s action %q", command, verb)
	}
	if shortcut.action != "create" {
		id, remaining, err := parseShortcutItemID(shortcut.text)
		if err != nil {
			return shortcut, err
		}
		shortcut.id = id
		shortcut.text = remaining
	}
	if shortcut.field == "" && shortcut.text != "" {
		return shortcut, errors.New("this action takes only an item ID")
	}
	if shortcut.field != "" && shortcut.field != "resolution" && shortcut.text == "" {
		return shortcut, fmt.Errorf("%s requires %s", verb, shortcut.field)
	}
	return shortcut, nil
}

func parseShortcutItemID(text string) (string, string, error) {
	rawID, rest, _ := strings.Cut(text, " ")
	id, err := strconv.ParseInt(rawID, 10, 64)
	if err != nil || id < 1 {
		return "", "", errors.New("the action requires a positive item ID")
	}
	return strconv.FormatInt(id, 10), strings.TrimSpace(rest), nil
}

// PreparePageShortcut uses the page's own actions and captures off-page targets by ID.
func PreparePageShortcut(ctx context.Context, conn *Connection, session, command, text string) (*PreparedPageAction, error) {
	shortcut, err := parsePageShortcut(command, text)
	if err != nil {
		return nil, err
	}
	doc, err := LoadPage(ctx, conn, session, command)
	if err != nil {
		return nil, err
	}
	index := slices.IndexFunc(doc.Actions, func(action PageAction) bool { return action.ID == shortcut.action })
	if index < 0 {
		return nil, fmt.Errorf("%s does not offer the %s action", command, shortcut.action)
	}
	request := PageActionRequest{Action: doc.Actions[index], Session: doc.Session, Form: map[string]json.RawMessage{}}
	if shortcut.id != "" {
		row, err := shortcutRow(ctx, conn, doc.Session, command, shortcut.id)
		if err != nil {
			return nil, err
		}
		request.Row = &row
		index := slices.IndexFunc(doc.Rows, func(existing PageRow) bool { return existing.ID == row.ID })
		if index < 0 {
			doc.Rows = append(doc.Rows, row)
		} else {
			doc.Rows[index] = row
		}
	}
	if shortcut.field != "" && shortcut.text != "" {
		index := slices.IndexFunc(request.Action.Fields, func(field protocol.FormField) bool { return field.Name == shortcut.field })
		if index < 0 {
			return nil, fmt.Errorf("the action does not accept %s", shortcut.field)
		}
		parsed, err := ParseActionField(request.Action.Fields[index], shortcut.text)
		if err != nil {
			return nil, err
		}
		request.Form[shortcut.field] = parsed
	}
	return &PreparedPageAction{Page: doc, Request: request}, nil
}

func shortcutRow(ctx context.Context, conn *Connection, session *Session, command, id string) (PageRow, error) {
	var build protocol.RequestBuilder
	var route string
	if command == "/work" {
		build = protocol.NewGetWorkRequest(id, &protocol.GetWorkParams{Workspace: session.Workspace})
		route = "/extensions/work/items/" + id + "?workspace=" + url.QueryEscape(session.Workspace)
	} else {
		build = protocol.NewGetPaperclipsRequest(id)
		route = "/extensions/paperclips/items/" + id
	}
	var etag string
	data, err := conn.binding().requestBytes(ctx, &operation{Name: "read shortcut target", BuildRequest: build, Validator: &etag, Policy: readRecovery})
	if err != nil {
		return PageRow{}, err
	}
	if etag == "" {
		return PageRow{}, fieldError("shortcut target validator")
	}
	var identity, title, detail, status string
	if command == "/work" {
		var item protocol.WorkItem
		if err := decodeRequired(data, &item); err != nil {
			return PageRow{}, err
		}
		identity, title, detail, status = item.ID, item.Title, item.Notes, item.Status
	} else {
		var item protocol.Paperclip
		if err := decodeRequired(data, &item); err != nil {
			return PageRow{}, err
		}
		identity, title, detail, status = item.ID, cmp.Or(item.Title, item.Message), item.Message, item.Status
	}
	if identity != id {
		return PageRow{}, fieldError("shortcut target identity")
	}
	row := protocol.PageRow{ID: id, Text: title, Badge: &status, Detail: &detail, Tone: "plain"}
	row.Resource = &struct {
		ETag  protocol.ETag        `json:"etag"`
		URL   protocol.ResourceURL `json:"url"`
		Value protocol.DynamicJSON `json:"value"`
	}{etag, route, data}
	return row, nil
}

// DiscordChannelChange sets one channel's delivery; the names travel with it
// so the daemon can list the channel while the bot is offline.
type DiscordChannelChange struct {
	GuildID, GuildName, ChannelID, ChannelName, Delivery string
	MentionsOnly                                         bool
}

// DiscordAccess is the switches a change sets; nil keeps the stored one.
type DiscordAccess struct {
	DM, Instructions *bool
}

// The Discord types use the generated OpenAPI contract types.
type (
	// DiscordBot is a session's Discord bot as the daemon reports it, without
	// its token, which never leaves the daemon.
	DiscordBot       = protocol.DiscordBot
	DiscordBotUser   = protocol.DiscordBotUser
	DiscordBotCreate = protocol.DiscordBotCreate
	DiscordBotPatch  = protocol.DiscordBotPatch
	// DiscordGuild is one server the bot is in, with the channels it can see.
	DiscordGuild   = protocol.DiscordGuild
	DiscordChannel = protocol.DiscordChannel
	DiscordDMs     = protocol.DiscordDMs
	DiscordOwner   = protocol.DiscordOwner
	// DiscordPerson is someone the bot listens to besides its owner.
	DiscordPerson = protocol.DiscordAllowed
	// DiscordRequest is someone whose DMs were refused because they are not on
	// the allow list.
	DiscordRequest = protocol.DiscordRequest
)

var (
	discordStates     = []string{"disabled", "connecting", "online", "reconnecting", "failed"}
	discordDeliveries = []string{"off", "turn", "tool"}
)

func brokenDiscordBot(bot DiscordBot) bool {
	return bot.ID == "" || bot.SessionID == "" || bot.ETag == "" || !slices.Contains(discordStates, bot.State)
}

func requestDiscordBot(ctx context.Context, conn *Connection, op operation) (DiscordBot, error) {
	return requestJSON(ctx, conn, op, expect("discord bot", func(bot DiscordBot) bool { return !brokenDiscordBot(bot) }))
}

// ListDiscordBots lists the bots of every session, ordered by session and name.
func ListDiscordBots(ctx context.Context, conn *Connection) ([]DiscordBot, error) {
	page, err := requestJSON(ctx, conn, operation{Name: "list discord bots", BuildRequest: protocol.NewListDiscordBotsRequest(), Policy: readRecovery},
		expect("discord bot", func(page protocol.DiscordBotPage) bool { return !slices.ContainsFunc(page.Items, brokenDiscordBot) }))
	return page.Items, err
}

// CreateDiscordBot gives a session its bot; a session has at most one.
func CreateDiscordBot(ctx context.Context, conn *Connection, request DiscordBotCreate) (DiscordBot, error) {
	return requestDiscordBot(ctx, conn, operation{Name: "create discord bot", BuildRequest: protocol.NewCreateDiscordBotRequest(), Body: request, Policy: noRecovery, Statuses: []int{http.StatusCreated}})
}

// EditDiscordBot changes a bot at the ETag it was read at; a stale ETag is
// refused.
func EditDiscordBot(ctx context.Context, conn *Connection, id, etag string, patch DiscordBotPatch) (DiscordBot, error) {
	return requestDiscordBot(ctx, conn, operation{Name: "edit discord bot", BuildRequest: protocol.NewPatchDiscordBotRequest(id, &protocol.PatchDiscordBotParams{IfMatch: etag}), Body: patch, Policy: noRecovery})
}

// DeleteDiscordBot removes a bot with its channels and DM lists.
func DeleteDiscordBot(ctx context.Context, conn *Connection, id, etag string) error {
	return discordDeletion(ctx, conn, "delete discord bot", id, protocol.NewDeleteDiscordBotRequest(id, &protocol.DeleteDiscordBotParams{IfMatch: etag}))
}

// discordDeletion runs a DELETE that answers {"deleted": id}.
func discordDeletion(ctx context.Context, conn *Connection, name, id string, build protocol.RequestBuilder) error {
	_, err := requestJSON(ctx, conn, operation{Name: name, BuildRequest: build, Policy: noRecovery},
		expect("deleted", func(deletion protocol.DiscordUserDeletion) bool { return deletion.Deleted == id }))
	return err
}

// ListDiscordGuilds reads the servers and channels from the running bot; the
// daemon answers 503 bot_offline while it is not online.
func ListDiscordGuilds(ctx context.Context, conn *Connection, id string) ([]DiscordGuild, error) {
	list, err := requestJSON(ctx, conn, operation{Name: "list discord channels", BuildRequest: protocol.NewListDiscordGuildsRequest(id), Policy: readRecovery}, expect("delivery", func(list protocol.DiscordGuildList) bool {
		for _, guild := range list.Guilds {
			for _, channel := range guild.Channels {
				if !slices.Contains(discordDeliveries, channel.Delivery) {
					return false
				}
			}
		}
		return true
	}))
	return list.Guilds, err
}

// SetDiscordChannel sets how one channel reaches the session; off stops it.
func SetDiscordChannel(ctx context.Context, conn *Connection, botID string, change DiscordChannelChange) error {
	request := protocol.DiscordChannelSetting{Delivery: change.Delivery, MentionsOnly: &change.MentionsOnly, GuildID: &change.GuildID, GuildName: &change.GuildName, ChannelName: &change.ChannelName}
	_, err := requestJSON(ctx, conn, operation{Name: "set discord channel", BuildRequest: protocol.NewPutDiscordChannelRequest(botID, change.ChannelID), Body: request, Policy: noRecovery},
		expect("channel", func(state protocol.DiscordChannelState) bool {
			return state.ChannelID == change.ChannelID && slices.Contains(discordDeliveries, state.Delivery)
		}))
	return err
}

// GetDiscordDMs reads who may DM the bot and who asked to; requests come
// newest first.
func GetDiscordDMs(ctx context.Context, conn *Connection, id string) (DiscordDMs, error) {
	return requestJSON(ctx, conn, operation{Name: "read discord dms", BuildRequest: protocol.NewGetDiscordDMsRequest(id), Policy: readRecovery},
		expect("owner", func(dms DiscordDMs) bool { return dms.Owner.UserID != "" }))
}

// SetDiscordPerson adds someone or changes their switches; a new person may
// DM and does not instruct. Letting them DM clears their request. An empty
// name asks the daemon to look it up on Discord.
func SetDiscordPerson(ctx context.Context, conn *Connection, botID, userID, name string, access DiscordAccess) error {
	request := protocol.DiscordAllow{Name: optionalText(name), Dm: access.DM, Instructions: access.Instructions}
	_, err := requestJSON(ctx, conn, operation{Name: "set discord person", BuildRequest: protocol.NewPutDiscordDMRequest(botID, userID), Body: request, Policy: noRecovery},
		expect("user_id", func(person DiscordPerson) bool { return person.UserID == userID }))
	return err
}

// RemoveDiscordDM takes someone off the list, both switches at once; the
// owner stays.
func RemoveDiscordDM(ctx context.Context, conn *Connection, botID, userID string) error {
	return discordDeletion(ctx, conn, "remove discord dm", userID, protocol.NewDeleteDiscordDMRequest(botID, userID))
}

// DismissDiscordRequest forgets a refused DM without allowing its sender.
func DismissDiscordRequest(ctx context.Context, conn *Connection, botID, userID string) error {
	return discordDeletion(ctx, conn, "dismiss discord dm request", userID, protocol.NewDeleteDiscordRequestRequest(botID, userID))
}

// WebhookResult is a webhook change as saved. Secret is set only when the
// change made one.
type WebhookResult struct {
	Hook            *protocol.HookConfigurationResource
	Secret, Message string
}
type (
	WebhookCreateRequest = protocol.HookCreate
	WebhookPatch         = protocol.HookPatch
	WebhookAction        string
)

const (
	WebhookCreate       WebhookAction = "create"
	WebhookSignature    WebhookAction = "signature"
	WebhookRotate       WebhookAction = "rotate"
	WebhookEnable       WebhookAction = "enable"
	WebhookDisable      WebhookAction = "disable"
	WebhookDelete       WebhookAction = "delete"
	WebhookAgentEnable  WebhookAction = "agent_enable"
	WebhookAgentDisable WebhookAction = "agent_disable"
)

// WebhookRequest is a captured terminal form operation, not a public dispatcher.
type WebhookRequest struct {
	Action                                                WebhookAction
	HookID, SessionID, Name, Secret, Header, Prefix, ETag string
}

var webhookNamePattern = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

// ListWebhooks lists the webhooks of one session, or of every session when
// sessionID is empty.
func ListWebhooks(ctx context.Context, conn *Connection, sessionID string) ([]protocol.Hook, error) {
	hooks := []protocol.Hook{}
	params := protocol.ListHooksParams{Limit: new(int64(200)), SessionID: optionalText(sessionID)}
	op := operation{Name: "list webhooks", BuildRequest: protocol.NewListHooksRequest(&params), Policy: readRecovery}
	for page, err := range requestPages(ctx, conn, op, &params.Next, func(page protocol.HookPage) *string { return page.Next }) {
		if err != nil {
			return nil, err
		}
		if slices.ContainsFunc(page.Items, func(hook protocol.Hook) bool { return hook.ConfigurationResource.ETag == "" }) {
			return nil, fieldError("hook validator")
		}
		hooks = append(hooks, page.Items...)
	}
	return hooks, nil
}

func hookChange(ctx context.Context, conn *Connection, op operation, secret bool) (*WebhookResult, error) {
	w, err := requestJSON(ctx, conn, op, func(w protocol.HookChange) error {
		if w.Resource.ETag == "" || w.Resource.Value.ID == "" {
			return fieldError("hook resource")
		}
		if secret && value(w.Secret) == "" {
			return fieldError("hook secret")
		}
		if !secret && w.Secret != nil {
			return fieldError("unexpected hook secret")
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	r := &WebhookResult{Hook: &w.Resource, Secret: value(w.Secret), Message: "Saved."}
	if w.Notification.State == "failed" {
		r.Message = "Saved; notification failed: " + value(w.Notification.Detail)
	}
	return r, nil
}

func CreateWebhook(ctx context.Context, conn *Connection, request WebhookCreateRequest) (*WebhookResult, error) {
	if !webhookNamePattern.MatchString(request.Name) || request.SessionID == "" {
		return nil, errors.New("webhook creation requires a session and a valid name")
	}
	return hookChange(ctx, conn, operation{Name: "create webhook", BuildRequest: protocol.NewCreateHookRequest(), Body: request, Policy: noRecovery, Statuses: []int{http.StatusCreated}}, true)
}

func EditWebhook(ctx context.Context, conn *Connection, id, etag string, patch WebhookPatch) (*WebhookResult, error) {
	return hookChange(ctx, conn, operation{Name: "edit webhook", BuildRequest: protocol.NewPatchHookRequest(id, &protocol.PatchHookParams{View: "configuration", IfMatch: etag}), Body: patch, Policy: noRecovery}, false)
}

func RotateWebhookSecret(ctx context.Context, conn *Connection, id, etag, secret string) (*WebhookResult, error) {
	return hookChange(ctx, conn, operation{Name: "rotate webhook secret", BuildRequest: protocol.NewRotateHookSecretRequest(id, &protocol.RotateHookSecretParams{IfMatch: etag}), Body: protocol.HookSecretRequest{Secret: optionalText(secret)}, Policy: noRecovery}, true)
}

func DeleteWebhook(ctx context.Context, conn *Connection, id, etag string) (*WebhookResult, error) {
	w, err := requestJSON(ctx, conn, operation{Name: "delete webhook", BuildRequest: protocol.NewDeleteHookRequest(id, &protocol.DeleteHookParams{View: "configuration", IfMatch: etag}), Policy: noRecovery},
		expect("deleted hook", func(w protocol.ExtensionDeletion) bool { return w.ID == id }))
	r := &WebhookResult{Message: "Deleted."}
	if w.Notification.State == "failed" {
		r.Message += " Notification failed: " + value(w.Notification.Detail)
	}
	return r, err
}

// GetWebhookPermission says whether the session's agent may manage its
// webhooks, with the validator SetWebhookPermission sends back.
func GetWebhookPermission(ctx context.Context, conn *Connection, id string) (allowed bool, etag string, err error) {
	w, err := requestJSON(ctx, conn, operation{Name: "read webhook agent permission", BuildRequest: protocol.NewGetHookPermissionRequest(id), Validator: &etag, Policy: readRecovery},
		expect("webhook permission", func(w protocol.HookPermission) bool { return w.SessionID == id && etag != "" }))
	return w.AgentManage, etag, err
}

func SetWebhookPermission(ctx context.Context, conn *Connection, id, etag string, enabled bool) (*WebhookResult, error) {
	w, err := requestJSON(ctx, conn, operation{Name: "edit webhook agent permission", BuildRequest: protocol.NewPatchHookPermissionRequest(id, &protocol.PatchHookPermissionParams{IfMatch: etag}), Body: protocol.HookPermissionPatch{AgentManage: protocol.SetPatch(enabled)}, Policy: noRecovery},
		expect("webhook permission acknowledgment", func(w protocol.HookPermissionChange) bool {
			return w.Resource.Value.SessionID == id && w.Resource.ETag != "" && w.Resource.Value.AgentManage == enabled
		}))
	if err != nil {
		return nil, err
	}
	result := &WebhookResult{Message: "Saved agent permission."}
	if w.Notification.State == "failed" {
		result.Message += " Notification failed: " + value(w.Notification.Detail)
	}
	return result, nil
}

// invitationTimeout is how long InviteBrowser waits for the answer. The
// daemon answers within 33 seconds of the request's arrival: its invitation
// deadline, iroh.invitation_ms in apps/albedo/src/albedo/http/iroh/iroh.gleam,
// covers the web address check (5 s), measuring the relays (8 s), saving, and
// the helper's start (18 s), and the answer follows within a second.
const invitationTimeout = 35 * time.Second

// InviteBrowser creates an invitation, which replaces the open one. A non-nil
// webURL is the address this invitation opens in place of the saved one; the
// daemon refuses an unusable one before it replaces anything.
func InviteBrowser(ctx context.Context, conn *Connection, name *string, webURL *protocol.IrohWebURL) (protocol.IrohInvitation, error) {
	return requestJSON[protocol.IrohInvitation](ctx, conn, operation{
		Name:         "invite a browser",
		BuildRequest: protocol.NewCreatePairingInvitationRequest(),
		Body:         protocol.IrohInviteRequest{Name: name, WebURL: webURL},
		Timeout:      invitationTimeout,
		Statuses:     []int{201},
	})
}

// ListPairedBrowsers also returns the validator for the pairing addresses,
// which ConfigurePairing sends back.
func ListPairedBrowsers(ctx context.Context, conn *Connection) (protocol.IrohBrowsers, string, error) {
	var etag string
	list, err := requestJSON[protocol.IrohBrowsers](ctx, conn, operation{
		Name: "list paired apps", Policy: readRecovery, Validator: &etag,
		BuildRequest: protocol.NewListPairedBrowsersRequest(),
	})
	return list, etag, err
}

func RenameBrowser(ctx context.Context, conn *Connection, id, name string) error {
	return requestDone(ctx, conn, operation{
		Name:         "rename a pairing",
		BuildRequest: protocol.NewRenamePairedBrowserRequest(id),
		Body:         protocol.IrohRenameRequest{Name: name},
	})
}

func RevokeBrowser(ctx context.Context, conn *Connection, id string) error {
	return requestDone(ctx, conn, operation{
		Name:         "remove a paired browser",
		BuildRequest: protocol.NewRevokePairedBrowserRequest(id),
	})
}

func DisablePairing(ctx context.Context, conn *Connection) error {
	return requestDone(ctx, conn, operation{
		Name:         "disable pairing",
		BuildRequest: protocol.NewDisablePairingRequest(),
	})
}

// ConfigurePairing saves the pairing addresses present in change. A cleared
// field restores that address's default. The daemon refuses the change when the
// addresses no longer match etag, the validator from ListPairedBrowsers.
func ConfigurePairing(ctx context.Context, conn *Connection, etag string, change protocol.IrohAddressPatch) (protocol.IrohAddresses, error) {
	return requestJSON[protocol.IrohAddresses](ctx, conn, operation{
		Name:         "change the pairing addresses",
		BuildRequest: protocol.NewConfigurePairingRequest(&protocol.ConfigurePairingParams{IfMatch: etag}),
		Body:         change,
	})
}

func GetPhotonStatus(ctx context.Context, conn *Connection) (protocol.PhotonStatus, error) {
	return requestJSON[protocol.PhotonStatus](ctx, conn, operation{
		Name: "read Photon readiness", Policy: readRecovery,
		BuildRequest: protocol.NewGetPhotonStatusRequest(),
	})
}

type (
	Persona           = protocol.PersonaMetadata
	PersonaDefinition = protocol.PersonaDefinition
	PersonaExport     = protocol.PersonaExport
	PersonaWrite      = protocol.PersonaWrite
)

func ListPersonas(ctx context.Context, conn *Connection, workspace string) ([]Persona, error) {
	page, err := requestJSON[protocol.PersonaPage](ctx, conn, operation{Name: "list personas", BuildRequest: protocol.NewListPersonasRequest(&protocol.ListPersonasParams{Workspace: workspace}), Policy: readRecovery})
	return page.Items, err
}

func GetPersona(ctx context.Context, conn *Connection, workspace, id string) (PersonaDefinition, string, error) {
	return requestPersona(ctx, conn, operation{Name: "read persona", BuildRequest: protocol.NewGetPersonaRequest(id, &protocol.GetPersonaParams{Workspace: workspace}), Policy: readRecovery})
}

// requestPersona also returns the validator the daemon must send with a persona.
func requestPersona(ctx context.Context, conn *Connection, op operation) (PersonaDefinition, string, error) {
	var etag string
	op.Validator = &etag
	persona, err := requestJSON(ctx, conn, op, expect("persona ETag", func(PersonaDefinition) bool { return strings.TrimSpace(etag) != "" }))
	return persona, etag, err
}

func ExportPersona(ctx context.Context, conn *Connection, workspace, id string) (PersonaExport, error) {
	return requestJSON[PersonaExport](ctx, conn, operation{Name: "export persona", BuildRequest: protocol.NewExportPersonaRequest(id, &protocol.ExportPersonaParams{Workspace: workspace}), Policy: readRecovery})
}

// personaCondition replaces the revision etag names, or without one only creates.
func personaCondition(etag string) (ifMatch, ifNoneMatch *string) {
	if etag == "" {
		return nil, new("*")
	}
	return &etag, nil
}

// SavePersona creates an exact-scope persona or replaces the inspected revision.
// A failed save is never retried: the caller must reconcile the observed head.
func SavePersona(ctx context.Context, conn *Connection, workspace, id, etag string, draft PersonaWrite) (PersonaDefinition, string, error) {
	draft.Workspace, draft.Includes = workspace, nonNil(draft.Includes)
	var params protocol.SavePersonaParams
	params.IfMatch, params.IfNoneMatch = personaCondition(etag)
	return requestPersona(ctx, conn, operation{Name: "save persona", BuildRequest: protocol.NewSavePersonaRequest(id, &params), Body: draft, Policy: noRecovery})
}

func ImportPersona(ctx context.Context, conn *Connection, workspace, path, etag string) (PersonaDefinition, string, error) {
	var params protocol.ImportPersonaParams
	params.IfMatch, params.IfNoneMatch = personaCondition(etag)
	return requestPersona(ctx, conn, operation{Name: "import persona", BuildRequest: protocol.NewImportPersonaRequest(&params), Body: protocol.PersonaImport{Workspace: workspace, Path: path}, Policy: noRecovery})
}

func ArchivePersona(ctx context.Context, conn *Connection, workspace, id, etag string) error {
	return requestDone(ctx, conn, operation{Name: "archive persona", BuildRequest: protocol.NewDeletePersonaRequest(id, &protocol.DeletePersonaParams{Workspace: workspace, IfMatch: etag}), Policy: noRecovery})
}

type PersonaReloadResult protocol.PersonaReloadResult

func ReloadPersonas(ctx context.Context, conn *Connection, workspace string) (PersonaReloadResult, error) {
	result, err := requestJSON[protocol.PersonaReloadResult](ctx, conn, operation{Name: "reload persona files", BuildRequest: protocol.NewReloadPersonasRequest(), Body: protocol.PersonaReloadRequest{Workspace: workspace}, Policy: noRecovery, Timeout: completedActionTimeout})
	return PersonaReloadResult(result), err
}

func (r PersonaReloadResult) Message() string {
	var message strings.Builder
	fmt.Fprintf(&message, "Personas: %d imported, %d unchanged, %d conflicts, %d errors.", len(r.Imported), len(r.Unchanged), len(r.Conflicts), len(r.Errors))
	for _, conflict := range r.Conflicts {
		scope := conflict.Workspace
		if scope == "" {
			scope = "global"
		}
		fmt.Fprintf(&message, "\n%s/%s: %s", scope, conflict.ID, conflict.Message)
	}
	for _, failure := range r.Errors {
		fmt.Fprintf(&message, "\n%s: %s", failure.Path, failure.Message)
	}
	return message.String()
}

// PersonaPrompts resolves a catalog definition at the human adapter boundary.
// Session configuration stores the resulting value and provenance, never a live
// catalog reference.
func PersonaPrompts(definition PersonaDefinition) protocol.PromptSet {
	var system *string
	if strings.TrimSpace(definition.Instructions) != "" {
		system = &definition.Instructions
	}
	var revision *int64
	if definition.Revision > 0 {
		revision = &definition.Revision
	}
	workspace := definition.Workspace
	source := protocol.PromptSource{
		Name: definition.Name, Path: definition.Source,
		Workspace: &workspace,
		ID:        optionalText(definition.ID), Revision: revision,
	}
	return protocol.PromptSet{
		System: system, Compaction: definition.Compaction,
		Sources: []protocol.PromptSource{source},
	}
}

type PersonaDefaults struct {
	ProviderProfile string
	Model           string
	Effort          string
}

// PersonaDefaultsFor resolves authored model defaults into the separate wire fields.
func PersonaDefaultsFor(definition PersonaDefinition) (PersonaDefaults, error) {
	defaults := PersonaDefaults{}
	if definition.Model != nil {
		if *definition.Model == "" {
			return PersonaDefaults{}, errors.New("persona model must not be empty")
		}
		if strings.Contains(*definition.Model, "/") {
			profile, model, _ := strings.Cut(*definition.Model, "/")
			if profile == "" || model == "" {
				return PersonaDefaults{}, fmt.Errorf("persona model %q must be provider/model", *definition.Model)
			}
			defaults.ProviderProfile = profile
			defaults.Model = model
		} else {
			defaults.Model = *definition.Model
		}
	}
	if definition.Effort != nil {
		defaults.Effort = *definition.Effort
	}
	return defaults, nil
}

// ApplyPersonaDefaults applies a selected human persona's defaults, unless the
// person explicitly chose a model; its effort default remains independent.
func ApplyPersonaDefaults(definition PersonaDefinition, request *CreateSessionRequest, explicitModel bool) error {
	if request == nil {
		return errors.New("persona defaults require a creation request")
	}
	if explicitModel {
		definition.Model = nil
	}
	defaults, err := PersonaDefaultsFor(definition)
	if err != nil {
		return err
	}
	if !explicitModel && defaults.Model != "" {
		request.Model = defaults.Model
		if defaults.ProviderProfile != "" {
			request.Provider = defaults.ProviderProfile
		}
	}
	if defaults.Effort != "" {
		request.Effort = defaults.Effort
	}
	return nil
}

func SelectSessionPersona(ctx context.Context, conn *Connection, session Session, id string, applyDefaults bool) (Session, error) {
	patch := map[string]any{"prompts": nil, "assistant_name": nil}
	if id != "" {
		definition, _, err := GetPersona(ctx, conn, session.Workspace, id)
		if err != nil {
			return Session{}, err
		}
		prompts := PersonaPrompts(definition)
		patch["prompts"] = prompts
		patch["assistant_name"] = definition.Name
		if applyDefaults {
			defaults, err := PersonaDefaultsFor(definition)
			if err != nil {
				return Session{}, err
			}
			if defaults.Model != "" {
				patch["model"] = defaults.Model
				if defaults.ProviderProfile != "" {
					patch["provider_profile"] = defaults.ProviderProfile
				}
			}
			if defaults.Effort != "" {
				patch["effort"] = defaults.Effort
			}
		}
	}
	saved, err := patchSession(ctx, conn, session.ID, protocol.PatchSessionParams{IfMatch: session.ETag}, patch)
	if err != nil {
		return Session{}, err
	}
	session.wire.ConfigurationEtag, session.wire.ContextWindow = saved.ETag, saved.Value.ContextWindow
	session.wire.Prompts = saved.Value.Prompts
	session.wire.AssistantName = saved.Value.AssistantName
	session.wire.ProviderProfile = saved.Value.ProviderProfile
	session.wire.Model = saved.Value.Model
	session.wire.Effort = saved.Value.Effort
	session.wire.Fast = saved.Value.Fast
	session.wire.CyberAccess = saved.Value.CyberAccess
	return sessionValue(session.wire), nil
}
