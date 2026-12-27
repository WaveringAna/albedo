package daemon

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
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
type ExtensionSelectionRequest struct {
	Name, Scope, ETag string
	Enabled           *bool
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
			quarantine = value(candidate.Diagnostic)
		}
		item := ExtensionSummary{Name: candidate.ID, Title: candidate.Title, Description: value(candidate.Description), Quarantined: quarantine, Enabled: candidate.EffectiveEnabled, Overridden: candidate.SessionOverride != nil, GlobalEnabled: candidate.GlobalPreference == nil || *candidate.GlobalPreference, Requires: candidate.Dependencies, SessionETag: configuration.ETag, GlobalETag: settings.ETags["extensions"]}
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
		switch {
		case strategy == nil:
			changes[name] = nil
		case name == *strategy:
			enabled := true
			changes[name] = &enabled
		default:
			disabled := false
			changes[name] = &disabled
		}
	}
	body := protocol.SessionPatch{Selection: protocol.SetPatch(protocol.SelectionPatch{Extensions: protocol.SetNullablePatch(changes)})}
	params := &protocol.PatchSessionParams{IfMatch: configuration.ETag}
	headers := http.Header{}
	if token != "" {
		params.AlbedoAttachmentToken = &token
		headers.Set("Albedo-Attachment-Token", token)
	}
	err = executeMutation(ctx, conn, operation{
		Name: "set session compaction strategy",
		BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewPatchSessionRequestWithBody(base, session, params, "application/merge-patch+json", body)
		},
		Body:    body,
		Headers: headers,
		Policy:  noRecovery,
	}, []int{200}, func([]byte, int) error { return nil })
	if err != nil {
		return ACPCompaction{}, err
	}
	return CompactionStrategies(ctx, conn, session)
}

func SelectExtension(ctx context.Context, conn *Connection, session string, request ExtensionSelectionRequest) ([]ExtensionSummary, error) {
	if request.Scope == "global" {
		var change protocol.ExtensionSettingsChange
		err := patchSettingsGroup(ctx, conn, "extensions", request.ETag, protocol.ExtensionSettingsPatch{Defaults: protocol.SetPatch(map[string]*bool{request.Name: request.Enabled})}, &change)
		if err != nil {
			return nil, err
		}
	} else {
		if _, err := setSelection(ctx, conn, session, "extensions", request.Name, "", request.Scope, request.ETag, request.Enabled); err != nil {
			return nil, err
		}
	}
	return ListExtensions(ctx, conn, session)
}

type PageTone string

const (
	TonePlain   PageTone = "plain"
	ToneActive  PageTone = "active"
	ToneWarning PageTone = "warning"
	ToneMuted   PageTone = "muted"
)

type PageRow struct {
	ID, Text, Badge, Detail string
	Tone                    PageTone
	wire                    protocol.PageRow
}
type PageAction struct {
	ID, Key, Label, Confirmation string
	Row, Confirm                 bool
	Fields                       []protocol.FormField
	Operation                    protocol.ActionOperation
}
type PageGlance struct {
	Title string
	Rows  []PageRow
	URL   string
}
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

func pageRowValue(row protocol.PageRow) PageRow {
	return PageRow{ID: row.ID, Text: row.Text, Badge: value(row.Badge), Tone: PageTone(row.Tone), Detail: value(row.Detail), wire: row}
}

func glanceValue(glance protocol.Glance) *PageGlance {
	result := &PageGlance{Title: glance.Title, URL: glance.URL}
	for _, row := range glance.Rows {
		result.Rows = append(result.Rows, pageRowValue(row))
	}
	return result
}

