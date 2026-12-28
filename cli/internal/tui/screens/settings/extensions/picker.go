// Package extensions manages extension activation, capabilities, and MCP servers.
package extensions

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"strings"

	"albedo/cli/internal/tui/screens/settings"
	"albedo/cli/internal/tui/screens/settings/integrations/discord"
	"albedo/cli/internal/tui/screens/settings/integrations/webhooks"

	"albedo/cli/internal/tui/screens/settings/accounts"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
)

type ExtensionItem = daemon.ExtensionSummary

func extensionTitle(ext ExtensionItem) string {
	if ext.Title != "" && ext.Title != ext.Name {
		return ext.Title
	}
	return accounts.ProviderName(ext.Name, "")
}

type (
	ExtensionPickerDoneMsg    struct{}
	ExtensionPickerChangedMsg struct{}
)

type PickerLoadedMsg struct {
	Err        error
	Extensions []ExtensionItem
	Gen        int
}

type extensionToggledMsg struct {
	Err        error
	Notice     string
	Extensions []ExtensionItem
	Gen        int
	Warns      bool
}

// The scopes a change can be made in, and the confirmation each asks.
const (
	scopeGlobal  = "global"
	scopeSession = "session"
	scopeInherit = "inherit"
)

// Picker lists the extensions with the global default and
// this session's own choice side by side. Enter changes the global default;
// shift+enter changes this session only.
type Picker struct {
	widgets.ListView
	screenstate.PageStatus

	settings   *settings.Index
	Conn       *daemon.Connection
	SessionID  string
	Extensions []ExtensionItem
	confirm    chrome.Confirm
	// noticeWarns says the notice is a warning rather than a save that went through.
	noticeWarns                 bool
	providersOpen, builtinsOpen bool
}

func NewPicker(conn *daemon.Connection, sessionID string) Picker {
	return Picker{
		Conn:       conn,
		SessionID:  sessionID,
		PageStatus: screenstate.NewPageStatus(true),
		ListView:   widgets.NewListView("find an extension"),
	}
}

func NewPickerForSettings(conn *daemon.Connection, sessionID string, index *settings.Index) Picker {
	m := NewPicker(conn, sessionID)
	m.settings = index
	return m
}

func (m *Picker) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
}

// Confirming reports a question waiting for enter or esc.
func (m *Picker) Confirming() bool { return m.confirm.Asking() }

func (m *Picker) Init() tea.Cmd {
	return m.loadExtensionsCmd(m.Generation)
}

func (m *Picker) loadExtensionsCmd(gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return PickerLoadedMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}
		items, err := daemon.ListExtensions(context.Background(), conn, sessionID)
		return PickerLoadedMsg{Extensions: items, Err: err, Gen: gen}
	}
}

// changeExtensionCmd sends one change: scope "global" or "session" with a
// value, or "inherit" to drop this session's choice.
func (m *Picker) changeExtensionCmd(name, scope string, enabled bool, gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	etag := m.extensionETag(name, scope)
	return func() tea.Msg {
		if conn == nil {
			return extensionToggledMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}
		body := daemon.CapabilitySelectionRequest{Name: name, Scope: scope, ETag: etag}
		if scope != "inherit" {
			body.Enabled = &enabled
		}
		updated, err := daemon.SelectExtension(context.Background(), conn, sessionID, body)
		if err != nil {
			return extensionToggledMsg{Err: err, Gen: gen}
		}
		notice, warns := "Saved the global default. Reload sessions to apply it.", false
		if scope != "global" {
			notice, warns = reloadSessionExtensionNotice(context.Background(), conn, sessionID)
		}
		return extensionToggledMsg{Extensions: updated, Notice: notice, Warns: warns, Gen: gen}
	}
}

func (m *Picker) extensionETag(name, scope string) string {
	for _, item := range m.Extensions {
		if item.Name != name {
			continue
		}
		if scope == "global" {
			return item.GlobalETag
		}
		return item.SessionETag
	}
	return ""
}

func reloadSessionExtensionNotice(ctx context.Context, conn *daemon.Connection, sessionID string) (string, bool) {
	reloaded, reloadErr := daemon.ReloadSession(ctx, conn, sessionID, daemon.ReloadRequest{Target: new("session")})
	switch {
	case reloadErr != nil:
		if _, uncertain := errors.AsType[*daemon.UncertainOutcomeError](reloadErr); uncertain {
			return "Selection saved; reload not confirmed: " + reloadErr.Error(), true
		}
		return "Selection saved; reload failed: " + reloadErr.Error(), true
	case reloaded.Session == nil:
		return "Selection saved; reload not confirmed.", true
	case reloaded.Session.State != "applied":
		return "Selection saved; session reload " + reloaded.Session.State + ". " + reloaded.Message(), true
	default:
		return reloaded.Message(), false
	}
}

