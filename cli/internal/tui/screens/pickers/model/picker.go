// Package modelpicker implements the /model picker screen.
package modelpicker

import (
	"context"
	"errors"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/tui/screens/screenstate"

	"charm.land/bubbles/v2/textinput"
	tea "charm.land/bubbletea/v2"
)

// The /model picker lists every saved profile's models at once, grouped by
// profile, and lets each row carry a reasoning effort before you switch.

// SelectMsg switches the session to a model, which new sessions then start on.
type SelectMsg struct {
	Model    string
	Provider string
	// Effort is inherit, default, or an explicit supported reasoning level.
	Effort      string
	CyberAccess string
	// SaveEffort also saves the reasoning on the profile.
	SaveEffort bool
}

// CapsMsg asks the app to save a change to a model's context. The
// cap and the compaction window belong to the model, for every session, so
// they save as soon as you make them rather than with a switch. Zero
// CompactAt clears the window.
type CapsMsg struct {
	Caps       daemon.ModelCapsRequest
	Generation int
}

// CapsSavedMsg answers a CapsMsg with the models settings' new ETag.
type CapsSavedMsg struct {
	Err        error
	ETag       string
	Generation int
}

type CancelMsg struct{}

type modelWindowLoadedMsg struct {
	err         error
	profile, id string
	model       daemon.Model
	generation  int
}

type modelCatalogLoadedMsg struct {
	Err        error
	Profile    string
	Models     []daemon.Model
	Generation int
}

// profileCatalog is one profile's models: the ones the session and the
// profile already use, then whatever the daemon lists.
type profileCatalog struct {
	name     string
	models   []daemon.Model
	settings config.Settings
	loading  bool
	failed   bool
	proxied  bool
	// For a proxied catalog, how many of its models keep each
	// "host profile/short id".
	shared map[string]int
}

const albedoProxy = "albedo-proxy"

func proxiedRoots(profiles config.Profiles) []string {
	var roots []string
	for _, settings := range profiles.Providers {
		if settings.Extension == albedoProxy && settings.BaseURL != "" {
			roots = append(roots, proxyRoot(settings.BaseURL))
		}
	}
	return roots
}

func overProxy(settings config.Settings, roots []string) bool {
	return settings.Extension == albedoProxy || slices.Contains(roots, proxyRoot(settings.BaseURL))
}

// A trailing slash or /v1 does not tell two addresses of one proxy apart.
func proxyRoot(endpoint string) string {
	return strings.TrimSuffix(strings.TrimRight(endpoint, "/"), "/v1")
}

func (c *profileCatalog) setModels(models []daemon.Model) {
	c.models, c.shared = models, nil
	if !c.proxied {
		return
	}
	c.shared = make(map[string]int, len(models))
	for _, model := range models {
		if host, _, ok := strings.Cut(model.ID, "/"); ok {
			c.shared[host+"/"+chrome.ShortModelID(model.ID)]++
		}
	}
}

func (c *profileCatalog) label(names NameStyle, model daemon.Model) string {
	host, id, ok := strings.Cut(model.ID, "/")
	if !c.proxied || !ok {
		return names.ModelLabelAmong(model, c.models)
	}
	prefix := host + "/"
	model = daemon.Model{ID: id, Label: strings.TrimPrefix(model.Label, prefix)}
	return prefix + names.modelLabel(model, c.shared[prefix+chrome.ShortModelID(id)] > 1)
}

// modelRow is a row you can pick: a profile's model, or the search text sent
// to a profile as a model id.
type modelRow struct {
	profile, cyberAccess string
	// hits are the byte offsets of the display name's matched characters.
	hits  []int
	label string
	model daemon.Model
	typed bool
}

func (r modelRow) key() string {
	if r.typed {
		return "typed\x00" + r.profile
	}
	return r.profile + "\x00" + r.model.ID + "\x00" + r.cyberAccess
}

