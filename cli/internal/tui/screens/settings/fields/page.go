// Package fields edits declared settings and terminal preferences.
package fields

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"

	"albedo/cli/internal/tui/screens/settings"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// Model is the /config screen: the declared settings under their
// category's heading, one section for the daemon's own settings and one per
// installed extension that declares some, one row per declared field, and
// what each field is saved to or defaults to at the row's edge. A map field
// lists its entries under it and a choices field its rows. enter or ctrl+e
// edits the highlighted field or map entry, ctrl+d deletes an entry, left and
// right pick a choice and save it, ctrl+x drops a field's saved value so the
// default applies again (for Prometheus it saves off), and every save
// carries the group validator last read.
type Model struct {
	screenstate.PageStatus
	widgets.ListView

	serviceScreen        tea.Msg
	UI                   daemon.UIPreferences
	Conn                 *daemon.Connection
	Form                 *configForm
	destination          settings.Destination
	paneOwner, paneLabel string
	// Sections are the group as the daemon last reported it, and the
	// terminal's own section, in category order; ETag is the validator the
	// next daemon save has to match.
	Sections []daemon.ExtensionSettingsSection
	ETag     string
	places   map[string]configPlace
	confirm  chrome.Confirm
	// noticeWarns says the notice is a warning rather than a save that went through.
	hasAccount, noticeWarns bool
}

// configPlace is what a row stands for: a declared field, or under a map or
// choices field one of its entries, or the row that adds a map entry. unset
// is what a choices row means while nothing is picked.
type configPlace struct {
	entry   string
	unset   string
	setting daemon.ExtensionSetting
	section daemon.ExtensionSettingsSection
	add     bool
}

// field reports a row that stands for the whole declared field.
func (p configPlace) field() bool { return p.entry == "" && !p.add }

func (p configPlace) resettable() bool {
	return p.setting.Kind != daemon.SettingInfo && p.field() && p.setting.Saved.Set()
}

// inline reports a map or choices field, which lists its entries as rows.
func (p configPlace) inline() bool {
	return p.setting.Kind == daemon.SettingMap || p.setting.Kind == daemon.SettingChoices
}

func (p configPlace) key() string {
	if p.field() {
		return configRowKey(p.section.Name, p.setting.Key)
	}
	return configEntryKey(p.section.Name, p.setting.Key, p.entry)
}

type LoadedMsg struct {
	UI       daemon.UIPreferences
	Err      error
	Settings daemon.ExtensionSettings
	Gen      int
}

type configSavedMsg struct {
	UI       *daemon.UIPreferences
	Err      error
	Prefs    *Preferences
	Settings daemon.ExtensionSettings
	Gen      int
}

type DoneMsg struct{}

type OpenMsg struct{}

// The row a declared field draws as, and the one a declared section with no
// fields draws as, so its problem is visible without enter.
const (
	uiSection     = "/settings/ui"
	prometheusKey = "prometheus"
	liveOutputKey = "live_output"
	// liveOutputRow is the one row of the live output field: what sessions
	// without their own choice follow.
	liveOutputRow  = "sessions"
	configNoFields = "no settings"
	configTagWidth = 24
	configAddEntry = "add an entry"
)

// configCategories are the headings /config groups sections under, in the
// order it shows them.
var configCategories = []struct {
	category daemon.SettingCategory
	label    string
}{
	{daemon.SettingWebSearch, "web search"},
	{daemon.SettingContext, "context"},
	{daemon.SettingAgents, "agents"},
	{daemon.SettingModelsAndCaching, "models & caching"},
	{daemon.SettingTools, "tools"},
	{"chat_display", "chat"},
	{prometheusKey, "daemon"},
	{configTerminal, "terminal"},
}

// configCategory is where category stands among the headings, and its label.
func configCategory(category daemon.SettingCategory) (int, string) {
	for i, c := range configCategories {
		if c.category == category {
			return i, c.label
		}
	}
	return len(configCategories), string(category)
}

func New(conn *daemon.Connection) Model {
	return Model{
		Conn:       conn,
		PageStatus: screenstate.NewPageStatus(true),
		ListView:   widgets.NewListView("find a setting"),
	}
}

// ForDestination sets the destination before the page is opened and loaded.
func ForDestination(conn *daemon.Connection, destination settings.Destination, pane *settings.Pane, service tea.Msg) Model {
	m := New(conn)
	m.destination = destination
	if pane != nil {
		m.paneOwner, m.paneLabel = pane.Owner, pane.Label
		m.hasAccount, m.serviceScreen = pane.HasAccount, service
	}
	return m
}