func extensionCapabilities(ext ExtensionItem) []string {
	var caps []string
	if ext.Context {
		caps = append(caps, "context")
	}
	if len(ext.Tools) > 0 {
		caps = append(caps, fmt.Sprintf("tools (%s)", strings.Join(ext.Tools, ", ")))
	}
	if len(ext.PythonModules) > 0 {
		caps = append(caps, fmt.Sprintf("python modules (%s)", strings.Join(ext.PythonModules, ", ")))
	}
	return caps
}

// current is the extension under the cursor.
func (m *Picker) current() (ExtensionItem, bool) {
	row, ok := m.HighlightedListRow()
	if !ok {
		return ExtensionItem{}, false
	}
	i := slices.IndexFunc(m.Extensions, func(e ExtensionItem) bool { return e.Name == row.Key })
	if i < 0 {
		return ExtensionItem{}, false
	}
	return m.Extensions[i], true
}

func (m *Picker) setExtensions(items []ExtensionItem) {
	m.Extensions = items
	m.rebuildShelves()
}

// askToggle asks before changing an extension in scope, or before dropping
// this session's own choice.
func (m *Picker) askToggle(scope string) {
	ext, ok := m.current()
	if !ok {
		return
	}
	if ext.Quarantined != "" {
		m.Error = ext.Quarantined
		return
	}
	m.Error = ""
	on := extensionEnabledInScope(ext, scope)
	if memoryStrategy(ext) && scope != scopeInherit {
		m.askMemorySwitch(ext, scope, on)
		return
	}
	verb := "enable"
	if on {
		verb = "disable"
	}
	switch scope {
	case scopeInherit:
		m.confirm.Ask(scope, ext.Name, "follow global", fmt.Sprintf("This session will follow the global default for %s. Remove its own choice?", extensionTitle(ext)))
	case scopeSession:
		m.confirm.Ask(scope, ext.Name, verb, fmt.Sprintf("This will reload this session. %s %s for this session only?", strings.ToUpper(verb[:1])+verb[1:], extensionTitle(ext)))
	default:
		m.confirm.Ask(scope, ext.Name, verb, fmt.Sprintf("Sessions following global defaults will use this change. %s %s globally?", strings.ToUpper(verb[:1])+verb[1:], extensionTitle(ext)))
	}
}

func extensionEnabledInScope(ext ExtensionItem, scope string) bool {
	if scope == scopeSession {
		return ext.Enabled
	}
	return ext.GlobalEnabled
}

func (m *Picker) askMemorySwitch(ext ExtensionItem, scope string, enabled bool) {
	if enabled {
		return
	}
	scopeText := "globally"
	if scope == scopeSession {
		scopeText = "for this session"
	}
	prompt := fmt.Sprintf("Switch memory to %s %s?", extensionTitle(ext), scopeText) + m.memoryReplacementNote(ext.Name, scope)
	if scope == scopeSession {
		prompt += " This will reload this session."
	}
	m.confirm.Ask(scope, ext.Name, "switch", prompt)
}

func (m *Picker) memoryReplacementNote(targetName, scope string) string {
	for _, previous := range m.Extensions {
		if !memoryStrategy(previous) || !extensionEnabledInScope(previous, scope) || previous.Name == targetName {
			continue
		}
		switch previous.Name {
		case "coding-lcm":
			return " coding-lcm's summaries stay readable through the lcm tools."
		case "snapcompact":
			return " snapcompact's images stay in the transcript."
		default:
			return " Existing summaries stay in the transcript."
		}
	}
	return ""
}

// save sends the change the confirmation asked about.
func (m *Picker) save() tea.Cmd {
	ext, ok := m.current()
	if !ok || ext.Name != m.confirm.Target {
		m.confirm.Dismiss()
		return nil
	}
	m.Saving, m.Error = true, ""
	m.Generation = screenstate.NextGeneration()
	enabled := !ext.GlobalEnabled
	switch m.confirm.What {
	case scopeSession:
		enabled = !ext.Enabled
	case scopeInherit:
		enabled = false
	}
	return m.changeExtensionCmd(ext.Name, m.confirm.What, enabled, m.Generation)
}

func (m *Picker) Update(msg tea.Msg) (Picker, tea.Cmd) {
	switch msg := msg.(type) {
	case PickerLoadedMsg:
		if !m.Settle(msg.Gen, msg.Err, &m.Loading) {
			return *m, nil
		}
		m.Error = ""
		m.setExtensions(msg.Extensions)
		if m.settings != nil {
			return *m, func() tea.Msg { return settings.RefreshPanesMsg{} }
		}
		return *m, nil
	case extensionToggledMsg:
		return m.handleToggled(msg)
	case tea.KeyPressMsg:
		return m.handleKey(msg)
	}
	return m.updateFilter(msg)
}