type Picker struct {
	readCtx     context.Context
	effortSave  *SelectMsg
	cancelReads context.CancelFunc
	conn        *daemon.Connection
	efforts     map[string]string
	// saving is the cap change waiting on the daemon; keys wait with it.
	saving *daemon.ModelCapsRequest
	// startingProfile is the profile new sessions start on.
	startingProfile string
	// The session's selection when the picker opened.
	profile, model, effort string
	sessionID, cyberAccess string
	errMsg                 string
	confirm                chrome.Confirm
	rows                   []modelRow
	catalogs               []profileCatalog
	// edit is the window field in the details pane, live while editing.
	edit          textinput.Model
	search        textinput.Model
	names         NameStyle
	generation    int
	width, height int
	cursor        int
	editing       bool
	switching     bool
	// browsing is set once you move through the list, so arrows change the
	// effort even while a search is typed.
	browsing bool
}

// New creates a session-scoped model picker.
func New(conn *daemon.Connection, profiles config.Profiles, session daemon.Session, names NameStyle) Picker {
	m := newPicker(conn, profiles, session.Model, session.Provider, session.Effort, names)
	m.sessionID, m.cyberAccess = session.ID, session.CyberAccess
	return m
}

func newPicker(conn *daemon.Connection, profiles config.Profiles, model, profile, effort string, names NameStyle) Picker {
	if profile == "" {
		profile = profiles.Active
	}
	profileNames := config.Profiles{Providers: profiles.Providers, Active: profile}.ChatNames()
	roots := proxiedRoots(profiles)

	catalogs := make([]profileCatalog, 0, len(profileNames))
	for _, name := range profileNames {
		settings := profiles.Providers[name]
		seeds := []string{settings.Model}
		if name == profile {
			seeds = []string{model, settings.Model}
		}
		catalog := profileCatalog{name: name, settings: settings, loading: true, proxied: overProxy(settings, roots)}
		catalog.setModels(mergeModels(seeds, nil))
		catalogs = append(catalogs, catalog)
	}

	search := widgets.NewFilter("find a model or type a model ID")

	readCtx, cancelReads := context.WithCancel(context.Background())
	m := Picker{
		generation:      screenstate.NextGeneration(),
		readCtx:         readCtx,
		cancelReads:     cancelReads,
		conn:            conn,
		profile:         profile,
		startingProfile: profiles.Active,
		model:           model,
		effort:          effort,
		names:           names,
		catalogs:        catalogs,
		efforts:         map[string]string{},
		edit:            newWindowField(),
		search:          search,
	}
	m.refilter(true)
	current := modelRow{profile: profile, model: daemon.Model{ID: model}}.key()
	m.cursor = max(0, slices.IndexFunc(m.rows, func(r modelRow) bool { return r.key() == current }))
	return m
}

func (m *Picker) SetSize(width, height int) {
	m.width = width
	m.height = height
	m.search.SetWidth(max(1, width-6))
}

func (m *Picker) Close() {
	if m.cancelReads != nil {
		m.cancelReads()
	}
	m.generation = screenstate.NextGeneration()
}

func (m *Picker) BeginSelection() {
	m.Close()
	m.switching, m.errMsg = true, ""
}

func (m *Picker) SettleSelection(err string) {
	m.switching = false
	if err != "" {
		m.errMsg = err
	}
}

func (m *Picker) Init() tea.Cmd {
	cmds := []tea.Cmd{textinput.Blink}
	for _, c := range m.catalogs {
		cmds = append(cmds, m.listCmd(c))
	}
	return tea.Batch(cmds...)
}