func pageValue(wire protocol.PageDescriptor) (*PageDocument, error) {
	if wire.Title == "" || wire.Rows == nil || wire.Actions == nil {
		return nil, fieldError("page descriptor")
	}
	result := &PageDocument{Title: wire.Title, Summary: wire.Summary, Empty: wire.EmptyState, Rows: []PageRow{}, Actions: []PageAction{}}
	for _, row := range wire.Rows {
		result.Rows = append(result.Rows, pageRowValue(row))
	}
	for _, action := range wire.Actions {
		converted, err := pageActionValue(action)
		if err != nil {
			return nil, err
		}
		result.Actions = append(result.Actions, converted)
	}
	if wire.Glance != nil {
		result.Glance = glanceValue(*wire.Glance)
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
	return PageAction{
		ID:           action.ID,
		Key:          value(action.KeyboardHint),
		Label:        action.Label,
		Confirmation: value(action.Confirmation),
		Confirm:      action.Confirmation != nil,
		Row:          usesRow,
		Fields:       action.Fields,
		Operation:    action.Operation,
	}, nil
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
	rows := []PageRow{{ID: "result", Text: "Result", Detail: string(formatted), Tone: TonePlain}}
	if object, ok := result.(map[string]any); ok {
		if message, ok := object["message"].(string); ok && message != "" {
			summary, _, _ := strings.Cut(message, "\n")
			rows = append([]PageRow{{ID: "message", Text: summary, Detail: message, Tone: TonePlain}}, rows...)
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

func actionFieldValue(field protocol.FormField, text string) (json.RawMessage, error) {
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
	if (field.Minimum != nil && float64(number) < *field.Minimum) || (field.Maximum != nil && float64(number) > *field.Maximum) {
		return nil, fmt.Errorf("%s is outside its permitted range", field.Label)
	}
	return json.RawMessage(text), nil
}

// ParseActionField keeps values typed while the terminal edits their text representation.
func ParseActionField(field FormField, text string) (json.RawMessage, error) {
	return actionFieldValue(field, text)
}

// ResolveFormField applies only the descriptor's explicit displayed-value binding.
func ResolveFormField(field FormField, row *PageRow, session *Session) (FormField, error) {
	if field.DefaultBinding == nil {
		return field, nil
	}
	if field.DefaultBinding.Source != "row" && field.DefaultBinding.Source != "session" {
		return field, fmt.Errorf("invalid displayed default source for %s", field.Label)
	}
	var rowData, sessionData json.RawMessage
	if row != nil {
		var err error
		if rowData, err = json.Marshal(row.wire); err != nil {
			return field, err
		}
	}
	if session != nil {
		var err error
		if sessionData, err = json.Marshal(session.wire); err != nil {
			return field, err
		}
	}
	binding, err := json.Marshal(field.DefaultBinding)
	if err != nil {
		return field, err
	}
	resolved, err := resolveBinding(binding, rowData, nil, sessionData)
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
		valid = validFormInteger(field, raw)
	case "choice":
		valid = validFormChoice(field, raw)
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

func validFormInteger(field FormField, raw json.RawMessage) bool {
	if string(raw) == "null" {
		return false
	}
	var number int64
	if json.Unmarshal(raw, &number) != nil {
		return false
	}
	if field.Minimum != nil && float64(number) < *field.Minimum {
		return false
	}
	return field.Maximum == nil || float64(number) <= *field.Maximum
}

func validFormChoice(field FormField, raw json.RawMessage) bool {
	received, err := dynamicValue(raw)
	if err != nil {
		return false
	}
	for _, choice := range field.Choices {
		candidate, err := dynamicValue(choice.Value)
		if err == nil && reflect.DeepEqual(received, candidate) {
			return true
		}
	}
	return false
}

func FormChoiceDefault(field FormField) int {
	wanted, err := dynamicValue(field.Default)
	if err != nil {
		return 0
	}
	if field.Type == "boolean" {
		if flag, ok := wanted.(bool); ok && flag {
			return 1
		}
		return 0
	}
	for index, choice := range field.Choices {
		candidate, err := dynamicValue(choice.Value)
		if err == nil && reflect.DeepEqual(wanted, candidate) {
			return index
		}
	}
	return 0
}

type PageActionRequest struct {
	Action  PageAction
	Row     *PageRow
	Form    map[string]json.RawMessage
	Session *Session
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
		payload, err := executeBoundOperation(ctx, conn, declared.Operation, nil, map[string]json.RawMessage{}, &snapshot)
		if err != nil {
			return nil, err
		}
		doc, err := readResultPage(payload, declared.Name, declared.Description)
		if err == nil {
			doc.Session = &snapshot
			doc.read = &pageRead{Name: declared.Name, Description: declared.Description, Operation: declared.Operation, Form: map[string]json.RawMessage{}}
		}
		return doc, err
	}
	return nil, fmt.Errorf("no declared page for %s", command)
}

func RefreshPage(ctx context.Context, conn *Connection, session, command string, previous *PageDocument) (*PageDocument, error) {
	if previous == nil || previous.read == nil {
		return LoadPage(ctx, conn, session, command)
	}
	snapshot, err := GetSession(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	read := previous.read
	payload, err := executeBoundOperation(ctx, conn, read.Operation, read.Row, read.Form, &snapshot)
	if err != nil {
		return nil, err
	}
	doc, err := readResultPage(payload, read.Name, read.Description)
	if err == nil {
		doc.Session, doc.read = &snapshot, read
	}
	return doc, err
}

func ExecutePageAction(ctx context.Context, conn *Connection, request PageActionRequest) (CommandResult, error) {
	form := request.Form
	if form == nil {
		form = map[string]json.RawMessage{}
	}
	payload, err := executeBoundOperation(ctx, conn, request.Action.Operation, request.Row, form, request.Session)
	if err != nil {
		return CommandResult{}, err
	}
	if request.Action.Operation.Method == http.MethodGet {
		doc, err := readResultPage(payload, request.Action.Label, "")
		if err != nil {
			return CommandResult{}, err
		}
		doc.Session = request.Session
		var row *PageRow
		if request.Row != nil {
			captured := *request.Row
			row = &captured
		}
		doc.read = &pageRead{Name: request.Action.Label, Operation: request.Action.Operation, Row: row, Form: maps.Clone(form)}
		return CommandResult{Result: payload, Page: doc}, nil
	}
	return extensionResult(payload), nil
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
		Name:    "invoke " + declared.OperationID,
		Method:  method,
		Path:    route,
		Headers: headers,
		Body:    body,
		Policy:  actionRetryPolicy(method),
	}
	if method == http.MethodGet {
		return conn.binding().requestBytes(ctx, op, responseLimits{successStatuses: statuses, bodyBytes: 1048576, errorBytes: 65536})
	}
	return executeBoundMutation(ctx, conn, op, statuses, resultSchema, target)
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

func actionBindingResolver(row *PageRow, form map[string]json.RawMessage, session *Session) (func(protocol.Binding) (json.RawMessage, error), error) {
	var rowData, sessionData json.RawMessage
	if row != nil {
		var err error
		if rowData, err = json.Marshal(row.wire); err != nil {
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

func resolveActionRoute(declared protocol.ActionOperation, resolve func(protocol.Binding) (json.RawMessage, error)) (string, error) {
	template := declared.PathTemplate
	if !strings.HasPrefix(template, "/") || strings.HasPrefix(template, "//") || strings.ContainsAny(template, "?#\\") || path.Clean(template) != template {
		return "", errors.New("unsafe declared action path")
	}
	route := template
	for name, binding := range declared.Path {
		resolved, err := resolve(binding)
		if err != nil {
			return "", err
		}
		text, err := bindingText(resolved)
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

func buildActionQueryAndHeaders(declared protocol.ActionOperation, method string, resolve func(protocol.Binding) (json.RawMessage, error)) (url.Values, http.Header, error) {
	query := url.Values{}
	for name, binding := range declared.Query {
		resolved, err := resolve(binding)
		if err != nil {
			if _, optional := errors.AsType[*missingFormBindingError](err); optional {
				continue
			}
			return nil, nil, err
		}
		text, err := bindingText(resolved)
		if err != nil {
			return nil, nil, err
		}
		query.Set(name, text)
	}
	headers := http.Header{}
	for name, binding := range declared.Headers {
		if !strings.EqualFold(name, "If-Match") {
			return nil, nil, errors.New("declared actions may only bind If-Match")
		}
		resolved, err := resolve(binding)
		if err != nil {
			return nil, nil, err
		}
		text, err := bindingText(resolved)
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

func buildActionBody(declared protocol.ActionOperation, resolve func(protocol.Binding) (json.RawMessage, error)) (map[string]any, error) {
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

func executeBoundMutation(ctx context.Context, conn *Connection, op operation, statuses []int, resultSchema *jsonschema.Resolved, target any) ([]byte, error) {
	var payload []byte
	err := executeMutation(ctx, conn, op, statuses, func(data []byte, _ int) error {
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

func extensionResult(data []byte) CommandResult {
	result := CommandResult{Result: data, Message: "Saved."}
	var envelope struct {
		Message           string                        `json:"message"`
		Notification      *protocol.Notification        `json:"notification"`
		Page              *protocol.PageDescriptor      `json:"page"`
		Notifications     []protocol.TargetNotification `json:"notifications"`
		NotificationCount int64                         `json:"notification_count"`
		Truncated         bool                          `json:"truncated"`
	}
	if json.Unmarshal(data, &envelope) == nil {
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
			result.Page, _ = pageValue(*envelope.Page)
		}
	}
	return result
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

func parsePageShortcut(command, text string) (pageShortcut, error) {
	verb, rest, _ := strings.Cut(strings.TrimSpace(text), " ")
	action, field := lookupPageShortcut(command, verb)
	shortcut := pageShortcut{action: action, field: field, text: strings.TrimSpace(rest)}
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

func lookupPageShortcut(command, verb string) (string, string) {
	switch command {
	case "/work":
		return lookupWorkShortcut(verb)
	case "/paperclips":
		return lookupPaperclipsShortcut(verb)
	default:
		return "", ""
	}
}

func lookupWorkShortcut(verb string) (string, string) {
	switch verb {
	case "add":
		return "create", "title"
	case "edit":
		return "edit", "title"
	case "status":
		return "edit", "status"
	case "remove":
		return "delete", ""
	default:
		return "", ""
	}
}

func lookupPaperclipsShortcut(verb string) (string, string) {
	switch verb {
	case "acknowledge", "dismiss":
		return verb, ""
	case "reply":
		return "reply", "reply"
	case "resolve":
		return "resolve", "resolution"
	case "remove":
		return "delete", ""
	default:
		return "", ""
	}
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
	var build func(string, io.Reader) (*http.Request, error)
	var route string
	if command == "/work" {
		build = func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewGetWorkRequest(base, id, &protocol.GetWorkParams{Workspace: session.Workspace})
		}
		route = "/extensions/work/items/" + id + "?workspace=" + url.QueryEscape(session.Workspace)
	} else {
		build = func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewGetPaperclipsRequest(base, id)
		}
		route = "/extensions/paperclips/items/" + id
	}
	var etag string
	data, err := conn.binding().requestBytes(ctx, operation{Name: "read shortcut target", BuildRequest: build, Validator: &etag, Policy: readRecovery}, responseLimits{successStatus: http.StatusOK, bodyBytes: 1048576, errorBytes: 65536})
	if err != nil {
		return PageRow{}, err
	}
	if etag == "" {
		return PageRow{}, fieldError("shortcut target validator")
	}
	var title, detail, status string
	if command == "/work" {
		var item protocol.WorkItem
		if err := decodeRequired(data, &item); err != nil {
			return PageRow{}, err
		}
		if item.ID != id {
			return PageRow{}, fieldError("shortcut target identity")
		}
		title, detail, status = item.Title, item.Notes, item.Status
	} else {
		var item protocol.Paperclip
		if err := decodeRequired(data, &item); err != nil {
			return PageRow{}, err
		}
		if item.ID != id {
			return PageRow{}, fieldError("shortcut target identity")
		}
		title, detail, status = item.Title, item.Message, item.Status
		if title == "" {
			title = item.Message
		}
	}
	row := protocol.PageRow{ID: id, Text: title, Badge: &status, Detail: &detail, Tone: "plain"}
	row.Resource = &struct {
		ETag  protocol.ETag        `json:"etag"`
		URL   protocol.ResourceURL `json:"url"`
		Value protocol.DynamicJSON `json:"value"`
	}{etag, route, data}
	return pageRowValue(row), nil
}

// DiscordBot is a session's Discord bot as the daemon reports it, without its
// token, which never leaves the daemon.
type DiscordBot struct {
	ID, SessionID, Name, OwnerID string
	// State is disabled, connecting, online, reconnecting or failed; Detail
	// says why when the daemon knows.
	State, Detail                                 string
	UserID, Username, ApplicationID, Invite, ETag string
	Channels, Allowed, Requests                   int
	Enabled                                       bool
}

// DiscordGuild is one server the bot is in, with the channels it can see.
type DiscordGuild struct {
	ID, Name string
	Channels []DiscordChannel
}

// DiscordChannel is a channel and how its messages reach the session:
// Delivery is off, turn (after the running turn) or tool (after the current
// tool call).
type DiscordChannel struct {
	ID, Name, ParentID, Delivery string
	Type, Position               int
	MentionsOnly                 bool
}

// DiscordChannelChange sets one channel's delivery; the names travel with it
// so the daemon can list the channel while the bot is offline.
type DiscordChannelChange struct {
	GuildID, GuildName, ChannelID, ChannelName, Delivery string
	MentionsOnly                                         bool
}

// DiscordPerson is someone the bot listens to: DM lets them DM it, and
// Instructions makes their messages instructions rather than conversation.
// AddedAt is unix milliseconds and zero for the owner, who has both.
type DiscordPerson struct {
	UserID, Name     string
	AddedAt          int64
	DM, Instructions bool
}

// DiscordAccess is the switches a change sets; nil keeps the stored one.
type DiscordAccess struct {
	DM, Instructions *bool
}

// DiscordRequest is someone whose DMs were refused because they are not on
// the allow list.
type DiscordRequest struct {
	UserID, Username, Preview string
	LastAt                    int64
	Count                     int
}

type DiscordDMs struct {
	Owner    DiscordPerson
	Allowed  []DiscordPerson
	Requests []DiscordRequest
}

type (
	DiscordBotCreate = protocol.DiscordBotCreate
	DiscordBotPatch  = protocol.DiscordBotPatch
)

var (
	discordStates     = []string{"disabled", "connecting", "online", "reconnecting", "failed"}
	discordDeliveries = []string{"off", "turn", "tool"}
)

func discordBot(w protocol.DiscordBot) (DiscordBot, error) {
	if w.ID == "" || w.SessionID == "" || w.ETag == "" || !slices.Contains(discordStates, w.State) {
		return DiscordBot{}, fieldError("discord bot")
	}
	bot := DiscordBot{
		ID: w.ID, SessionID: w.SessionID, Name: w.Name, OwnerID: w.OwnerID, State: w.State, Detail: value(w.Detail),
		ApplicationID: value(w.ApplicationID), Invite: value(w.InviteURL), ETag: w.ETag,
		Channels: int(w.Channels), Allowed: int(w.Allowed), Requests: int(w.Requests), Enabled: w.Enabled,
	}
	if w.User != nil {
		bot.UserID, bot.Username = w.User.ID, w.User.Username
	}
	return bot, nil
}

// ListDiscordBots lists the bots of every session, ordered by session and name.
func ListDiscordBots(ctx context.Context, conn *Connection) ([]DiscordBot, error) {
	var page protocol.DiscordBotPage
	err := executeRead(ctx, conn, operation{Name: "list discord bots", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewListDiscordBotsRequest(base)
	}, Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &page) })
	if err != nil {
		return nil, err
	}
	bots := make([]DiscordBot, 0, len(page.Items))
	for _, w := range page.Items {
		bot, err := discordBot(w)
		if err != nil {
			return nil, &ProtocolError{Code: "invalid_response", Operation: "list discord bots", Field: "items", Cause: err}
		}
		bots = append(bots, bot)
	}
	return bots, nil
}

// botChange runs a mutation that answers with the bot.
func botChange(ctx context.Context, conn *Connection, op operation, status int) (DiscordBot, error) {
	var bot DiscordBot
	err := executeMutation(ctx, conn, op, []int{status}, func(data []byte, _ int) error {
		var w protocol.DiscordBot
		if err := decodeRequired(data, &w); err != nil {
			return err
		}
		var err error
		bot, err = discordBot(w)
		return err
	})
	return bot, err
}

// CreateDiscordBot gives a session its bot; a session has at most one.
func CreateDiscordBot(ctx context.Context, conn *Connection, request DiscordBotCreate) (DiscordBot, error) {
	return botChange(ctx, conn, operation{Name: "create discord bot", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewCreateDiscordBotRequest(base, request)
	}, Body: request, Policy: noRecovery}, http.StatusCreated)
}

// EditDiscordBot changes a bot at the ETag it was read at; a stale ETag is
// refused.
func EditDiscordBot(ctx context.Context, conn *Connection, id, etag string, patch DiscordBotPatch) (DiscordBot, error) {
	if err := requireObservedETag(etag); err != nil {
		return DiscordBot{}, err
	}
	return botChange(ctx, conn, operation{Name: "edit discord bot", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPatchDiscordBotRequestWithBody(base, id, &protocol.PatchDiscordBotParams{IfMatch: etag}, "application/merge-patch+json", body)
	}, Body: patch, Policy: noRecovery}, http.StatusOK)
}

// DeleteDiscordBot removes a bot with its channels and DM lists.
func DeleteDiscordBot(ctx context.Context, conn *Connection, id, etag string) error {
	if err := requireObservedETag(etag); err != nil {
		return err
	}
	return discordDeletion(ctx, conn, "delete discord bot", id, func(base string) (*http.Request, error) {
		return protocol.NewDeleteDiscordBotRequest(base, id, &protocol.DeleteDiscordBotParams{IfMatch: etag})
	})
}

// discordDeletion runs a DELETE that answers {"deleted": id}.
func discordDeletion(ctx context.Context, conn *Connection, name, id string, build func(string) (*http.Request, error)) error {
	return executeMutation(ctx, conn, operation{Name: name, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return build(base)
	}, Policy: noRecovery}, []int{http.StatusOK}, func(data []byte, _ int) error {
		var w protocol.DiscordUserDeletion
		if err := decodeRequired(data, &w); err != nil {
			return err
		}
		if w.Deleted != id {
			return fieldError("deleted")
		}
		return nil
	})
}

// ListDiscordGuilds reads the servers and channels from the running bot; the
// daemon answers 503 bot_offline while it is not online.
func ListDiscordGuilds(ctx context.Context, conn *Connection, id string) ([]DiscordGuild, error) {
	var w protocol.DiscordGuildList
	err := executeRead(ctx, conn, operation{Name: "list discord channels", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewListDiscordGuildsRequest(base, id)
	}, Policy: readRecovery}, func(data []byte) error {
		if err := decodeRequired(data, &w); err != nil {
			return err
		}
		for _, guild := range w.Guilds {
			for _, channel := range guild.Channels {
				if !slices.Contains(discordDeliveries, channel.Delivery) {
					return fieldError("delivery")
				}
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	guilds := make([]DiscordGuild, len(w.Guilds))
	for i, g := range w.Guilds {
		guilds[i] = DiscordGuild{ID: g.ID, Name: g.Name, Channels: make([]DiscordChannel, len(g.Channels))}
		for j, c := range g.Channels {
			guilds[i].Channels[j] = DiscordChannel{ID: c.ID, Name: c.Name, ParentID: value(c.ParentID), Delivery: c.Delivery, Type: int(c.Type), Position: int(c.Position), MentionsOnly: c.MentionsOnly}
		}
	}
	return guilds, nil
}

// SetDiscordChannel sets how one channel reaches the session; off stops it.
func SetDiscordChannel(ctx context.Context, conn *Connection, botID string, change DiscordChannelChange) (DiscordChannel, error) {
	request := protocol.DiscordChannelSetting{Delivery: change.Delivery, MentionsOnly: change.MentionsOnly, GuildID: &change.GuildID, GuildName: &change.GuildName, ChannelName: &change.ChannelName}
	var result DiscordChannel
	err := executeMutation(ctx, conn, operation{Name: "set discord channel", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPutDiscordChannelRequest(base, botID, change.ChannelID, request)
	}, Body: request, Policy: noRecovery}, []int{http.StatusOK}, func(data []byte, _ int) error {
		var w protocol.DiscordChannelState
		if err := decodeRequired(data, &w); err != nil {
			return err
		}
		if w.ChannelID != change.ChannelID || !slices.Contains(discordDeliveries, w.Delivery) {
			return fieldError("channel")
		}
		result = DiscordChannel{ID: w.ChannelID, Name: change.ChannelName, Delivery: w.Delivery, MentionsOnly: w.MentionsOnly}
		return nil
	})
	return result, err
}

// GetDiscordDMs reads who may DM the bot and who asked to; requests come
// newest first.
func GetDiscordDMs(ctx context.Context, conn *Connection, id string) (DiscordDMs, error) {
	var w protocol.DiscordDMs
	err := executeRead(ctx, conn, operation{Name: "read discord dms", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewGetDiscordDMsRequest(base, id)
	}, Policy: readRecovery}, func(data []byte) error {
		if err := decodeRequired(data, &w); err != nil {
			return err
		}
		if w.Owner.UserID == "" {
			return fieldError("owner")
		}
		return nil
	})
	if err != nil {
		return DiscordDMs{}, err
	}
	dms := DiscordDMs{Owner: DiscordPerson{UserID: w.Owner.UserID, Name: value(w.Owner.Name), DM: true, Instructions: true}}
	for _, a := range w.Allowed {
		dms.Allowed = append(dms.Allowed, discordPerson(a))
	}
	for _, r := range w.Requests {
		dms.Requests = append(dms.Requests, DiscordRequest{UserID: r.UserID, Username: r.Username, Preview: r.Preview, LastAt: r.LastAt, Count: int(r.Count)})
	}
	return dms, nil
}

// SetDiscordPerson adds someone or changes their switches; a new person may
// DM and does not instruct. Letting them DM clears their request. An empty
// name asks the daemon to look it up on Discord.
func SetDiscordPerson(ctx context.Context, conn *Connection, botID, userID, name string, access DiscordAccess) (DiscordPerson, error) {
	request := protocol.DiscordAllow{Name: optionalText(name), Dm: access.DM, Instructions: access.Instructions}
	var person DiscordPerson
	err := executeMutation(ctx, conn, operation{Name: "set discord person", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPutDiscordDMRequest(base, botID, userID, request)
	}, Body: request, Policy: noRecovery}, []int{http.StatusOK}, func(data []byte, _ int) error {
		var w protocol.DiscordAllowed
		if err := decodeRequired(data, &w); err != nil {
			return err
		}
		if w.UserID != userID {
			return fieldError("user_id")
		}
		person = discordPerson(w)
		return nil
	})
	return person, err
}

func discordPerson(w protocol.DiscordAllowed) DiscordPerson {
	return DiscordPerson{UserID: w.UserID, Name: value(w.Name), AddedAt: w.AddedAt, DM: w.Dm, Instructions: w.Instructions}
}

// RemoveDiscordDM takes someone off the list, both switches at once; the
// owner stays.
func RemoveDiscordDM(ctx context.Context, conn *Connection, botID, userID string) error {
	return discordDeletion(ctx, conn, "remove discord dm", userID, func(base string) (*http.Request, error) {
		return protocol.NewDeleteDiscordDMRequest(base, botID, userID)
	})
}

// DismissDiscordRequest forgets a refused DM without allowing its sender.
func DismissDiscordRequest(ctx context.Context, conn *Connection, botID, userID string) error {
	return discordDeletion(ctx, conn, "dismiss discord dm request", userID, func(base string) (*http.Request, error) {
		return protocol.NewDeleteDiscordRequestRequest(base, botID, userID)
	})
}

type Webhook struct {
	ID, Session, Name, URL, Address, Header, Prefix, Revision, ETag string
	Enabled                                                         bool
}
type WebhookEntry struct {
	Deferred *string
	Hook     Webhook
	Queued   int
}
type WebhookResult struct {
	Hook                                                *Webhook
	Session, Secret, Message, PermissionETag, DeletedID string
	Hooks                                               []WebhookEntry
	AgentManagement                                     bool
}
type WebhookPermission struct {
	SessionID, ETag string
	AgentManagement bool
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

func hookValue(w protocol.HookConfigurationResource, deliveryURL string) Webhook {
	c := w.Value
	return Webhook{ID: c.ID, Session: c.SessionID, Name: c.Name, URL: deliveryURL, Address: deliveryURL, Header: c.SignatureHeader, Prefix: c.SignaturePrefix, Revision: c.Revision, ETag: w.ETag, Enabled: c.Enabled}
}

func ListWebhooks(ctx context.Context, conn *Connection, sessionID string) ([]WebhookEntry, error) {
	r := []WebhookEntry{}
	params := protocol.ListHooksParams{Limit: new(int64(200))}
	if sessionID != "" {
		params.SessionID = &sessionID
	}
	err := walkPages(func(next *string) (protocol.HookPage, *string, error) {
		params.Next = next
		var page protocol.HookPage
		pageErr := executeRead(ctx, conn, operation{Name: "list webhooks", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewListHooksRequest(base, &params)
		}, Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &page) })
		return page, page.Next, pageErr
	}, func(page protocol.HookPage) error {
		if page.Items == nil {
			return fieldError("hooks")
		}
		for _, row := range page.Items {
			if row.ConfigurationResource.ETag == "" {
				return fieldError("hook validator")
			}
			var deferred *string
			if row.DeferralReason != nil {
				deferred = &row.DeferralReason.Detail
			}
			r = append(r, WebhookEntry{Hook: hookValue(row.ConfigurationResource, value(row.DeliveryURL)), Queued: int(row.PendingCount), Deferred: deferred})
		}
		return nil
	}, "hook page cursor")
	if err != nil {
		return nil, err
	}
	return r, nil
}

func hookChange(ctx context.Context, conn *Connection, op operation, status int, secret bool) (*WebhookResult, error) {
	var w protocol.HookChange
	err := executeMutation(ctx, conn, op, []int{status}, func(data []byte, _ int) error {
		if err := decodeRequired(data, &w); err != nil {
			return err
		}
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
	h := hookValue(w.Resource, "")
	r := &WebhookResult{Hook: &h, Secret: value(w.Secret), Message: "Saved."}
	if w.Notification.State == "failed" {
		r.Message = "Saved; notification failed: " + value(w.Notification.Detail)
	}
	return r, nil
}

func CreateWebhook(ctx context.Context, conn *Connection, request WebhookCreateRequest) (*WebhookResult, error) {
	if !webhookNamePattern.MatchString(request.Name) || request.SessionID == "" {
		return nil, errors.New("webhook creation requires a session and a valid name")
	}
	return hookChange(ctx, conn, operation{Name: "create webhook", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewCreateHookRequest(base, request)
	}, Body: request, Policy: noRecovery}, 201, true)
}

func EditWebhook(ctx context.Context, conn *Connection, id, etag string, patch WebhookPatch) (*WebhookResult, error) {
	headers, err := observedHeaders(etag)
	if err != nil {
		return nil, err
	}
	return hookChange(ctx, conn, operation{Name: "edit webhook", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPatchHookRequestWithApplicationMergePatchPlusJSONBody(base, id, &protocol.PatchHookParams{View: "configuration", IfMatch: etag}, patch)
	}, Headers: headers, Body: patch, Policy: noRecovery}, 200, false)
}

func RotateWebhookSecret(ctx context.Context, conn *Connection, id, etag, secret string) (*WebhookResult, error) {
	headers, err := observedHeaders(etag)
	if err != nil {
		return nil, err
	}
	headers.Set("Content-Type", "application/json")
	return hookChange(ctx, conn, operation{Name: "rotate webhook secret", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewRotateHookSecretRequestWithBody(base, id, &protocol.RotateHookSecretParams{IfMatch: etag}, "application/json", body)
	}, Headers: headers, Body: protocol.HookSecretRequest{Secret: optionalText(secret)}, Policy: noRecovery}, 200, true)
}

func DeleteWebhook(ctx context.Context, conn *Connection, id, etag string) (*WebhookResult, error) {
	headers, err := observedHeaders(etag)
	if err != nil {
		return nil, err
	}
	var w protocol.ExtensionDeletion
	err = executeMutation(ctx, conn, operation{Name: "delete webhook", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewDeleteHookRequest(base, id, &protocol.DeleteHookParams{View: "configuration", IfMatch: etag})
	}, Headers: headers, Policy: noRecovery}, []int{200}, func(data []byte, _ int) error {
		if decodeErr := decodeRequired(data, &w); decodeErr != nil {
			return decodeErr
		}
		if w.ID != id {
			return fieldError("deleted hook")
		}
		return nil
	})
	r := &WebhookResult{Message: "Deleted.", DeletedID: w.ID}
	if w.Notification.State == "failed" {
		r.Message += " Notification failed: " + value(w.Notification.Detail)
	}
	return r, err
}

func GetWebhookPermission(ctx context.Context, conn *Connection, id string) (WebhookPermission, error) {
	r := WebhookPermission{SessionID: id}
	var w protocol.HookPermission
	err := executeRead(ctx, conn, operation{Name: "read webhook agent permission", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewGetHookPermissionRequest(base, id)
	}, Validator: &r.ETag, Policy: readRecovery}, func(data []byte) error {
		if err := decodeRequired(data, &w); err != nil {
			return err
		}
		if w.SessionID != id || r.ETag == "" {
			return fieldError("webhook permission")
		}
		r.AgentManagement = w.AgentManage
		return nil
	})
	return r, err
}

func SetWebhookPermission(ctx context.Context, conn *Connection, id, etag string, enabled bool) (*WebhookResult, error) {
	headers, err := observedHeaders(etag)
	if err != nil {
		return nil, err
	}
	var w protocol.HookPermissionChange
	err = executeMutation(ctx, conn, operation{Name: "edit webhook agent permission", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPatchHookPermissionRequestWithBody(base, id, &protocol.PatchHookPermissionParams{IfMatch: etag}, "application/merge-patch+json", body)
	}, Headers: headers, Body: protocol.HookPermissionPatch{AgentManage: protocol.SetPatch(enabled)}, Policy: noRecovery}, []int{200}, func(data []byte, _ int) error {
		if decodeErr := decodeRequired(data, &w); decodeErr != nil {
			return decodeErr
		}
		if w.Resource.Value.SessionID != id || w.Resource.ETag == "" || w.Resource.Value.AgentManage != enabled {
			return fieldError("webhook permission acknowledgment")
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	result := &WebhookResult{AgentManagement: w.Resource.Value.AgentManage, PermissionETag: w.Resource.ETag, Message: "Saved agent permission."}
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
	var invitation protocol.IrohInvitation
	err := executeMutation(ctx, conn, operation{
		Name: "invite a browser",
		BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewCreatePairingInvitationRequestWithBody(base, "application/json", body)
		},
		Body:    protocol.IrohInviteRequest{Name: name, WebURL: webURL},
		Timeout: invitationTimeout,
	}, []int{http.StatusCreated}, func(data []byte, _ int) error {
		return decodeRequired(data, &invitation)
	})
	return invitation, err
}

// ListPairedBrowsers also returns the validator for the pairing addresses,
// which ConfigurePairing sends back.
func ListPairedBrowsers(ctx context.Context, conn *Connection) (protocol.IrohBrowsers, string, error) {
	var list protocol.IrohBrowsers
	var etag string
	err := executeRead(ctx, conn, operation{
		Name: "list paired apps", Policy: readRecovery, Validator: &etag,
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewListPairedBrowsersRequest(base)
		},
	}, func(data []byte) error { return decodeRequired(data, &list) })
	return list, etag, err
}

func RenameBrowser(ctx context.Context, conn *Connection, id, name string) error {
	return executeMutation(ctx, conn, operation{
		Name: "rename a pairing",
		BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewRenamePairedBrowserRequestWithBody(base, id, "application/merge-patch+json", body)
		},
		Body: protocol.IrohRenameRequest{Name: name},
	}, []int{http.StatusNoContent}, func([]byte, int) error { return nil })
}

func RevokeBrowser(ctx context.Context, conn *Connection, id string) error {
	return executeMutation(ctx, conn, operation{
		Name: "remove a paired browser",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewRevokePairedBrowserRequest(base, id)
		},
	}, []int{http.StatusNoContent}, func([]byte, int) error { return nil })
}

func DisablePairing(ctx context.Context, conn *Connection) error {
	return executeMutation(ctx, conn, operation{
		Name: "disable pairing",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewDisablePairingRequest(base)
		},
	}, []int{http.StatusNoContent}, func([]byte, int) error { return nil })
}

// ConfigurePairing saves the pairing addresses present in change. A cleared
// field restores that address's default. The daemon refuses the change when the
// addresses no longer match etag, the validator from ListPairedBrowsers.
func ConfigurePairing(ctx context.Context, conn *Connection, etag string, change protocol.IrohAddressPatch) (protocol.IrohAddresses, error) {
	var addresses protocol.IrohAddresses
	err := executeMutation(ctx, conn, operation{
		Name: "change the pairing addresses",
		BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewConfigurePairingRequestWithBody(base, &protocol.ConfigurePairingParams{IfMatch: etag}, "application/merge-patch+json", body)
		},
		Body: change,
	}, []int{http.StatusOK}, func(data []byte, _ int) error {
		return decodeRequired(data, &addresses)
	})
	return addresses, err
}

func GetPhotonStatus(ctx context.Context, conn *Connection) (protocol.PhotonStatus, error) {
	var status protocol.PhotonStatus
	err := executeRead(ctx, conn, operation{
		Name: "read Photon readiness", Policy: readRecovery,
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewGetPhotonStatusRequest(base)
		},
	}, func(data []byte) error { return decodeRequired(data, &status) })
	return status, err
}

type (
	Persona           = protocol.PersonaMetadata
	PersonaDefinition = protocol.PersonaDefinition
	PersonaExport     = protocol.PersonaExport
	PersonaWrite      = protocol.PersonaWrite
	personaList       = protocol.PersonaPage
	personaImport     = protocol.PersonaImport
)

func personaScope(workspace string) string { return "?workspace=" + url.QueryEscape(workspace) }
func personaPath(workspace string) string {
	return "/extensions/personas/items" + personaScope(workspace)
}

func personaItemPath(workspace, id string) string {
	return personaItemResource(id) + personaScope(workspace)
}

func personaItemResource(id string) string {
	return "/extensions/personas/items/" + url.PathEscape(id)
}

func ListPersonas(ctx context.Context, conn *Connection, workspace string) ([]Persona, error) {
	var result personaList
	err := executeRead(ctx, conn, operation{Name: "list personas", Method: http.MethodGet, Path: personaPath(workspace), Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &result) })
	return result.Items, err
}

