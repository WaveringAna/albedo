package acp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"path/filepath"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	sdk "github.com/coder/acp-go-sdk"
)

const (
	compactCommand = "compact"
	compactPrompt  = "/" + compactCommand
)

func fullSessionID(id string) bool {
	if len(id) != 36 {
		return false
	}
	for i, c := range id {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if c != '-' {
				return false
			}
		} else if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}

func isCompactPrompt(blocks []json.RawMessage) bool {
	text, ok := soleText(blocks)
	return ok && text == compactPrompt
}

// soleText is the text of blocks when they are one text block.
func soleText(blocks []json.RawMessage) (string, bool) {
	if len(blocks) != 1 {
		return "", false
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(blocks[0], &fields) != nil {
		return "", false
	}
	var kind, text string
	if json.Unmarshal(fields["type"], &kind) != nil || kind != blockText {
		return "", false
	}
	if json.Unmarshal(fields["text"], &text) != nil {
		return "", false
	}
	return text, true
}

const (
	blockText         = "text"
	blockResourceLink = "resource_link"
	blockImage        = "image"
	blockResource     = "resource"
)

type blockSpec struct {
	required []string
	text     []string
	object   []string
	local    bool
	sized    bool
}

var promptBlocks = map[string]blockSpec{
	blockImage: {
		required: []string{"mimeType", "data"},
		text:     []string{"uri"},
		object:   []string{"_meta", "annotations"},
	},
	blockResource: {
		object: []string{"_meta", "annotations"},
	},
	blockText: {
		required: []string{"text"},
		object:   []string{"_meta", "annotations"},
	},
	blockResourceLink: {
		required: []string{"uri", "name"},
		text:     []string{"mimeType", "description", "title"},
		object:   []string{"_meta", "annotations"},
		local:    true,
		sized:    true,
	},
}

var daemonNames = map[string]string{"_meta": "meta", "mimeType": "mime_type"}

func translatePrompt(raw []json.RawMessage) ([]json.RawMessage, error) {
	if raw == nil {
		return nil, errors.New("prompt must be an array")
	}
	blocks := make([]json.RawMessage, 0, len(raw))
	for _, block := range raw {
		fields, err := decodeBlock(block)
		if err != nil {
			return nil, err
		}
		encoded, err := json.Marshal(fields)
		if err != nil {
			return nil, err
		}
		blocks = append(blocks, encoded)
	}
	return blocks, nil
}

func decodeBlock(block json.RawMessage) (map[string]json.RawMessage, error) {
	var fields map[string]json.RawMessage
	if json.Unmarshal(block, &fields) != nil || fields == nil {
		return nil, errors.New("invalid content block")
	}
	var kind string
	_ = json.Unmarshal(fields["type"], &kind)
	spec, accepted := promptBlocks[kind]
	if !accepted {
		return nil, errors.New("unsupported prompt block")
	}
	if err := validateBlockFields(fields, spec); err != nil {
		return nil, err
	}
	if err := validateBlockExtras(kind, fields, spec); err != nil {
		return nil, err
	}
	renameDaemonFields(fields)
	return fields, nil
}

func validateBlockFields(fields map[string]json.RawMessage, spec blockSpec) error {
	for _, key := range spec.required {
		if err := requireString(fields, key); err != nil {
			return err
		}
	}
	for _, key := range spec.text {
		if err := optionalString(fields, key); err != nil {
			return err
		}
	}
	for _, key := range spec.object {
		if err := optionalObject(fields, key); err != nil {
			return err
		}
	}
	return nil
}

func validateBlockExtras(kind string, fields map[string]json.RawMessage, spec blockSpec) error {
	if spec.sized {
		if err := validateResourceSize(fields); err != nil {
			return err
		}
	}
	if spec.local {
		var uri string
		_ = json.Unmarshal(fields["uri"], &uri)
		if _, _, err := resourcePath(uri); err != nil {
			return err
		}
	}
	if kind == blockResource {
		resource, err := translateResource(fields["resource"])
		if err != nil {
			return err
		}
		fields["resource"] = resource
	}
	return nil
}

func validateResourceSize(fields map[string]json.RawMessage) error {
	value, exists := fields["size"]
	if !exists || string(value) == "null" {
		return nil
	}
	var size int64
	if json.Unmarshal(value, &size) != nil || size < 0 {
		return errors.New("invalid resource size")
	}
	return nil
}

func translateResource(raw json.RawMessage) (json.RawMessage, error) {
	var fields map[string]json.RawMessage
	if json.Unmarshal(raw, &fields) != nil || fields == nil {
		return nil, errors.New("resource must be an object")
	}
	if err := requireString(fields, "uri"); err != nil {
		return nil, err
	}
	_, hasText := fields["text"]
	_, hasBlob := fields["blob"]
	if hasText == hasBlob {
		return nil, errors.New("resource requires exactly one of text or blob")
	}
	payload := "text"
	if hasBlob {
		payload = "blob"
	}
	if err := requireString(fields, payload); err != nil {
		return nil, err
	}
	if err := optionalString(fields, "mimeType"); err != nil {
		return nil, err
	}
	if err := optionalObject(fields, "_meta"); err != nil {
		return nil, err
	}
	renameDaemonFields(fields)
	return json.Marshal(fields)
}

func renameDaemonFields(fields map[string]json.RawMessage) {
	for from, to := range daemonNames {
		if value, exists := fields[from]; exists {
			fields[to] = value
			delete(fields, from)
		}
	}
}

func requireString(fields map[string]json.RawMessage, key string) error {
	var value string
	if json.Unmarshal(fields[key], &value) != nil || string(fields[key]) == "null" {
		return errors.New("missing block " + key)
	}
	return nil
}

func optionalString(fields map[string]json.RawMessage, key string) error {
	value, exists := fields[key]
	if !exists || string(value) == "null" {
		return nil
	}
	var text string
	if json.Unmarshal(value, &text) != nil {
		return errors.New("invalid block " + key)
	}
	return nil
}

func optionalObject(fields map[string]json.RawMessage, key string) error {
	value, exists := fields[key]
	if !exists || string(value) == "null" {
		return nil
	}
	var object map[string]json.RawMessage
	if json.Unmarshal(value, &object) != nil || object == nil {
		return errors.New("invalid block " + key)
	}
	return nil
}

func resourcePath(uri string) (string, bool, error) {
	parsed, err := url.Parse(uri)
	if err != nil || parsed.Scheme == "" || strings.ContainsRune(uri, 0) {
		return "", false, errors.New("invalid resource URI")
	}
	if !strings.EqualFold(parsed.Scheme, "file") {
		return "", false, nil
	}
	if parsed.Opaque != "" || parsed.User != nil || (parsed.Host != "" && parsed.Host != "localhost") || parsed.RawQuery != "" || parsed.ForceQuery || strings.Contains(uri, "#") || strings.Contains(uri, "?") || !filepath.IsAbs(parsed.Path) || strings.ContainsRune(parsed.Path, 0) {
		return "", false, errors.New("file URI must identify an absolute local path")
	}
	return parsed.Path, true, nil
}

const (
	toolDisplayLimit     = 256 * 1024
	toolTruncationMarker = "[albedo: tool output truncated to fit 256 KiB]"
)

func toolDisplay(event daemon.StreamEvent) toolCall {
	title := event.ToolTitle
	if title == "" {
		title = event.ToolName
	}
	update := toolCall{
		Kind:      updateToolStatus,
		ID:        event.ProgressCallID,
		Title:     title,
		Name:      event.ToolName,
		ToolKind:  sdk.ToolKindOther,
		Status:    sdk.ToolCallStatus(event.ToolStatus),
		RawInput:  event.ToolArgs,
		RawOutput: map[string]string{"result": event.ToolResult},
		Content:   []any{wrappedText(event.ToolResult)},
		Locations: []sdk.ToolCallLocation{},
	}
	applyToolTrace(&update, event.ToolTrace)
	if encoded, err := json.Marshal(update); err == nil && len(encoded) <= toolDisplayLimit {
		return update
	}
	return shortened(update)
}

func applyToolTrace(update *toolCall, trace *daemon.ToolTrace) {
	if trace == nil {
		return
	}
	seen := map[string]bool{}
	evidence := map[string]bool{}
	for _, activity := range trace.Activities {
		evidence[activity.Kind] = true
		if activity.Kind == "read" {
			addUniqueLocation(update, seen, activity.Target)
		}
	}
	for _, change := range trace.Changes {
		evidence["edit"] = true
		addUniqueLocation(update, seen, change.Path)
		update.Content = append(update.Content, fileChangeContent(change))
	}
	if kind, ok := singleEvidenceKind(evidence); ok {
		update.ToolKind = kind
	}
}

func addUniqueLocation(update *toolCall, seen map[string]bool, path string) {
	if path == "" || seen[path] {
		return
	}
	update.Locations = append(update.Locations, sdk.ToolCallLocation{Path: path})
	seen[path] = true
}

func fileChangeContent(change daemon.FileChange) any {
	if change.Kind == "diff" && change.NewText != nil {
		return diffBlock{Type: "diff", Path: change.Path, OldText: change.OldText, NewText: *change.NewText}
	}
	reason := change.Reason
	if reason == "" {
		reason = "file snapshots unavailable"
	}
	text := change.Path + ": " + reason
	if change.Diff != "" {
		text += "\nUnified diff:\n" + change.Diff
	}
	return wrappedText(text)
}

func singleEvidenceKind(evidence map[string]bool) (sdk.ToolKind, bool) {
	if len(evidence) != 1 {
		return "", false
	}
	for kind := range evidence {
		mapped, ok := evidenceKinds[kind]
		return mapped, ok
	}
	return "", false
}

func shortened(update toolCall) toolCall {
	if input, err := json.Marshal(update.RawInput); err != nil || len(input) > toolDisplayLimit/4 {
		update.RawInput = nil
	}
	if encoded, err := json.Marshal(update.Locations); err != nil || len(encoded) > toolDisplayLimit/4 {
		update.Locations = nil
	}
	update.Title = boundedText(update.Title, 4096)
	for text := lastResult(update); ; text = boundedText(text, len(text)/2) {
		update.Content = []any{wrappedText(text + "\n" + toolTruncationMarker)}
		update.RawOutput = map[string]string{"result": text}
		if encoded, err := json.Marshal(update); err == nil && len(encoded) <= toolDisplayLimit {
			return update
		}
	}
}

func lastResult(update toolCall) string {
	return update.RawOutput["result"]
}

func boundedText(text string, limit int) string {
	if len(text) <= limit {
		return text
	}
	text = text[:limit]
	for !utf8.ValidString(text) {
		text = strings.TrimSuffix(text, text[len(text)-1:])
	}
	return text
}

const (
	mcpSignInCommand  = "mcp-sign-in"
	mcpSignInPrompt   = "/" + mcpSignInCommand
	mcpSignOutCommand = "mcp-sign-out"
	mcpSignOutPrompt  = "/" + mcpSignOutCommand
	signInTimeout     = 30 * time.Second
)

// localCommand reports whether blocks are one text block running prompt, and
// the argument after it: what follows any whitespace after the command.
func localCommand(blocks []json.RawMessage, prompt string) (string, bool) {
	text, ok := soleText(blocks)
	if !ok {
		return "", false
	}
	rest, found := strings.CutPrefix(text, prompt)
	if !found || (rest != "" && strings.TrimLeftFunc(rest, unicode.IsSpace) == rest) {
		return "", false
	}
	return strings.TrimSpace(rest), true
}

// startAccount answers /mcp-sign-in or /mcp-sign-out without a turn, as
// agent text. Nothing it sends holds a token or secret. It requires s.mu.
func (s *session) startAccount(a *activity) {
	ctx, cancel := context.WithTimeout(s.ctx, signInTimeout)
	a.stop = cancel
	answer, prefix := s.signInAnswer, "acp-mcp-sign-in-"
	if a.kind == signOutActivity {
		answer, prefix = s.signOutAnswer, "acp-mcp-sign-out-"
	}
	go func() {
		defer cancel()
		text := answer(ctx, a.server)
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.ctx.Err() != nil {
			return
		}
		s.runEffects(s.completeAccount(a, chunkOf(updateAgentChunk, requestMessageID(prefix, s.id, a.request.ID), text)))
	}()
}

// signInAnswer starts the sign-in of the editor's HTTP server called name, or
// with no name the only one that needs one, by the session and the server's
// name, so the adapter never sends its URL. It answers with the authorization
// URL, or on failure a sentence of its own: an error's text may carry a URL.
func (s *session) signInAnswer(ctx context.Context, name string) string {
	info, err := s.client.GetSession(ctx)
	if err != nil {
		return "albedo could not read this session's MCP servers; try again."
	}
	server, answer := signInTarget(info.EditorMCPServers(), name)
	if server == nil {
		return answer
	}
	started, err := s.client.StartEditorServerSignIn(ctx, server.Name)
	if err != nil {
		return refusedAccount(server.Name, "start the sign-in for", err)
	}
	if started.Failure != "" {
		return fmt.Sprintf("The sign-in to MCP server %q at %s could not start: %s", server.Name, origin(*server), started.Failure)
	}
	return signInLink(*server, started.URL)
}

// signOutAnswer drops the sign-in the editor's server called name uses and
// says which workspace lost it.
func (s *session) signOutAnswer(ctx context.Context, name string) string {
	if name == "" {
		return "Name the MCP server to sign out of: " + mcpSignOutPrompt + " <server>."
	}
	info, err := s.client.GetSession(ctx)
	if err != nil {
		return "albedo could not read this session's MCP servers; try again."
	}
	server, answer := signInTarget(info.EditorMCPServers(), name)
	if server == nil {
		return answer
	}
	if err := s.client.SignOutEditorServer(ctx, server.Name); err != nil {
		return refusedAccount(server.Name, "sign out of", err)
	}
	return fmt.Sprintf("Signed out of MCP server %q at %s for workspace %s. Its sessions there need a sign-in again; run %s %s to sign in.", server.Name, origin(*server), server.Auth.Workspace, mcpSignInPrompt, server.Name)
}

// refusedAccount is the sentence for a failed sign-in or sign-out of server:
// one per refusal code, never the error's text.
func refusedAccount(server, action string, err error) string {
	code := ""
	if api, refused := errors.AsType[*daemon.APIError](err); refused {
		code = api.Code
	}
	switch code {
	case "editor_mcp_server_unknown":
		return fmt.Sprintf("MCP server %q is not one this editor supplied.", server)
	case "editor_mcp_server_no_sign_in":
		return fmt.Sprintf("MCP server %q does not sign in through albedo.", server)
	case "overlay_reattach_required":
		return "albedo lost this session's MCP servers in a restart; reopen the session from the editor, then try again."
	case "session_not_found", "not_acp_session":
		return "albedo does not know this session as one the editor attached; reopen it from the editor."
	}
	return fmt.Sprintf("albedo could not %s MCP server %q; try again.", action, server)
}

// signInTarget is the server /mcp-sign-in signs in to: the HTTP server
// `name` names, or with no name the only one that needs a sign-in. Without
// one, it is nil and the answer says why.
func signInTarget(servers []protocol.ACPMCPServerState, name string) (*protocol.ACPMCPServerState, string) {
	if name != "" {
		for i := range servers {
			server := &servers[i]
			switch {
			case server.Name != name:
			case server.Auth == nil || server.Auth.State == "unavailable":
				return nil, fmt.Sprintf("MCP server %q does not sign in through albedo: %s.", name, signsInElsewhere(*server))
			default:
				return server, ""
			}
		}
		return nil, fmt.Sprintf("No MCP server from the editor is named %q in this session.", name)
	}
	var needing []*protocol.ACPMCPServerState
	for i := range servers {
		if auth := servers[i].Auth; auth != nil && auth.State == "needs_sign_in" {
			needing = append(needing, &servers[i])
		}
	}
	switch len(needing) {
	case 0:
		return nil, "No MCP server from the editor needs a sign-in."
	case 1:
		return needing[0], ""
	}
	names := make([]string, 0, len(needing))
	for _, server := range needing {
		names = append(names, fmt.Sprintf("%s (%s)", server.Name, origin(*server)))
	}
	return nil, "These MCP servers from the editor need a sign-in: " + strings.Join(names, ", ") + ". Run /" + mcpSignInCommand + " <server> for one."
}

func signsInElsewhere(server protocol.ACPMCPServerState) string {
	switch {
	case server.Kind == "stdio":
		return "it runs over stdio"
	case server.Auth != nil && server.Auth.Reason != nil:
		return *server.Auth.Reason
	case server.Auth != nil:
		return "albedo does not sign in to it here"
	}
	return "the editor gives its credentials"
}

// signInLink is the answer with the authorization URL, the server's origin,
// the workspace the sign-in is for and, once known, the issuer it signs in at.
func signInLink(server protocol.ACPMCPServerState, url string) string {
	at := ""
	if server.Auth.Issuer != nil {
		at = ", which signs in at " + *server.Auth.Issuer
	}
	return fmt.Sprintf("Open this link to sign in to MCP server %q at %s%s, for workspace %s:\n\n%s\n\nIts tools join the session after your next turn.", server.Name, origin(server), at, server.Auth.Workspace, url)
}

func origin(server protocol.ACPMCPServerState) string {
	if server.Origin == nil {
		return "an unknown origin"
	}
	return *server.Origin
}