func (m *Picker) listCmd(c profileCatalog) tea.Cmd {
	conn, ctx, generation, sessionID := m.conn, m.readCtx, m.generation, m.sessionID
	return func() tea.Msg {
		listed, err := daemon.ListSessionProfileModels(ctx, conn, sessionID, c.name)
		if err != nil {
			return modelCatalogLoadedMsg{Generation: generation, Profile: c.name, Err: err}
		}
		for _, seed := range c.models {
			if slices.ContainsFunc(listed, func(model daemon.Model) bool { return model.ID == seed.ID }) {
				continue
			}
			model, lookupErr := daemon.SessionProfileModel(ctx, conn, sessionID, c.name, seed.ID)
			if lookupErr == nil {
				listed = append(listed, model)
			}
		}
		return modelCatalogLoadedMsg{Generation: generation, Profile: c.name, Models: listed}
	}
}

func (m *Picker) highlighted() (modelRow, bool) {
	if m.cursor < 0 || m.cursor >= len(m.rows) {
		return modelRow{}, false
	}
	return m.rows[m.cursor], true
}

func (m *Picker) catalog(profile string) profileCatalog {
	if i := slices.IndexFunc(m.catalogs, func(c profileCatalog) bool { return c.name == profile }); i >= 0 {
		return m.catalogs[i]
	}
	return profileCatalog{}
}

// rowEffort is the row's own pick, else the session's choice. A session level
// the row's model does not offer becomes medium when the model has it,
// otherwise the model default, so Enter never sends a level the daemon would
// refuse.
func (m *Picker) rowEffort(r modelRow) string {
	if choice, ok := m.efforts[r.key()]; ok {
		return choice
	}
	if m.unsupported(r, m.effort) {
		if slices.Contains(r.model.Efforts, "medium") {
			return "medium"
		}
		return "default"
	}
	return m.effort
}

// unsupported reports whether a listed model lacks the level choice resolves to.
func (m *Picker) unsupported(r modelRow, choice string) bool {
	effective := ReasoningEffort(choice, r.model.DefaultEffort, m.rowProfileEffort(r))
	usesAdapterDefault := r.model.DefaultEffortSource == "albedo" && (choice == "default" || choice == "inherit" && !ProfileEffort(m.rowProfileEffort(r)))
	return effective != "" && r.model.Listed && !slices.Contains(r.model.Efforts, effective) && !usesAdapterDefault
}

func (m *Picker) defaultLevel(r modelRow) string {
	mode := "inherit"
	if m.rowEffort(r) == "default" {
		mode = "default"
	}
	return ReasoningEffort(mode, r.model.DefaultEffort, m.rowProfileEffort(r))
}

func (m *Picker) effortLevelsFor(r modelRow) []string {
	return LevelChoices(r.model.Efforts, m.defaultLevel(r))
}

func (m *Picker) rowProfileEffort(r modelRow) string {
	if effort := m.catalog(r.profile).settings.Effort; effort != nil {
		return *effort
	}
	return ""
}

func (m *Picker) effortDescription(r modelRow) string {
	return m.names.ReasoningValue(m.rowEffort(r), r.model.DefaultEffort, m.rowProfileEffort(r))
}

func (m *Picker) effortSource(r modelRow) string {
	choice := m.rowEffort(r)
	if m.unsupported(r, choice) {
		return "Unsupported by this model; choose Default or another level"
	}
	return strings.TrimPrefix(ReasoningSource(choice, r.model.DefaultEffort, m.rowProfileEffort(r), r.profile, r.model.DefaultEffortSource), "From ")
}

func (m *Picker) toggleEffortSource() bool {
	r, ok := m.highlighted()
	if !ok || !ProfileEffort(m.rowProfileEffort(r)) {
		return false
	}
	choice := "default"
	if m.rowEffort(r) == "default" {
		choice = "inherit"
	}
	m.efforts[r.key()] = choice
	return true
}