func (m *Model) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
}

func (m *Model) Init() tea.Cmd { return m.loadCmd(m.Generation) }

func (m *Model) loadCmd(gen int) tea.Cmd {
	conn := m.Conn
	return func() tea.Msg {
		if conn == nil {
			return LoadedMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}
		settings, err := daemon.GetExtensionSettings(context.Background(), conn)
		if err != nil {
			return LoadedMsg{Err: err, Gen: gen}
		}
		ui, err := daemon.GetUI(context.Background(), conn)
		return LoadedMsg{UI: ui, Settings: settings, Err: err, Gen: gen}
	}
}

func (m *Model) Update(msg tea.Msg) (Model, tea.Cmd) {
	switch msg := msg.(type) {
	case LoadedMsg:
		return m.handleLoaded(msg)
	case configSavedMsg:
		return m.handleSaved(msg)
	case tea.PasteMsg:
		return m.handlePaste(msg)
	case tea.KeyPressMsg:
		return m.handleKeyPress(msg)
	}
	return *m, m.UpdateList(msg)
}

func (m *Model) handleLoaded(msg LoadedMsg) (Model, tea.Cmd) {
	if !m.Settle(msg.Gen, msg.Err, &m.Loading) {
		return *m, nil
	}
	m.Error = ""
	m.UI = msg.UI
	m.adopt(msg.Settings, "")
	return *m, nil
}

func (m *Model) handleSaved(msg configSavedMsg) (Model, tea.Cmd) {
	if msg.Gen != m.Generation {
		return *m, nil
	}
	m.Saving = false
	if msg.Err != nil {
		return m.handleSaveError(msg.Err)
	}
	if msg.UI != nil {
		m.UI = *msg.UI
	}
	if msg.Prefs != nil {
		prefs = *msg.Prefs
	}
	follow := ""
	if m.Form != nil && m.Form.Setting.Kind == daemon.SettingMap {
		follow = configEntryKey(m.Form.Section, m.Form.Setting.Key, m.Form.Value(configFieldName))
	}
	m.adopt(msg.Settings, follow)
	m.Form, m.Error = nil, ""
	m.Notice, m.noticeWarns = "Saved.", false
	return *m, nil
}

func (m *Model) handleSaveError(err error) (Model, tea.Cmd) {
	if chrome.RefusedConfiguration(err) {
		m.Error = ""
		m.Notice, m.noticeWarns = "These settings changed elsewhere. Review them before saving again.", true
		m.Loading, m.Generation = true, screenstate.NextGeneration()
		return *m, m.loadCmd(m.Generation)
	}
	// The daemon refused the value: the form stays open with it.
	m.Error = err.Error()
	return *m, nil
}

func (m *Model) handlePaste(msg tea.PasteMsg) (Model, tea.Cmd) {
	if m.Form == nil || m.Saving {
		return *m, nil
	}
	before := m.Form.value()
	_, cmd := m.Form.update(msg)
	if m.Form.value() != before {
		m.Error = m.Form.problem()
	}
	return *m, cmd
}

func (m *Model) handleKeyPress(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	switch {
	case m.Form != nil:
		return m.formKey(msg)
	case m.confirm.Asking():
		return m.confirmKey(msg)
	case msg.String() == "esc" || msg.String() == "ctrl+c":
		return *m, func() tea.Msg { return DoneMsg{} }
	case m.Loading || m.Saving:
		return *m, nil
	}
	return m.listKey(msg)
}

// formKey routes keys to the open form; esc closes it without saving. A value
// the form can already tell is wrong is refused here, and the daemon's own
// refusal keeps the form open with its detail in the footer.
func (m *Model) formKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	if m.Saving {
		return *m, nil
	}
	if msg.String() == "esc" {
		m.Form, m.Error = nil, ""
		return *m, nil
	}
	before := m.Form.value()
	submit, cmd := m.Form.update(msg)
	if m.Form.value() != before {
		m.Error = m.Form.problem()
	}
	if !submit {
		return *m, cmd
	}
	value, err := m.Form.encoded()
	if err != nil {
		m.Error = err.Error()
		return *m, nil
	}
	return m.save(m.Form.Section, m.Form.Setting.Key, value)
}