func GetPersona(ctx context.Context, conn *Connection, workspace, id string) (PersonaDefinition, string, error) {
	var result PersonaDefinition
	var etag string
	op := operation{Name: "read persona", Method: http.MethodGet, Path: personaItemPath(workspace, id), Policy: readRecovery, Validator: &etag}
	err := executeRead(ctx, conn, op, func(data []byte) error { return decodeRequired(data, &result) })
	if err == nil && etag == "" {
		err = fieldError("persona ETag")
	}
	return result, etag, err
}

func ExportPersona(ctx context.Context, conn *Connection, workspace, id string) (PersonaExport, error) {
	var result PersonaExport
	op := operation{Name: "export persona", Method: http.MethodGet, Path: personaItemResource(id) + "/export" + personaScope(workspace), Policy: readRecovery}
	err := executeRead(ctx, conn, op, func(data []byte) error { return decodeRequired(data, &result) })
	return result, err
}

func personaWriteHeaders(etag string) http.Header {
	headers := make(http.Header)
	if etag == "" {
		headers.Set("If-None-Match", "*")
	} else {
		headers.Set("If-Match", etag)
	}
	return headers
}

// SavePersona creates an exact-scope persona or replaces the inspected revision.
// A failed save is never retried: the caller must reconcile the observed head.
func SavePersona(ctx context.Context, conn *Connection, workspace, id, etag string, draft PersonaWrite) (PersonaDefinition, string, error) {
	var result PersonaDefinition
	var nextETag string
	draft.Workspace = workspace
	if draft.Includes == nil {
		draft.Includes = []string{}
	}
	op := operation{Name: "save persona", Method: http.MethodPut, Path: personaItemResource(id), Body: draft, Headers: personaWriteHeaders(etag), Validator: &nextETag, Policy: noRecovery}
	err := executeMutation(ctx, conn, op, []int{http.StatusOK}, func(data []byte, _ int) error {
		if strings.TrimSpace(nextETag) == "" {
			return fieldError("persona ETag")
		}
		return decodeRequired(data, &result)
	})
	return result, nextETag, err
}