// stepEffort moves the highlighted row's effort one level, stopping at the
// ends. It reports whether the row has levels to step through.
func (m *Picker) stepEffort(by int) bool {
	r, ok := m.highlighted()
	if !ok {
		return false
	}
	levels := m.effortLevelsFor(r)
	chosen := ReasoningEffort(m.rowEffort(r), r.model.DefaultEffort, m.rowProfileEffort(r))
	if chosen == "" {
		chosen = "inherit"
	}
	at := slices.Index(levels, chosen)
	next := levels[min(max(at+by, 0), len(levels)-1)]
	mode := "inherit"
	if m.rowEffort(r) == "default" {
		mode = "default"
	}
	if next == "inherit" || next == m.defaultLevel(r) {
		next = mode
	}
	m.efforts[r.key()] = next
	return true
}

// raisable reports whether a model's provider offers a window past its default.
func raisable(model daemon.Model) bool {
	return model.MaxContext > model.Context && model.Context > 0
}

// Wait for the catalog before resolving unlisted IDs individually.
func (m *Picker) compactable(r modelRow) bool {
	return r.model.Listed || !m.catalog(r.profile).loading
}

func (m *Picker) editWindow(r modelRow) (Picker, tea.Cmd) {
	if !r.model.Listed {
		ctx, conn, sessionID, generation := m.readCtx, m.conn, m.sessionID, m.generation
		return *m, func() tea.Msg {
			model, err := daemon.SessionProfileModel(ctx, conn, sessionID, r.profile, r.model.ID)
			return modelWindowLoadedMsg{model: model, err: err, profile: r.profile, id: r.model.ID, generation: generation}
		}
	}
	m.editing, m.errMsg = true, ""
	m.edit.SetValue(compactTokensOrEmpty(r.model.CompactAt))
	m.edit.CursorEnd()
	return *m, nil
}

// window is the context a row would switch with.
func (m *Picker) window(r modelRow) int {
	if raisable(r.model) && r.model.Raised {
		return r.model.MaxContext
	}
	return r.model.Context
}

func (m *Picker) move(by int) {
	if len(m.rows) > 0 {
		m.cursor = min(max(m.cursor+by, 0), len(m.rows)-1)
		m.browsing = true
	}
}

func (m *Picker) Update(msg tea.Msg) (Picker, tea.Cmd) {
	switch msg := msg.(type) {
	case modelWindowLoadedMsg:
		return m.handleWindowLoaded(msg)
	case modelCatalogLoadedMsg:
		return m.handleCatalogLoaded(msg)
	case CapsSavedMsg:
		return m.handleCapsSaved(msg)
	case tea.KeyPressMsg:
		if next, cmd, handled := m.handleKey(msg); handled {
			return next, cmd
		}
	}
	return m.updateSearch(msg)
}

func (m *Picker) handleWindowLoaded(msg modelWindowLoadedMsg) (Picker, tea.Cmd) {
	r, ok := m.highlighted()
	if msg.generation != m.generation || !ok || msg.profile != r.profile || msg.id != r.model.ID || r.model.Listed || m.confirm.Asking() {
		return *m, nil
	}
	if msg.err != nil {
		m.errMsg = msg.err.Error()
		return *m, nil
	}
	i := slices.IndexFunc(m.catalogs, func(c profileCatalog) bool { return c.name == r.profile })
	m.catalogs = slices.Clone(m.catalogs)
	c := &m.catalogs[i]
	c.setModels(append(slices.DeleteFunc(slices.Clone(c.models), func(model daemon.Model) bool { return model.ID == msg.id }), msg.model))
	r.typed, r.model = false, msg.model
	m.refilter(false)
	m.cursor = max(0, slices.IndexFunc(m.rows, func(row modelRow) bool { return row.key() == r.key() }))
	return m.editWindow(r)
}

func (m *Picker) handleCatalogLoaded(msg modelCatalogLoadedMsg) (Picker, tea.Cmd) {
	if msg.Generation != m.generation {
		return *m, nil
	}
	i := slices.IndexFunc(m.catalogs, func(c profileCatalog) bool { return c.name == msg.Profile })
	if i < 0 {
		return *m, nil
	}
	m.catalogs = slices.Clone(m.catalogs)
	c := &m.catalogs[i]
	c.loading, c.failed = false, msg.Err != nil
	seeds := make([]string, len(c.models))
	for j, model := range c.models {
		seeds[j] = model.ID
	}
	listed := msg.Models
	if msg.Err != nil {
		listed = nil
	}
	c.setModels(mergeModels(seeds, listed))
	m.refilter(false)
	return *m, nil
}