// listKey acts on the highlighted row, or hands the key to the filter.
func (m *Model) listKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	place, ok := m.current()
	switch key := msg.String(); key {
	case "enter", "ctrl+e":
		return m.openSelected(place, ok)
	case "ctrl+x":
		if ok && place.resettable() {
			return m.save(place.section.Name, place.setting.Key, nil)
		}
	case "left", "right":
		return m.horizontalKey(key, place, ok, msg)
	case "ctrl+d":
		if ok && place.setting.Kind == daemon.SettingMap && place.entry != "" {
			m.Error = ""
			m.confirm.Ask("delete", place.entry, "delete", fmt.Sprintf("Delete %s from %s?", place.entry, place.setting.Label))
		}
	case "ctrl+r":
		m.Error, m.Notice, m.Loading = "", "", true
		m.Generation = screenstate.NextGeneration()
		return *m, m.loadCmd(m.Generation)
	default:
		return *m, m.UpdateList(msg)
	}
	return *m, nil
}

func (m *Model) openSelected(place configPlace, ok bool) (Model, tea.Cmd) {
	kind := place.setting.Kind
	if ok && kind == daemon.SettingBoolean {
		return m.toggleBoolean(place)
	}
	if row, selected := m.HighlightedListRow(); selected {
		switch row.Key {
		case "account":
			owner := m.paneOwner
			return *m, func() tea.Msg { return OpenToolAccountMsg{Owner: owner} }
		case "service":
			screen := m.serviceScreen
			return *m, func() tea.Msg { return screen }
		}
	}
	if ok && kind != daemon.SettingInfo && (!place.inline() || kind == daemon.SettingMap && !place.field()) {
		m.Error, m.Notice = "", ""
		m.Form = newConfigForm(place)
	}
	return *m, nil
}

func (m *Model) horizontalKey(key string, place configPlace, ok bool, msg tea.KeyPressMsg) (Model, tea.Cmd) {
	if ok && place.setting.Kind == daemon.SettingBoolean {
		return m.toggleBoolean(place)
	}
	if ok && place.setting.Kind == daemon.SettingChoices && place.entry != "" {
		return m.pick(place, map[string]int{"left": -1, "right": 1}[key])
	}
	return *m, m.UpdateList(msg)
}

// confirmKey deletes the map entry the question asked about on enter.
func (m *Model) confirmKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	if !m.confirm.Key(msg) {
		return *m, nil
	}
	entry := m.confirm.Target
	m.confirm.Dismiss()
	place, ok := m.current()
	if !ok || place.entry != entry {
		return *m, nil
	}
	entries := maps.Clone(place.setting.Saved.Map)
	delete(entries, entry)
	return m.save(place.section.Name, place.setting.Key, configObject(entries))
}

// toggleBoolean saves the opposite of the current effective value. An unset
// setting uses its declared default, or false when it has none.
func (m *Model) toggleBoolean(place configPlace) (Model, tea.Cmd) {
	value := json.RawMessage("false")
	if nextBooleanValue(place.setting) {
		value = json.RawMessage("true")
	}
	return m.save(place.section.Name, place.setting.Key, value)
}

func nextBooleanValue(setting daemon.ExtensionSetting) bool {
	current := setting.Default.Boolean
	if setting.Saved.Boolean != nil {
		current = setting.Saved.Boolean
	}
	return current == nil || !*current
}

// pick steps a choices row through unset, the fixed options and the names in
// the map the options come from, wrapping around, and saves the whole field.
func (m *Model) pick(place configPlace, by int) (Model, tea.Cmd) {
	options := configOptions(place)
	picks := maps.Clone(place.setting.Saved.Map)
	if picks == nil {
		picks = map[string]string{}
	}
	next := options[(max(0, slices.Index(options, picks[place.entry]))+by+len(options))%len(options)]
	if picks[place.entry] = next; next == "" {
		delete(picks, place.entry)
	}
	return m.save(place.section.Name, place.setting.Key, configObject(picks))
}

// configOptions are what a choices row cycles through, unset first when the
// row says what unset means; a row that does not always holds a pick.
func configOptions(place configPlace) []string {
	options := slices.Clone(place.setting.Options)
	if place.unset != "" {
		options = append([]string{""}, options...)
	}
	if i := slices.IndexFunc(place.section.Fields, func(field daemon.ExtensionSetting) bool { return field.Key == place.setting.OptionsFrom }); i >= 0 {
		options = append(options, slices.Sorted(maps.Keys(place.section.Fields[i].Saved.Map))...)
	}
	return options
}