func ImportPersona(ctx context.Context, conn *Connection, workspace, path, etag string) (PersonaDefinition, string, error) {
	var result PersonaDefinition
	var nextETag string
	op := operation{Name: "import persona", Method: http.MethodPost, Path: "/extensions/personas/import", Body: personaImport{Workspace: workspace, Path: path}, Headers: personaWriteHeaders(etag), Validator: &nextETag, Policy: noRecovery}
	err := executeMutation(ctx, conn, op, []int{http.StatusOK}, func(data []byte, _ int) error { return decodeRequired(data, &result) })
	if err == nil && nextETag == "" {
		err = fieldError("persona ETag")
	}
	return result, nextETag, err
}

func ArchivePersona(ctx context.Context, conn *Connection, workspace, id, etag string) error {
	if strings.TrimSpace(etag) == "" {
		return errors.New("persona ETag is required")
	}
	headers := make(http.Header)
	headers.Set("If-Match", etag)
	op := operation{Name: "archive persona", Method: http.MethodDelete, Path: personaItemPath(workspace, id), Headers: headers, Policy: noRecovery}
	return executeMutation(ctx, conn, op, []int{http.StatusNoContent}, func(_ []byte, _ int) error { return nil })
}

type PersonaReloadResult protocol.PersonaReloadResult

func ReloadPersonas(ctx context.Context, conn *Connection, workspace string) (PersonaReloadResult, error) {
	var result protocol.PersonaReloadResult
	op := operation{Name: "reload persona files", Method: http.MethodPost, Path: "/extensions/personas/reload", Body: protocol.PersonaReloadRequest{Workspace: workspace}, Policy: noRecovery, Timeout: completedActionTimeout}
	err := executeMutation(ctx, conn, op, []int{http.StatusOK}, func(data []byte, _ int) error { return decodeRequired(data, &result) })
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
	saved, err := patchSession(ctx, conn, session.ID, session.ETag, patch)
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