func (m *Picker) handleCapsSaved(msg CapsSavedMsg) (Picker, tea.Cmd) {
	if msg.Generation != m.generation || m.saving == nil {
		return *m, nil
	}
	saved := *m.saving
	m.saving = nil
	if msg.Err != nil {
		m.errMsg = chrome.OperationError(msg.Err, "Model settings error: ", "Model settings may have changed. Check them before trying again.")
		return *m, nil
	}
	m.applyCaps(saved)
	return *m, nil
}

func (m *Picker) handleKey(msg tea.KeyPressMsg) (Picker, tea.Cmd, bool) {
	if m.switching || m.saving != nil {
		return *m, nil, true
	}
	if m.editing {
		next, cmd := m.updateEdit(msg)
		return next, cmd, true
	}
	if m.confirm.Asking() {
		next, cmd := m.handleConfirmKey(msg)
		return next, cmd, true
	}
	return m.handleBrowseKey(msg)
}

func (m *Picker) handleBrowseKey(msg tea.KeyPressMsg) (Picker, tea.Cmd, bool) {
	key := msg.String()
	switch key {
	case "esc", "ctrl+c", "ctrl+d":
		return *m, func() tea.Msg { return CancelMsg{} }, true
	case "enter":
		next, cmd := m.selectHighlighted(false)
		return next, cmd, true
	case "ctrl+s":
		next, cmd := m.selectHighlighted(true)
		return next, cmd, true
	case "up", "ctrl+p", "down", "ctrl+n", "pgup", "pgdown":
		m.move(map[string]int{"up": -1, "ctrl+p": -1, "down": 1, "ctrl+n": 1, "pgup": -max(1, m.height/2), "pgdown": max(1, m.height/2)}[key])
		return *m, nil, true
	case "tab":
		return m.toggleCapRaise()
	case "ctrl+e":
		return m.startEditWindow()
	case "ctrl+x", "ctrl+t", "left", "right":
		if m.handleEffortKey(key) {
			return *m, nil, true
		}
	}
	return *m, nil, false
}

func (m *Picker) toggleCapRaise() (Picker, tea.Cmd, bool) {
	r, ok := m.highlighted()
	if !ok || !raisable(r.model) {
		return *m, nil, false
	}
	next, cmd := m.saveCaps(daemon.ModelCapsRequest{Model: r.model.ID, Raise: new(!r.model.Raised)})
	return next, cmd, true
}

func (m *Picker) startEditWindow() (Picker, tea.Cmd, bool) {
	r, ok := m.highlighted()
	if !ok || !m.compactable(r) {
		return *m, nil, false
	}
	next, cmd := m.editWindow(r)
	return next, cmd, true
}

func (m *Picker) handleEffortKey(key string) bool {
	switch key {
	case "ctrl+x":
		if r, ok := m.highlighted(); ok {
			m.efforts[r.key()] = "inherit"
			return true
		}
	case "ctrl+t":
		return m.toggleEffortSource()
	case "left", "right":
		// Arrows edit a typed search until you move into the list.
		by := map[string]int{"left": -1, "right": 1}[key]
		return (m.search.Value() == "" || m.browsing) && m.stepEffort(by)
	}
	return false
}

func (m *Picker) handleConfirmKey(msg tea.KeyPressMsg) (Picker, tea.Cmd) {
	if m.confirm.Key(msg) {
		choice := *m.effortSave
		m.confirm.Dismiss()
		m.effortSave = nil
		return *m, func() tea.Msg { return choice }
	}
	if !m.confirm.Asking() {
		m.effortSave = nil
	}
	return *m, nil
}