// save sends one value under the observed group validator. A nil value
// clears a declared field; uiPatch maps it for shared preferences. The
// terminal's own section is written to its file instead.
func (m *Model) save(section, key string, value json.RawMessage) (Model, tea.Cmd) {
	m.Saving, m.Error = true, ""
	m.Generation = screenstate.NextGeneration()
	conn, gen, etag, uiETag := m.Conn, m.Generation, m.ETag, m.UI.ETag
	if section == prefsFile || section == uiSection {
		sections := slices.DeleteFunc(slices.Clone(m.Sections), func(s daemon.ExtensionSettingsSection) bool {
			return s.Name == prefsFile || s.Name == uiSection
		})
		return *m, func() tea.Msg {
			if section == uiSection {
				patch, err := uiPatch(key, value)
				if err != nil {
					return configSavedMsg{Err: err, Gen: gen}
				}
				saved, err := daemon.PatchUI(context.Background(), conn, uiETag, patch)
				return configSavedMsg{Settings: daemon.ExtensionSettings{Sections: sections, ETag: etag}, UI: &saved, Err: err, Gen: gen}
			}
			saved, err := saveTerminalPref(key, value)
			return configSavedMsg{Settings: daemon.ExtensionSettings{Sections: sections, ETag: etag}, Prefs: &saved, Err: err, Gen: gen}
		}
	}
	return *m, func() tea.Msg {
		settings, err := daemon.SaveExtensionSetting(context.Background(), conn, etag, section, key, value)
		return configSavedMsg{Settings: settings, Err: err, Gen: gen}
	}
}

// adopt replaces the group and rebuilds the rows, which keeps the cursor on
// the same row, on follow when given, or where it was when its row is gone.
// Sections keep the daemon's order within their category.
func (m *Model) adopt(settings daemon.ExtensionSettings, follow string) {
	m.Sections, m.ETag = append(slices.Clone(settings.Sections), m.chatDisplaySection(), terminalSection()), settings.ETag
	if m.supportsPrometheus() {
		m.Sections = append(m.Sections, prometheusSection(*m.UI.Prometheus, m.UI.PrometheusStatus))
	}
	slices.SortStableFunc(m.Sections, func(a, b daemon.ExtensionSettingsSection) int {
		ai, _ := configCategory(a.Category)
		bi, _ := configCategory(b.Category)
		return cmp.Compare(ai, bi)
	})
	keep, at := follow, m.Cursor
	if row, ok := m.HighlightedListRow(); ok && keep == "" {
		keep = row.Key
	}
	rows := m.paneLeadingRows()
	m.places = map[string]configPlace{}
	for _, section := range m.Sections {
		if !m.includesSection(section) {
			continue
		}
		rows = m.appendSectionRows(rows, section)
	}
	m.ReplaceRows(rows, keep)
	if _, kept := m.places[keep]; !kept {
		m.MoveListCursor(at)
	}
}

func (m *Model) chatDisplaySection() daemon.ExtensionSettingsSection {
	var name daemon.SettingValue
	if m.UI.AssistantName != "" {
		name.Text = &m.UI.AssistantName
	}
	modes := make([]string, 0, len(daemon.LiveOutputModes))
	for _, mode := range daemon.LiveOutputModes {
		modes = append(modes, mode.Mode)
	}
	return daemon.ExtensionSettingsSection{
		Name:     uiSection,
		Category: "chat_display",
		Label:    "display",
		Fields: []daemon.ExtensionSetting{{
			Key:         "assistant_name",
			Label:       "assistant name",
			Description: "Sender label shared by all chats. Press ctrl+x to restore albedo.",
			Kind:        daemon.SettingText,
			Saved:       name,
		}, {
			Key:         liveOutputKey,
			Label:       "live output",
			Description: "How replies reach clients while they stream, unless a session chose its own with /live-output.",
			Kind:        daemon.SettingChoices,
			Rows:        []protocol.DeclaredSettingRow{{Name: liveOutputRow}},
			Options:     modes,
			Default:     daemon.SettingValue{Map: map[string]string{liveOutputRow: daemon.DefaultLiveOutput}},
			Saved:       daemon.SettingValue{Map: map[string]string{liveOutputRow: cmp.Or(m.UI.LiveOutput, daemon.DefaultLiveOutput)}},
		}},
	}
}

// Older daemons omit the switch and its read-only startup outcome.
func (m *Model) supportsPrometheus() bool {
	return m.UI.Prometheus != nil && m.UI.PrometheusStatus != ""
}