func (m *Picker) handleToggled(msg extensionToggledMsg) (Picker, tea.Cmd) {
	if msg.Gen == m.Generation {
		if apiErr, ok := errors.AsType[*daemon.APIError](msg.Err); ok && apiErr.StatusCode == http.StatusPreconditionFailed {
			m.Saving, m.Loading, m.Error = false, true, ""
			m.confirm.Dismiss()
			m.Notice, m.noticeWarns = "The configuration changed. Review the refreshed choices before saving.", true
			m.Generation = screenstate.NextGeneration()
			return *m, m.loadExtensionsCmd(m.Generation)
		}
	}
	if !m.Settle(msg.Gen, msg.Err, &m.Saving) {
		m.confirm.Failed = msg.Gen == m.Generation
		return *m, nil
	}
	m.confirm.Dismiss()
	m.setExtensions(msg.Extensions)
	m.Error = ""
	m.Notice, m.noticeWarns = msg.Notice, msg.Warns
	return *m, func() tea.Msg { return ExtensionPickerChangedMsg{} }
}

func (m *Picker) handleKey(msg tea.KeyPressMsg) (Picker, tea.Cmd) {
	key := msg.String()
	switch {
	case m.confirm.Asking() && !m.Saving:
		return m.handleConfirmKey(msg)
	case key == "esc" || key == "ctrl+c" || key == "ctrl+d":
		return *m, func() tea.Msg { return ExtensionPickerDoneMsg{} }
	case m.Loading || m.Saving:
		return *m, nil
	}
	return m.handleBrowseKey(msg)
}

func (m *Picker) handleConfirmKey(msg tea.KeyPressMsg) (Picker, tea.Cmd) {
	if m.confirm.Key(msg) {
		cmd := m.save()
		return *m, cmd
	}
	if !m.confirm.Asking() {
		m.Error = ""
	}
	return *m, nil
}

func (m *Picker) handleBrowseKey(msg tea.KeyPressMsg) (Picker, tea.Cmd) {
	ext, _ := m.current()
	switch msg.String() {
	case "enter":
		m.activateHighlightedRow()
	case "shift+enter", "alt+enter":
		m.askToggle(scopeSession)
	case "ctrl+x":
		if ext.Overridden {
			m.askToggle(scopeInherit)
		}
	case "ctrl+w":
		if _, target := m.settingsAction(ext); target != nil {
			return *m, func() tea.Msg { return target }
		}
	case "ctrl+r":
		m.Loading, m.Error, m.Notice = true, "", ""
		m.Generation = screenstate.NextGeneration()
		return *m, m.loadExtensionsCmd(m.Generation)
	default:
		return m.updateFilter(msg)
	}
	return *m, nil
}

func (m *Picker) activateHighlightedRow() {
	row, ok := m.HighlightedListRow()
	if !ok || !row.Heading {
		m.askToggle(scopeGlobal)
		return
	}
	switch row.Group {
	case "providers":
		m.providersOpen = !m.providersOpen
	case "builtins":
		m.builtinsOpen = !m.builtinsOpen
	}
	m.rebuildShelves()
}

func (m *Picker) updateFilter(msg tea.Msg) (Picker, tea.Cmd) {
	cmd, changed := m.UpdateListFilter(msg)
	if changed {
		m.rebuildShelves()
	}
	return *m, cmd
}

func stateLead(on bool) string {
	if on {
		return chrome.DefaultStyles.Success.Render("on")
	}
	return chrome.DefaultStyles.Faint.Render("off")
}

// daggered marks a row's state as this session's own choice.
func daggered(lead string, overridden bool) string {
	if overridden {
		return lead + chrome.DefaultStyles.Muted.Render("†")
	}
	return lead
}

// daggerLegend is the title's right end while some row carries a dagger.
func daggerLegend(marked bool) string {
	if !marked {
		return ""
	}
	return chrome.DefaultStyles.Muted.Render("†") + chrome.DefaultStyles.Faint.Render(" session override")
}