func (m *Picker) selectHighlighted(saveEffort bool) (Picker, tea.Cmd) {
	r, ok := m.highlighted()
	if !ok {
		return *m, nil
	}
	if err := ValidateID(r.model.ID); err != nil {
		m.errMsg = err.Error()
		return *m, nil
	}
	choice := SelectMsg{Model: r.model.ID, Provider: r.profile, Effort: m.rowEffort(r), CyberAccess: r.cyberAccess, SaveEffort: saveEffort}
	if !saveEffort {
		m.errMsg = ""
		return *m, func() tea.Msg { return choice }
	}
	m.effortSave = &choice
	m.confirm.Ask("profile-reasoning", r.profile, "save", "Use "+r.model.ID+" and save "+m.names.effortChoiceLabel(choice.Effort)+" reasoning on profile "+r.profile+"? Sessions following this profile's reasoning change too.")
	return *m, nil
}

func (m *Picker) updateSearch(msg tea.Msg) (Picker, tea.Cmd) {
	before := m.search.Value()
	var cmd tea.Cmd
	m.search, cmd = m.search.Update(msg)
	if m.search.Value() != before {
		m.browsing = false
		m.errMsg = ""
		m.refilter(true)
	}
	return *m, cmd
}

// updateEdit is the window field's keys: enter saves the value, esc drops it.
func (m *Picker) updateEdit(msg tea.KeyPressMsg) (Picker, tea.Cmd) {
	r, ok := m.highlighted()
	switch msg.String() {
	case "esc", "ctrl+c":
		m.editing, m.errMsg = false, ""
	case "enter":
		if !ok {
			break
		}
		tokens, err := m.parseWindow(r)
		if err != nil {
			m.errMsg = err.Error()
			break
		}
		m.editing = false
		if tokens != r.model.CompactAt {
			return m.saveCaps(daemon.ModelCapsRequest{Model: r.model.ID, CompactAt: &tokens})
		}
	default:
		var cmd tea.Cmd
		m.edit, cmd = m.edit.Update(msg)
		m.errMsg = ""
		return *m, cmd
	}
	return *m, nil
}

// parseWindow reads the field's text as the row's compaction window. An empty
// field clears it. It fails, saying why, when the text is no window the model
// can compact below.
func (m *Picker) parseWindow(r modelRow) (int, error) {
	raw := strings.TrimSpace(m.edit.Value())
	if raw == "" {
		return 0, nil
	}
	tokens, err := daemon.ParseTokenWindow(raw)
	if err != nil {
		return 0, err
	}
	if limit := m.window(r); limit > 0 && int(tokens) > limit {
		return 0, errors.New("past the model's " + compactTokens(limit) + " window")
	}
	return int(tokens), nil
}

// saveCaps hands the app a cap change to save now. The keys wait for its answer.
func (m *Picker) saveCaps(caps daemon.ModelCapsRequest) (Picker, tea.Cmd) {
	m.saving, m.errMsg = &caps, ""
	ask := CapsMsg{Generation: m.generation, Caps: caps}
	return *m, func() tea.Msg { return ask }
}

// applyCaps shows a saved change on every row of the model, whichever profile
// lists it: the cap belongs to the model.
func (m *Picker) applyCaps(caps daemon.ModelCapsRequest) {
	m.catalogs = slices.Clone(m.catalogs)
	for i := range m.catalogs {
		c := &m.catalogs[i]
		c.models = slices.Clone(c.models)
		for j := range c.models {
			if c.models[j].ID != caps.Model {
				continue
			}
			if caps.Raise != nil {
				c.models[j].Raised = *caps.Raise
			}
			if caps.CompactAt != nil {
				c.models[j].CompactAt = *caps.CompactAt
			}
		}
	}
	m.refilter(false)
}

// The row prefix is the selection bar and a space.
const modelRowPrefix = 2