func prometheusSection(enabled bool, status string) daemon.ExtensionSettingsSection {
	return daemon.ExtensionSettingsSection{
		Name: uiSection, Category: prometheusKey, Label: "metrics",
		Description: "Loopback only. Changes apply when the shared daemon restarts. Set ALBEDO_METRICS_PORT and ALBEDO_METRICS_TOKEN at startup. For live status, query “up” in Prometheus.",
		Fields: []daemon.ExtensionSetting{{
			Key: prometheusKey, Label: string(settings.PrometheusMetrics), Kind: daemon.SettingBoolean,
			Description: "last startup: " + prometheusListener(enabled, status),
			Default:     daemon.SettingValue{Boolean: new(false)},
			Saved:       daemon.SettingValue{Boolean: &enabled},
		}},
	}
}

// A saved preference does not start or stop this daemon's listener.
func prometheusListener(enabled bool, status string) string {
	switch status {
	case "running":
		if !enabled {
			return "running · restart daemon to stop"
		}
		return "running"
	case "off":
		if enabled {
			return "off · restart daemon to apply"
		}
		return "off"
	case "unconfigured":
		return "missing configuration"
	case "invalid_config":
		return "invalid config · check daemon logs"
	case "bind_failed":
		return "could not bind port"
	default:
		return "listener status unknown"
	}
}

// uiPatch changes a single shared preference. A nil value restores its default
// except for Prometheus, where it explicitly saves off.
func uiPatch(key string, value json.RawMessage) (protocol.UISettingsPatch, error) {
	switch key {
	case prometheusKey:
		var enabled bool
		if len(value) > 0 {
			if err := json.Unmarshal(value, &enabled); err != nil {
				return protocol.UISettingsPatch{}, err
			}
		}
		return protocol.UISettingsPatch{Prometheus: protocol.SetPatch(enabled)}, nil
	case liveOutputKey:
		var picks map[string]string
		if len(value) > 0 {
			if err := json.Unmarshal(value, &picks); err != nil {
				return protocol.UISettingsPatch{}, err
			}
		}
		mode := cmp.Or(picks[liveOutputRow], daemon.DefaultLiveOutput)
		return protocol.UISettingsPatch{LiveOutput: protocol.SetPatch(mode)}, nil
	}
	var name string
	if len(value) > 0 {
		if err := json.Unmarshal(value, &name); err != nil {
			return protocol.UISettingsPatch{}, err
		}
	}
	name = strings.TrimSpace(name)
	return protocol.UISettingsPatch{AssistantName: protocol.SetPatch(name)}, nil
}

func (m *Model) paneLeadingRows() []widgets.ListRow {
	var rows []widgets.ListRow
	if m.hasAccount {
		rows = append(rows, widgets.ListRow{Key: "account", Name: "account", Tag: "›", Search: []string{"sign in", "sign out"}})
	}
	if m.serviceScreen != nil {
		rows = append(rows, widgets.ListRow{Key: "service", Name: "manage " + m.paneLabel, Tag: "›"})
	}
	return rows
}

func configSectionDestination(section daemon.ExtensionSettingsSection) settings.Destination {
	switch section.Name {
	case prefsFile:
		return settings.TerminalDisplay
	case uiSection:
		if section.Category == prometheusKey {
			return settings.PrometheusMetrics
		}
		return settings.ChatDisplay
	default:
		return settings.ExtensionFields
	}
}

func (m *Model) includesSection(section daemon.ExtensionSettingsSection) bool {
	if m.paneOwner != "" && section.Name != m.paneOwner {
		return false
	}
	if m.destination != "" && m.destination != configSectionDestination(section) {
		return false
	}
	return len(section.Fields) > 0 || m.paneOwner == "" || section.Problem != ""
}

func (m *Model) appendSectionRows(rows []widgets.ListRow, section daemon.ExtensionSettingsSection) []widgets.ListRow {
	if len(section.Fields) == 0 {
		return append(rows, m.sectionEntry(section))
	}
	for _, setting := range section.Fields {
		for _, place := range configPlaces(section, setting) {
			m.places[place.key()] = place
			rows = append(rows, m.placeEntry(place))
		}
	}
	return rows
}

// current is the row under the cursor.
func (m *Model) current() (configPlace, bool) {
	row, _ := m.HighlightedListRow()
	place, ok := m.places[row.Key]
	return place, ok
}

func configRowKey(section, key string) string { return section + "/" + key }

func configEntryKey(section, key, entry string) string {
	return configRowKey(section, key) + "\n" + entry
}