// extensionDetails returns pane facts, with the scope being confirmed first.
func (m *Picker) extensionDetails(ext ExtensionItem, asked string, width int) []string {
	lines := widgets.PaneTitle(extensionTitle(ext), ext.Description, width)
	if ext.Quarantined != "" {
		for _, line := range widgets.WrapText("quarantined: "+ext.Quarantined, width, 6) {
			lines = append(lines, chrome.DefaultStyles.Error.Render(line))
		}
		lines = append(lines, "")
	}
	session := "follows global"
	if ext.Overridden {
		session = chrome.OnOff(ext.Enabled) + " (its own choice)"
	}
	facts := [][]string{widgets.FactRows("global", chrome.OnOff(ext.GlobalEnabled), width), widgets.FactRows("this session", session, width)}
	if asked == scopeSession || asked == scopeInherit {
		slices.Reverse(facts)
	}
	lines = append(lines, slices.Concat(facts...)...)
	requires := slices.Clone(ext.Requires)
	for i, id := range requires {
		if at := slices.IndexFunc(m.Extensions, func(item ExtensionItem) bool { return item.Name == id }); at >= 0 {
			requires[i] = extensionTitle(m.Extensions[at])
		}
	}
	lines = append(lines, widgets.FactRows("needs", chrome.JoinOr(requires, ", ", "none"), width)...)
	lines = append(lines, widgets.FactRows("provides", chrome.JoinOr(extensionCapabilities(ext), " · ", "not reported"), width)...)
	if ext.Quarantined != "" {
		return lines
	}
	switch asked {
	case "":
		return lines
	case scopeGlobal:
		return append(append(lines, ""), widgets.PaneNote("Global changes apply as sessions reload.", width)...)
	}
	return append(append(lines, ""), widgets.PaneNote("This change reloads the session. You may lose Python variables that Albedo cannot save.", width)...)
}

// scopeRows are the global and session facts, the session's first when a
// question asks about it.
func scopeRows(global, session, asked string, width int) []string {
	rows := [][]string{widgets.FactRows("global", global, width), widgets.FactRows("this session", session, width)}
	if asked == scopeSession || asked == scopeInherit {
		slices.Reverse(rows)
	}
	return slices.Concat(rows...)
}

func (m *Picker) settingsAction(ext ExtensionItem) (string, tea.Msg) {
	if m.settings != nil {
		if m.settings.PaneFor(ext.Name) != nil {
			return "settings", settings.Destination("extension/" + ext.Name)
		}
	} else if ext.Enabled {
		switch ext.Name {
		case "webhooks":
			return extensionTitle(ext), webhooks.OpenMsg{}
		case "discord":
			return extensionTitle(ext), discord.OpenMsg{}
		}
	}
	return "", nil
}

func (m *Picker) footer(render chrome.FooterRenderer, width int) string {
	if m.confirm.Asking() && !m.Saving {
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	if len(m.Extensions) == 0 && m.Error != "" {
		return render(width, []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, {Key: "esc", Does: "back"}}, chrome.DefaultStyles.Error.Render(m.Error), true)
	}
	ext, _ := m.current()
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}, {Key: "enter", Does: "global"}, {Key: "shift+enter", Does: "this session"}}
	if row, ok := m.HighlightedListRow(); ok && row.Heading {
		hints = []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}, {Key: "enter", Does: "open/close"}}
	}
	if ext.Overridden {
		hints = append(hints, chrome.Hint{Key: "ctrl+x", Does: "follow global"})
	}
	if label, target := m.settingsAction(ext); target != nil {
		hints = append(hints, chrome.Hint{Key: "ctrl+w", Does: label})
	}
	hints = append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})

	var status string
	urgent := true
	switch {
	case m.Saving:
		status = chrome.DefaultStyles.Busy.Render("saving…")
	case m.Loading:
		status, urgent = chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Error != "":
		status = chrome.DefaultStyles.Error.Render(m.Error)
	case m.Notice != "":
		status = chrome.Notice(m.Notice, m.noticeWarns)
	default:
		on := 0
		for _, e := range m.Extensions {
			if e.Enabled {
				on++
			}
		}
		status, urgent = chrome.DefaultStyles.Faint.Render(fmt.Sprintf("%s · %d enabled in this session", widgets.Counted(len(m.Extensions), "extension"), on)), false
	}
	return render(width, hints, status, urgent)
}

func (m *Picker) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *Picker) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	lv := m.ListView
	empty := "no extensions for this session"
	switch {
	case m.Loading:
		empty = "loading extensions…"
	case m.Error != "" && len(m.Extensions) == 0:
		empty = "could not load extensions"
	}
	own := 0
	for _, ext := range m.Extensions {
		if ext.Overridden {
			own++
		}
	}
	right := ""
	if own > 0 {
		right = chrome.DefaultStyles.Muted.Render(widgets.Counted(own, "session override"))
	}
	frame := lv.ListFrame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render("/extensions"), right, m.footer(render, max(1, m.Width)), empty)
	if ext, ok := m.current(); ok && m.confirm.Asking() {
		frame.Detail = widgets.DetailPane(func(width int) []string { return m.extensionDetails(ext, m.confirm.What, width) })
	}
	return frame
}

func (m *Picker) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}

type OpenPickerMsg struct{}

func (m *Picker) OpenedFromSettings() bool { return m.settings != nil }