// configPlaces are a declared field's rows: the field, then a map's entries
// by name and the row that adds one, or a choices field's declared rows and
// any saved row it no longer declares.
func configPlaces(section daemon.ExtensionSettingsSection, setting daemon.ExtensionSetting) []configPlace {
	places := []configPlace{{section: section, setting: setting}}
	saved := slices.Sorted(maps.Keys(setting.Saved.Map))
	switch setting.Kind {
	case daemon.SettingMap:
		for _, name := range saved {
			places = append(places, configPlace{section: section, setting: setting, entry: name})
		}
		places = append(places, configPlace{section: section, setting: setting, add: true})
	case daemon.SettingChoices:
		rows := slices.Clone(setting.Rows)
		for _, name := range saved {
			if !slices.ContainsFunc(rows, func(row protocol.DeclaredSettingRow) bool { return row.Name == name }) {
				rows = append(rows, protocol.DeclaredSettingRow{Name: name, Unset: "unset"})
			}
		}
		for _, row := range rows {
			places = append(places, configPlace{section: section, setting: setting, entry: row.Name, unset: row.Unset})
		}
	case daemon.SettingBoolean, daemon.SettingInteger, daemon.SettingText, daemon.SettingLimit, daemon.SettingInfo:
	}
	return places
}

// placeEntry is one row: a field with what it is saved to or defaults to at
// the edge, a map entry with its value, or a choices row with its pick, or
// what unset means in muted style, between arrows while highlighted.
func (m *Model) placeEntry(place configPlace) widgets.ListRow {
	section, setting := place.section, place.setting
	_, category := configCategory(section.Category)
	entry := m.sectionProblem(widgets.ListRow{
		Key:     place.key(),
		Group:   category,
		Section: section.Label,
		Name:    setting.Label,
		Search:  []string{setting.Key, section.Name, section.Label, category, setting.Description},
	}, section)
	if m.paneOwner != "" {
		entry.Section, entry.Group = "", ""
	}
	entry.Detail = func(width int) []string { return m.settingDetails(section, setting, width) }
	if !place.field() {
		entry.Parent = configRowKey(section.Name, setting.Key)
		entry.Detail = func(width int) []string { return m.entryDetails(place, width) }
	}
	switch {
	case section.Category == prometheusKey:
		entry.Desc = setting.Description
		entry.Tag = chrome.DefaultStyles.Bold.Render("requested " + chrome.OnOff(*setting.Saved.Boolean))
	case place.add:
		entry.Name = "  + " + configAddEntry
	case setting.Kind == daemon.SettingMap && place.entry != "":
		entry.Name = "  " + place.entry
		entry.Tag = chrome.DefaultStyles.Bold.Render(ansi.Truncate(setting.Saved.Map[place.entry], configTagWidth, "…"))
	case place.entry != "":
		style, pick := chrome.DefaultStyles.Bold, setting.Saved.Map[place.entry]
		if pick == "" {
			style, pick = chrome.DefaultStyles.Muted, place.unset
		}
		entry.Name, entry.Desc = "  "+place.entry, choiceNote(place, pick)
		entry.Tag, entry.SelTag = style.Render(pick), style.Render("‹ "+pick+" ›")
	case !place.inline():
		entry.Tag = configTag(setting)
	}
	return entry
}

// choiceNote is what a pick does, for the picks that say: the live output
// modes.
func choiceNote(place configPlace, pick string) string {
	if place.section.Name != uiSection || place.setting.Key != liveOutputKey {
		return ""
	}
	i := slices.IndexFunc(daemon.LiveOutputModes, func(mode daemon.LiveOutputMode) bool { return mode.Mode == pick })
	if i < 0 {
		return ""
	}
	return daemon.LiveOutputModes[i].Note
}

// sectionEntry stands in for a declared section that has no fields, so a
// problem it reports is still seen without enter.
func (m *Model) sectionEntry(section daemon.ExtensionSettingsSection) widgets.ListRow {
	_, category := configCategory(section.Category)
	entry := m.sectionProblem(widgets.ListRow{
		Key:     configRowKey(section.Name, ""),
		Group:   category,
		Section: section.Label,
		Name:    configNoFields,
		Search:  []string{section.Name, section.Label, category, section.Description},
	}, section)
	entry.Detail = func(width int) []string { return m.sectionDetails(section, width) }
	return entry
}

// sectionProblem puts what the section's owner says about its saved section on
// every row of that section.
func (m *Model) sectionProblem(entry widgets.ListRow, section daemon.ExtensionSettingsSection) widgets.ListRow {
	if section.Problem != "" {
		entry.Lead = chrome.DefaultStyles.Warning.Render("problem")
		entry.Desc = section.Problem
	}
	return entry
}

// configTag is what a row shows at its edge: the saved value in bold, or the
// default in muted style, the colour alone saying it is only the default.
func configTag(setting daemon.ExtensionSetting) string {
	if setting.Saved.Set() {
		return chrome.DefaultStyles.Bold.Render(ansi.Truncate(configValue(setting, setting.Saved), configTagWidth, "…"))
	}
	return chrome.DefaultStyles.Muted.Render(ansi.Truncate(configDefault(setting), configTagWidth, "…"))
}

// settingDetails is the pane: what the setting is, what it takes, and what it
// holds now.
func (m *Model) settingDetails(section daemon.ExtensionSettingsSection, setting daemon.ExtensionSetting, width int) []string {
	lines := widgets.PaneTitle(setting.Label, setting.Description, width)
	if section.Category == prometheusKey {
		lines = append(lines, widgets.FactRows("requested", chrome.OnOff(*setting.Saved.Boolean), width)...)
		return append(lines, widgets.PaneNote(section.Description, width)...)
	}
	if setting.Kind == daemon.SettingInfo {
		return append(lines, widgets.FactRows("value", setting.Saved.String(), width)...)
	}
	if section.Problem != "" {
		lines = append(lines, widgets.FactRows("problem", section.Problem, width)...)
	}
	lines = append(lines, widgets.FactRows("section", section.Name, width)...)
	lines = append(lines, widgets.FactRows("key", setting.Key, width)...)
	lines = append(lines, widgets.FactRows("range", configRule(setting), width)...)
	lines = append(lines, widgets.FactRows("default", configDefault(setting), width)...)
	lines = append(lines, widgets.FactRows("saved", configSaved(setting), width)...)
	return append(lines, choiceFacts(configPlace{section: section, setting: setting}, width)...)
}

// choiceFacts are a fact per option that says what it does.
func choiceFacts(place configPlace, width int) []string {
	var lines []string
	for _, option := range place.setting.Options {
		if note := choiceNote(place, option); note != "" {
			lines = append(lines, widgets.FactRows(option, note, width)...)
		}
	}
	return lines
}

// entryDetails is the pane for a map entry, the row that adds one, or a
// choices row: what it belongs to, and what it holds or picks.
func (m *Model) entryDetails(place configPlace, width int) []string {
	title, value := place.entry, place.setting.Saved.Map[place.entry]
	if place.add {
		title = configAddEntry
	}
	lines := widgets.PaneTitle(title, place.setting.Description, width)
	lines = append(lines, widgets.FactRows("field", place.setting.Label, width)...)
	switch {
	case place.add:
		return lines
	case place.setting.Kind == daemon.SettingMap:
		return append(lines, widgets.FactRows("value", value, width)...)
	case value == "":
		value = "unset"
	}
	lines = append(lines, widgets.FactRows("pick", value, width)...)
	if place.unset != "" {
		lines = append(lines, widgets.FactRows("if unset", place.unset, width)...)
	}
	if facts := choiceFacts(place, width); len(facts) > 0 {
		return append(lines, facts...)
	}
	options := slices.DeleteFunc(configOptions(place), func(option string) bool { return option == "" })
	return append(lines, widgets.FactRows("options", strings.Join(options, ", "), width)...)
}

func (m *Model) sectionDetails(section daemon.ExtensionSettingsSection, width int) []string {
	lines := widgets.PaneTitle(section.Label, section.Description, width)
	if section.Problem != "" {
		lines = append(lines, widgets.FactRows("problem", section.Problem, width)...)
	}
	lines = append(lines, widgets.FactRows("section", section.Name, width)...)
	return append(lines, widgets.PaneNote("This section has no settings.", width)...)
}

// hints are the keys this screen answers now for the highlighted row.
func (m *Model) hints(place configPlace, ok bool) []chrome.Hint {
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}}
	hints = append(hints, m.placeActionHints(place, ok)...)
	if ok && place.resettable() {
		action := "reset"
		if place.section.Category == prometheusKey {
			action = "save off"
		}
		hints = append(hints, chrome.Hint{Key: "ctrl+x", Does: action})
	}
	return append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
}

func (m *Model) placeActionHints(place configPlace, ok bool) []chrome.Hint {
	if !ok {
		if row, selected := m.HighlightedListRow(); selected && (row.Key == "account" || row.Key == "service") {
			return []chrome.Hint{{Key: "enter", Does: "open"}}
		}
		return nil
	}
	switch kind := place.setting.Kind; {
	case place.add:
		return []chrome.Hint{{Key: "enter", Does: "add"}}
	case kind == daemon.SettingMap && place.entry != "":
		return []chrome.Hint{{Key: "enter", Does: "edit"}, {Key: "ctrl+d", Does: "delete"}}
	case kind == daemon.SettingChoices && place.entry != "":
		return []chrome.Hint{{Key: chrome.HorizontalKeys, Does: "pick"}}
	case kind == daemon.SettingBoolean:
		return []chrome.Hint{{Key: "enter", Does: "toggle"}}
	case kind != daemon.SettingInfo && !place.inline():
		return []chrome.Hint{{Key: "enter", Does: "edit"}}
	default:
		return nil
	}
}

// status is the footer's one line: work in flight, the last refusal or
// notice, or how many extensions declare settings.
func (m *Model) status() (string, bool) {
	if m.Form != nil && !m.Saving && !m.Loading && m.Error == "" && m.Notice == "" {
		return "", false
	}
	switch {
	case m.Saving:
		return chrome.DefaultStyles.Busy.Render("saving…"), true
	case m.Loading:
		return chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Error != "":
		return chrome.DefaultStyles.Error.Render(m.Error), true
	case m.Notice != "":
		return chrome.Notice(m.Notice, m.noticeWarns), true
	}
	if m.destination == settings.TerminalDisplay {
		return chrome.DefaultStyles.Faint.Render("this terminal"), false
	}
	if m.destination != "" {
		return chrome.DefaultStyles.Faint.Render("shared daemon"), false
	}
	return chrome.DefaultStyles.Faint.Render(widgets.Counted(len(m.Sections), "section")), false
}

func (m *Model) footer(render chrome.FooterRenderer, width int) string {
	status, urgent := m.status()
	switch {
	case m.Form != nil:
		hints := []chrome.Hint{{Key: "enter", Does: "save"}, {Key: "ctrl+s", Does: "save"}, {Key: "esc", Does: "cancel"}}
		if m.Form.Setting.Kind == daemon.SettingMap {
			hints = append([]chrome.Hint{{Key: "tab", Does: "move"}}, hints...)
		}
		if m.Form.Setting.Kind == daemon.SettingMap && m.Form.Focus == 0 {
			hints[1].Does = "next"
		}
		return render(width, hints, status, urgent)
	case m.confirm.Asking():
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	place, ok := m.current()
	return render(width, m.hints(place, ok), status, urgent)
}

// summary is the highlighted row's place and rule, for a width too narrow for
// the detail pane.
func (m *Model) summary() string {
	place, ok := m.current()
	if !ok {
		return ""
	}
	if place.section.Category == prometheusKey {
		return place.setting.Description
	}
	if place.setting.Kind == daemon.SettingInfo {
		return place.setting.Saved.String()
	}
	return place.section.Name + " · " + configRule(place.setting)
}

// formList is the open form in the list's place, clipped to its rows.
func (m *Model) formList(width, height int, pick *terminalui.RowPick) []string {
	rows := widgets.Inset(m.Form.view(width-1, pick))
	return rows[:min(len(rows), height)]
}

func (m *Model) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *Model) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	width := max(1, m.Width)
	lv := m.ListView
	empty := "no settings"
	switch {
	case m.Loading:
		empty = "loading settings…"
	case m.Error != "" && len(m.Sections) == 0:
		empty = "could not load settings"
	case m.destination == settings.PrometheusMetrics && !m.supportsPrometheus():
		empty = "this daemon does not support Prometheus metrics"
	}
	title := "/config"
	if m.destination != "" {
		title = "/settings › " + string(m.destination)
		if m.paneOwner != "" {
			title = "/settings › " + m.paneLabel
		}
	}
	frame := lv.ListFrame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render(title), "", m.footer(render, width), empty)
	switch {
	case m.Form != nil:
		frame.Filter, frame.Detail, frame.List = "", nil, func(w, h int) []string { return m.formList(w, h, frame.Pick) }
	case m.paneOwner != "":
		frame.Detail = nil
		if lv.CompactFilter() {
			frame.Filter = ""
		}
		list := frame.List
		frame.List = func(w, h int) []string { return list(min(w, 76), h) }
		if place, ok := m.current(); ok {
			frame.Summary = place.setting.Description
			if place.setting.Kind == daemon.SettingInfo {
				frame.Summary = place.setting.Saved.String()
			}
		}
	default:
		frame.Summary = m.summary()
	}
	return frame
}

func (m *Model) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}

type OpenToolAccountMsg struct{ Owner string }

func (m *Model) AllowsAccount(owner string) bool {
	return m.hasAccount && m.paneOwner == owner
}
