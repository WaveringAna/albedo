package tui

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/tui/screens/inspect/page"
	statsscreen "albedo/cli/internal/tui/screens/inspect/stats"
	"albedo/cli/internal/tui/screens/pickers/folder"
	modelpicker "albedo/cli/internal/tui/screens/pickers/model"
	sessionlist "albedo/cli/internal/tui/screens/pickers/sessions"
	"albedo/cli/internal/tui/screens/screenstate"
	"albedo/cli/internal/tui/screens/settings"
	"albedo/cli/internal/tui/screens/settings/accounts"
	"albedo/cli/internal/tui/screens/settings/extensions"
	"albedo/cli/internal/tui/screens/settings/integrations/discord"
	"albedo/cli/internal/tui/screens/settings/integrations/webhooks"
)

func (m *Workspace) handleCommandResults(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case modelChangedMsg:
		return m.handleModelChangedMsg(msg), true
	case commandExecutedMsg:
		return m.handleCommandExecutedMsg(msg), true
	case profilesLoadedMsg:
		return m.handleProfilesLoadedMsg(msg), true
	}
	return nil, false
}

func (m *Workspace) handleModelChangedMsg(msg modelChangedMsg) tea.Cmd {
	if msg.Gen != m.ModelGen || m.ActiveSession == nil || msg.SessionID != m.ActiveSession.ID {
		return nil
	}
	if msg.Selection != nil {
		m.applyModelSelection(msg.Selection)
	}
	if msg.Err != nil {
		message := chrome.OperationError(msg.Err, "Model settings error: ", "Model settings may have changed. Check them before trying again.")
		if chrome.RefusedConfiguration(msg.Err) {
			message += " Re-read the settings; try again."
		}
		if m.State == AppStateModelPicker {
			m.ModelPicker.SettleSelection(message)
		} else {
			m.AddError(message)
		}
		return m.refusedConfigurationCmd(msg.Err)
	}
	if msg.Selection != nil {
		return m.Chat.modelNameCmd()
	}
	return nil
}

func (m *Workspace) applyModelSelection(selected *daemon.ModelSelection) {
	m.ActiveSession.Model, m.ActiveSession.CyberAccess = selected.Model, selected.CyberAccess
	m.ActiveSession.Effort, m.ActiveSession.Tier, m.ActiveSession.Provider = selected.Effort, selected.Tier, selected.Provider
	m.Chat.applyModelSelection(selected)
	m.ActiveSession.Protocol = selected.Protocol
	m.ActiveSession.ETag = selected.ETag
	m.updateSession(*m.ActiveSession)
	if selected.DefaultETag != "" {
		m.Profiles.ETag = selected.DefaultETag
		profile := m.Profiles.Providers[selected.Provider]
		profile.Model = selected.Model
		if selected.Effort != "inherit" {
			profile.Effort = nil
			if selected.Effort != "" {
				profile.Effort = new(selected.Effort)
			}
		}
		if m.Profiles.Providers != nil {
			m.Profiles.Providers[selected.Provider] = profile
		}
	}
	m.ModelPicker.SettleSelection("")
	if m.State == AppStateModelPicker {
		m.State = AppStateChat
	}
	m.ClearNotices()
}

func (m *Workspace) handleCommandExecutedMsg(msg commandExecutedMsg) tea.Cmd {
	if !m.matchesCommandResult(msg) {
		return nil
	}
	m.recordModelsETag(msg.ModelsETag)
	m.ClearNotices()
	if msg.Err != nil {
		return m.handleCommandError(msg)
	}
	if msg.Name == "/effort" && !msg.EffortChanged && m.State == AppStateChat {
		m.Chat.openCommandEffort(msg, m.Profiles)
		return nil
	}
	if msg.Name == "/tier" && !msg.TierChanged && m.State == AppStateChat && msg.TierResult != nil && len(msg.TierResult.Available) > 0 {
		m.openTierFromCommand(msg.TierResult)
		return nil
	}
	if msg.Page != nil && m.State == AppStateChat && m.ActiveSession != nil {
		return m.openPageFromCommand(msg.Name, msg.Page)
	}
	m.AddNotice(msg.Message)
	m.applyCommandSessionUpdates(msg)
	return nil
}

func (m *Workspace) handleCommandError(msg commandExecutedMsg) tea.Cmd {
	if msg.Name == "/tier" && tierBusyError(msg.Err) {
		m.Chat.AddError("Change tier only while the session is idle.")
		return nil
	}
	m.AddError(chrome.OperationError(msg.Err, "Command error: ", msg.Name+" may have run. Check its result before running it again."))
	return m.refusedConfigurationCmd(msg.Err)
}

func (m *Workspace) openTierFromCommand(result *daemon.TierResult) {
	idle := m.Chat.Status.Idle
	if m.Chat.connecting() {
		idle = m.ActiveSession.Status.Idle
	}
	if !idle {
		m.Chat.AddError("Change tier only while the session is idle.")
		return
	}
	m.Chat.openCommandTier(result)
}

func tierBusyError(err error) bool {
	apiErr, ok := errors.AsType[*daemon.APIError](err)
	return ok && apiErr.Code == "session_busy"
}

func (m *Workspace) matchesCommandResult(msg commandExecutedMsg) bool {
	if msg.Gen != m.CommandGen {
		return false
	}
	return msg.SessionID == "" || (m.ActiveSession != nil && msg.SessionID == m.ActiveSession.ID)
}

func (m *Workspace) recordModelsETag(etag string) {
	if etag == "" {
		return
	}
	if m.SettingsETags == nil {
		m.SettingsETags = map[string]string{}
	}
	m.SettingsETags["models"] = etag
}

func (m *Workspace) openPageFromCommand(name string, doc *PageDocument) tea.Cmd {
	m.PageView = page.NewWithDocument(m.Conn, m.ActiveSession.ID, name, doc)
	m.PageView.SetSize(m.Width, m.Height)
	m.State = AppStatePageView
	return m.PageView.RefreshTickCmd()
}

func (m *Workspace) applyCommandSessionUpdates(msg commandExecutedMsg) {
	if m.ActiveSession == nil {
		return
	}
	m.Chat.applyCommandSessionChanges(msg, m.ActiveSession.Model)
	if msg.EffortChanged {
		m.ActiveSession.Effort = msg.Effort
		m.ActiveSession.ETag = msg.ETag
		m.updateSession(*m.ActiveSession)
	}
	if msg.WindowChanged {
		m.ActiveSession.ContextWindow = msg.ContextWindow
		if msg.ETag != "" {
			m.ActiveSession.ETag = msg.ETag
		}
		m.updateSession(*m.ActiveSession)
	}
	if msg.TierChanged {
		m.ActiveSession.Tier = msg.Tier
		if msg.ETag != "" {
			m.ActiveSession.ETag = msg.ETag
		}
		m.updateSession(*m.ActiveSession)
	}
	if msg.LiveOutputSet && msg.ETag != "" {
		m.ActiveSession.ETag = msg.ETag
		m.updateSession(*m.ActiveSession)
	}
}

func (m *Workspace) handleProfilesLoadedMsg(msg profilesLoadedMsg) tea.Cmd {
	if msg.Gen != m.ProfileGen {
		return nil
	}
	m.ClearNotices()
	if msg.Err != nil {
		m.AddError("Could not load providers: " + msg.Err.Error())
	} else {
		m.Profiles = msg.Profiles
		notice := msg.Provider + " selected for new sessions"
		if m.ActiveSession != nil {
			notice += "; use /model to switch this session from " + m.ActiveSession.Provider
		}
		m.AddNotice(notice)
	}
	if m.StandaloneLogin {
		return tea.Quit
	}
	if msg.Err == nil && m.ActiveSession == nil && len(m.Sessions) == 0 {
		return m.newSessionCmd()
	}
	if m.ActiveSession == nil {
		m.State = AppStateSessionPicker
		m.updateSessionPickerItems()
		return nil
	}
	return m.returnToChat()
}

func (m *Workspace) loadProfilesCmd(provider string, gen int) tea.Cmd {
	conn := m.Conn
	return func() tea.Msg {
		p, err := daemon.ProviderProfiles(context.Background(), conn)
		return profilesLoadedMsg{Profiles: p, Provider: provider, Err: err, Gen: gen}
	}
}

func (m *Workspace) loadCommandCatalogCmd(gen int) tea.Cmd {
	conn, hasSession := m.Conn, m.ActiveSession != nil
	var sessionID string
	if hasSession {
		sessionID = m.ActiveSession.ID
	}
	return func() tea.Msg {
		if conn == nil || !hasSession {
			return commandCatalogLoadedMsg{Gen: gen}
		}

		cmds, err := daemon.ListSessionCommands(context.Background(), conn, sessionID)
		return commandCatalogLoadedMsg{Commands: cmds, Err: err, Gen: gen}
	}
}

// saveCapsCmd saves a model's cap change against the models settings as this
// app last read them.
func (m *Workspace) saveCapsCmd(msg modelpicker.CapsMsg) tea.Cmd {
	conn, caps := m.Conn, msg.Caps
	caps.ETag = m.SettingsETags["models"]
	return func() tea.Msg {
		etag, err := daemon.SetModelCaps(context.Background(), conn, caps)
		return modelpicker.CapsSavedMsg{Generation: msg.Generation, ETag: etag, Err: err}
	}
}

func (m *Workspace) changeModelCmd(model, provider, effort string, gen int) tea.Cmd {
	return m.changeModelAccessCmd(model, provider, effort, nil, false, gen)
}

func (m *Workspace) changeModelAccessCmd(model, provider, effort string, access *string, makeDefault bool, gen int) tea.Cmd {
	conn, hasSession := m.Conn, m.ActiveSession != nil
	var sessionID, currentProvider, etag string
	if hasSession {
		sessionID, currentProvider, etag = m.ActiveSession.ID, m.ActiveSession.Provider, m.ActiveSession.ETag
	}
	providersETag := m.Profiles.ETag
	profiles := maps.Clone(m.Profiles.Providers)
	return func() tea.Msg {
		if conn == nil || !hasSession {
			return modelChangedMsg{Err: errors.New("no active session or connection"), SessionID: sessionID, Gen: gen}
		}

		if provider == "" {
			resolved, selected, resolveErr := daemon.ResolveSessionModel(config.Profiles{Active: currentProvider, Providers: profiles}, model)
			if resolveErr != nil {
				return modelChangedMsg{Err: resolveErr, SessionID: sessionID, Gen: gen}
			}
			provider, model = resolved, selected
		}
		selection, err := daemon.ChangeModel(context.Background(), conn, sessionID, daemon.ModelChangeRequest{Model: model, Provider: provider, Effort: effort, ETag: etag, DefaultETag: providersETag, MakeDefault: makeDefault, CyberAccess: access})
		if selection.Model == "" {
			return modelChangedMsg{Err: err, SessionID: sessionID, Gen: gen}
		}
		if profile, ok := profiles[selection.Provider]; ok {
			selection.Protocol = profile.Protocol
		}
		return modelChangedMsg{Selection: &selection, SessionID: sessionID, Gen: gen, Err: err}
	}
}

func (m *Workspace) executeCommandCmd(name, args string, gen int) tea.Cmd {
	var captured daemon.Session
	if m.ActiveSession != nil {
		captured = *m.ActiveSession
	}
	catalog := slices.Clone(m.CommandCatalog)
	conn, hasSession := m.Conn, m.ActiveSession != nil
	modelsETag := m.SettingsETags["models"]
	currentProfile := profilesForSession(m.Profiles, captured)
	var sessionID string
	if hasSession {
		sessionID = m.ActiveSession.ID
	}
	return func() tea.Msg {
		if conn == nil || !hasSession {
			return commandExecutedMsg{Name: name, Err: errors.New("no active session or connection"), Gen: gen}
		}

		res, acknowledgedModelsETag, err := invokeSessionCommand(conn, captured, currentProfile, catalog, modelsETag, sessionID, name, args)
		if err != nil {
			return commandExecutedMsg{Name: name, Err: err, Gen: gen}
		}
		return buildCommandExecutedMsg(name, args, sessionID, gen, res, acknowledgedModelsETag)
	}
}

func invokeSessionCommand(
	conn *daemon.Connection,
	snapshot daemon.Session,
	currentProfile config.Settings,
	catalog []daemon.SessionCommand,
	modelsETag, sessionID, name, args string,
) (daemon.CommandResult, string, error) {
	ctx := context.Background()
	var res daemon.CommandResult
	var err error
	switch name {
	case "/effort":
		var effort daemon.EffortResult
		if args == "" {
			effort, err = daemon.ReadEffort(ctx, conn, snapshot)
		} else {
			effort, err = daemon.SelectEffort(ctx, conn, snapshot, args)
		}
		res.Effort = &effort
	case "/tier":
		var tier daemon.TierResult
		if args == "" {
			tier, err = daemon.ReadTier(ctx, conn, snapshot)
		} else {
			tier, err = daemon.SelectTier(ctx, conn, snapshot, args)
		}
		res.Tier = &tier
		res.Message = tier.Message
	case "/compact-at":
		var compactAt daemon.CompactAtResult
		if strings.TrimSpace(args) == "" {
			compactAt, err = daemon.ReadCompactAt(ctx, conn, snapshot)
		} else {
			compactAt, err = daemon.SelectCompactAt(ctx, conn, snapshot, args)
		}
		res.CompactAt = &compactAt
		res.Message = compactAt.Message
	case "/live-output":
		var liveOutput daemon.LiveOutputResult
		if strings.TrimSpace(args) == "" {
			liveOutput, err = daemon.ReadLiveOutput(ctx, conn, snapshot)
		} else {
			liveOutput, err = daemon.SelectLiveOutput(ctx, conn, snapshot, args)
		}
		res.LiveOutput = &liveOutput
		res.Message = liveOutput.Message()
	case "/raise-cap":
		return executeRaiseCapCommand(ctx, conn, snapshot, currentProfile, modelsETag, args)
	case "/reload":
		target := strings.TrimSpace(args)
		if target == "" {
			target = "both"
		}
		if target == "personas" {
			var reloaded daemon.PersonaReloadResult
			reloaded, err = daemon.ReloadPersonas(ctx, conn, snapshot.Workspace)
			res.Message = reloaded.Message()
			break
		}
		var reloaded daemon.SessionReloadResult
		reloaded, err = daemon.ReloadSession(ctx, conn, sessionID, daemon.ReloadRequest{Target: target})
		res.Message = reloaded.Message()
	case "/kernel":
		res.Message, err = executeKernelCommand(ctx, conn, sessionID, args)
	case "/compact":
		var compacted daemon.CompactionResult
		compacted, err = daemon.CompactSession(ctx, conn, sessionID, strings.TrimSpace(args))
		res.Message = compacted.Message()
	default:
		res, err = executeCatalogCommand(ctx, conn, snapshot, catalog, name, args)
	}
	return res, "", err
}

func executeRaiseCapCommand(
	ctx context.Context,
	conn *daemon.Connection,
	snapshot daemon.Session,
	currentProfile config.Settings,
	modelsETag, args string,
) (daemon.CommandResult, string, error) {
	enabled := true
	switch strings.TrimSpace(args) {
	case "", "on", "true":
	case "off", "false":
		enabled = false
	default:
		return daemon.CommandResult{}, "", errors.New("use /raise-cap [on|off]")
	}
	models, err := daemon.ListProfileModels(ctx, conn, currentProfile)
	if err != nil {
		return daemon.CommandResult{}, "", err
	}
	listed := ""
	for _, model := range models {
		if model.ID == snapshot.Model {
			listed = model.ID
			break
		}
	}
	acknowledgedModelsETag, err := daemon.SetModelContextCap(ctx, conn, daemon.ModelContextCapRequest{Model: listed, ETag: modelsETag, Enabled: enabled})
	return daemon.CommandResult{Message: "Context cap preference saved."}, acknowledgedModelsETag, err
}

func executeKernelCommand(ctx context.Context, conn *daemon.Connection, sessionID, args string) (string, error) {
	switch strings.TrimSpace(args) {
	case "", "upgrade":
		upgraded, err := daemon.UpgradeKernel(ctx, conn, sessionID)
		return upgraded.Message(), err
	case "restart":
		restarted, err := daemon.RestartKernel(ctx, conn, sessionID)
		return restarted.Message(), err
	default:
		return "", errors.New("use /kernel [upgrade|restart]")
	}
}

func executeCatalogCommand(
	ctx context.Context,
	conn *daemon.Connection,
	snapshot daemon.Session,
	catalog []daemon.SessionCommand,
	name, args string,
) (daemon.CommandResult, error) {
	// A name can carry a read and a change; typed text picks the one
	// that takes arguments.
	index := slices.IndexFunc(catalog, func(item daemon.SessionCommand) bool {
		return item.Name == name && args != "" && len(item.Arguments) > 0
	})
	if index < 0 {
		index = slices.IndexFunc(catalog, func(item daemon.SessionCommand) bool { return item.Name == name })
	}
	if index < 0 {
		return daemon.CommandResult{}, fmt.Errorf("command %s is not in the loaded catalog", name)
	}
	command := catalog[index]
	arguments, err := daemon.ParseCommandArguments(command, args)
	if err != nil {
		return daemon.CommandResult{}, err
	}
	return daemon.InvokeDeclaredCommand(ctx, conn, snapshot, command, arguments)
}

func buildCommandExecutedMsg(name, args, sessionID string, gen int, res daemon.CommandResult, acknowledgedModelsETag string) commandExecutedMsg {
	msg := name + " done"
	var newEffort, newTier string
	switch {
	case res.Effort != nil:
		if args == "" {
			return commandExecutedMsg{Name: name, Available: res.Effort.Available, DefaultEffort: res.Effort.DefaultEffort, DefaultEffortSource: res.Effort.DefaultEffortSource, SessionID: sessionID, Gen: gen}
		}
		newEffort = res.Effort.Effort
		if res.Effort.Message != "" {
			msg = res.Effort.Message
		}
	case res.Tier != nil:
		if args == "" {
			return commandExecutedMsg{Name: name, TierResult: res.Tier, SessionID: sessionID, Gen: gen}
		}
		newTier = res.Tier.Session
		if res.Tier.Message != "" {
			msg = res.Tier.Message
		}
	case res.Message != "":
		msg = res.Message
	}
	var contextWindow *int64
	if res.CompactAt != nil {
		contextWindow = res.CompactAt.ContextWindow
	}
	return commandExecutedMsg{
		Name:          name,
		Message:       msg,
		Page:          res.Page,
		Effort:        newEffort,
		ContextWindow: contextWindow,
		ModelsETag:    acknowledgedModelsETag,
		ETag:          commandResultETag(res),
		EffortChanged: res.Effort != nil,
		Tier:          newTier,
		TierChanged:   res.Tier != nil && strings.TrimSpace(args) != "",
		WindowChanged: res.CompactAt != nil && strings.TrimSpace(args) != "",
		LiveOutputSet: res.LiveOutput != nil && strings.TrimSpace(args) != "",
		SessionID:     sessionID,
		Gen:           gen,
	}
}

func commandResultETag(res daemon.CommandResult) string {
	switch {
	case res.Effort != nil:
		return res.Effort.ETag
	case res.CompactAt != nil:
		return res.CompactAt.ETag
	case res.LiveOutput != nil:
		return res.LiveOutput.ETag
	case res.Tier != nil:
		return res.Tier.ETag
	}
	return ""
}

func profilesForSession(profiles config.Profiles, session daemon.Session) config.Settings {
	profile := profiles.Providers[session.Provider]
	profile.ProfileName = session.Provider
	return profile
}

func (m *Workspace) handleCommandInvocation(msg tea.Msg) (tea.Cmd, bool) {
	cmdMsg, ok := msg.(ChatExecuteCommandMsg)
	if !ok {
		return nil, false
	}
	if slices.ContainsFunc(m.CommandCatalog, func(command daemon.SessionCommand) bool {
		return command.Name == cmdMsg.Name && command.Delivery == "input"
	}) {
		var commands []tea.Cmd
		m.Chat.handleSubmittedCommand(strings.TrimSpace(cmdMsg.Name+" "+cmdMsg.Args), &commands)
		return tea.Batch(commands...), true
	}
	if cmd, handled := m.handleBuiltInCommand(cmdMsg); handled {
		return cmd, true
	}
	m.CommandGen++
	return m.executeCommandCmd(cmdMsg.Name, cmdMsg.Args, m.CommandGen), true
}

func (m *Workspace) handleBuiltInCommand(msg ChatExecuteCommandMsg) (tea.Cmd, bool) {
	switch msg.Name {
	case "/login", "/accounts":
		return m.openLogin(msg.Args), true
	case "/model":
		if msg.Args != "" {
			m.ModelGen++
			return m.changeModelCmd(msg.Args, "", "", m.ModelGen), true
		}
		return m.openModelPicker(), true
	case "/work", "/paperclips":
		return m.invokeWorkPageCommand(msg.Name, msg.Args), true
	case "/link":
		return m.invokeLinkCommand(msg.Args), true
	case "/cd":
		return m.invokeCDCommand(msg.Args), true
	case "/new":
		return m.newSessionCmd(), true
	case "/agents":
		return func() tea.Msg { return ChatOpenAgentsMsg{} }, true
	case "/persona":
		return m.invokePersonaCommand(), true
	case "/wrapped":
		return m.invokeWrappedCommand(msg.Args), true
	}
	return m.handleBuiltInScreenCommand(msg.Name)
}

func (m *Workspace) handleBuiltInScreenCommand(name string) (tea.Cmd, bool) {
	switch name {
	case "/personas":
		return m.openPersonasPage(), true
	case "/sessions", "/a":
		return m.openSessions(), true
	case "/extensions", "/plugins":
		return m.openExtensionPicker(), true
	case "/settings":
		return m.openSettings(), true
	case "/config":
		return m.openConfigPage(), true
	case "/tree":
		return m.openTreePicker(false), true
	case "/fork":
		return m.openTreePicker(true), true
	case "/quota":
		return m.openQuota(), true
	case "/usage":
		return m.openUsage(), true
	case "/stats":
		return m.openStats(0), true
	case "/context":
		return m.openContextInspector(), true
	}
	return nil, false
}

func (m *Workspace) invokePersonaCommand() tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	idle := m.Chat.Status.Idle
	if m.Chat.connecting() {
		idle = m.ActiveSession.Status.Idle
	}
	if idle {
		return m.openSessionPersonaPicker()
	}
	m.Chat.AddError("Change persona only while the session is idle.")
	return nil
}

func (m *Workspace) invokeWorkPageCommand(name, args string) tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	if strings.TrimSpace(args) == "" {
		return func() tea.Msg { return ChatOpenPageMsg{Command: name} }
	}
	m.PageView = page.New(m.Conn, m.ActiveSession.ID, name)
	m.PageView.SetSize(m.Width, m.Height)
	m.State = AppStatePageView
	return m.PageView.ShortcutCmd(args)
}

func (m *Workspace) invokeLinkCommand(args string) tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	action, target, _ := strings.Cut(strings.TrimSpace(args), " ")
	if action == "add" && strings.TrimSpace(target) != "" {
		snapshot := *m.ActiveSession
		conn := m.Conn
		m.PageView = page.New(conn, snapshot.ID, "/links")
		m.PageView.SetSize(m.Width, m.Height)
		m.State = AppStatePageView
		return m.PageView.PrepareLinkMergeCmd(snapshot, strings.TrimSpace(target))
	}
	return func() tea.Msg { return ChatOpenPageMsg{Command: "/links"} }
}

func (m *Workspace) invokeCDCommand(args string) tea.Cmd {
	if m.ActiveSession != nil && m.ActiveSession.MovePending != nil {
		return m.reopenChecklist(m.ActiveSession.ID)
	}
	if args == "" || m.ActiveSession == nil {
		return m.openFolderPicker(nil)
	}
	if target, remote := cdTarget(m.ActiveSession.Workspace, args); remote {
		return m.askCD(target, nil)
	}
	return folder.Move(folder.FromDaemon(m.Conn, m.sessionCondition), m.ActiveSession.ID, m.ActiveSession.Workspace, args, nil)
}

func settingsServiceMessage(service settings.Service) tea.Msg {
	switch service {
	case settings.MCP:
		return extensions.OpenCapabilityMsg{Kind: "mcp"}
	case settings.Discord:
		return discord.OpenMsg{}
	case settings.Webhooks:
		return webhooks.OpenMsg{}
	case settings.WebSearch:
		return ChatOpenPageMsg{Command: "/web-search"}
	}
	return nil
}

func (m *Workspace) openSettings() tea.Cmd {
	m.settingsReturn = m.State
	m.Settings = settings.NewIndex(m.ActiveSession != nil)
	m.Settings.SetSize(m.Width, m.Height)
	m.State = AppStateSettings
	m.settingsPath = []AppState{AppStateSettings}
	return m.Settings.LoadPanes(m.Conn, m.ActiveSession != nil)
}

func (m *Workspace) openToolAccount(owner string) tea.Cmd {
	return m.openLoginFor("", settings.ToolSignIns, owner)
}

func (m *Workspace) openSettingsDestination(dest settings.Destination) tea.Cmd {
	owner, isPane := strings.CutPrefix(string(dest), "extension/")
	fromPicker := m.State == AppStateExtensionPicker && m.ExtensionPicker.OpenedFromSettings() && isPane
	if m.State != AppStateSettings && !fromPicker {
		return nil
	}
	switch dest {
	case settings.Providers:
		return m.openLoginFor("", dest, "")
	case settings.ExtensionDirectory:
		m.Settings.ToggleDirectory(m.ActiveSession != nil)
		return nil
	case settings.ChatDisplay, settings.TerminalDisplay, settings.ExtensionFields:
		return m.openConfigPageFor(dest, nil)
	case settings.ManageExtensions:
		_, cmd := m.Receive(extensions.OpenPickerMsg{})
		return cmd
	case settings.ToolSignIns:
		return nil
	default:
		if !isPane {
			return nil
		}
		return m.openExtensionPane(owner)
	}
}

func (m *Workspace) openExtensionPane(owner string) tea.Cmd {
	pane := m.Settings.PaneFor(owner)
	if pane == nil {
		return nil
	}
	if pane.HasAccount && !pane.HasFields && pane.Service == "" {
		return m.openToolAccount(pane.Owner)
	}
	if pane.HasFields || pane.HasAccount {
		return m.openConfigPageFor(settings.ExtensionFields, pane)
	}
	_, cmd := m.Receive(settingsServiceMessage(pane.Service))
	return cmd
}

// Keep the index and its child screens mounted. Nested destinations such as
// extensions → Discord return to the picker that opened them.
func (m *Workspace) restoreSettings() bool {
	n := len(m.settingsPath)
	if n < 2 || m.settingsPath[n-1] != m.State {
		return false
	}
	m.State = m.settingsPath[n-2]
	m.settingsPath = m.settingsPath[:n-1]
	return true
}

func (m *Workspace) handlePreferences(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case settingsLoadedMsg:
		m.handleSettingsLoaded(msg)
		return nil, true
	case uiSavedMsg:
		return m.handleUISaved(msg), true
	case sessionlist.PreferenceMsg:
		return m.handleSessionPreference(msg), true
	}
	return nil, false
}

func (m *Workspace) handleSettingsLoaded(msg settingsLoadedMsg) {
	if msg.Gen != m.SettingsGen {
		return
	}
	if msg.Err != nil {
		m.Chat.AddError(m.SessionPicker.SettingsFailed(msg.Err))
		return
	}
	m.Profiles = msg.Settings.Profiles
	m.SettingsETags = msg.Settings.ETags
	m.ApplyUI(msg.Settings.UI)
}

func (m *Workspace) handleUISaved(msg uiSavedMsg) tea.Cmd {
	if msg.Open {
		return m.handleOpenRecorded(msg)
	}
	// One save runs at a time, so this answer always ends it.
	m.UISaving = false
	m.SessionPicker.FinishPreferenceSave(nil)
	if msg.Session == "" && msg.Gen != m.SettingsGen {
		// The settings read an invalidation asked for waited on this save.
		return m.loadSettingsCmd(m.SettingsGen)
	}
	if msg.Err != nil {
		text := msg.Err.Error()
		if msg.Action != "" {
			text = chrome.OperationError(msg.Err, "Could not "+msg.Action+" the session: ", text)
		}
		m.Chat.AddError(text)
		m.SessionPicker.FinishPreferenceSave(&text)
		return nil
	}
	m.SessionPicker.FinishPreferenceSave(new(""))
	m.ApplyUI(msg.Prefs)
	if msg.Session == "" || !m.listingSessions {
		return nil
	}
	// The listing in flight predates the save and would undo it.
	m.SessionGen++
	return m.loadSessionsCmd(m.SessionGen)
}

func (m *Workspace) handleOpenRecorded(msg uiSavedMsg) tea.Cmd {
	if msg.Err != nil {
		m.Chat.AddError(msg.Err.Error())
		if _, uncertain := errors.AsType[*daemon.UncertainOutcomeError](msg.Err); uncertain {
			return nil
		}
	} else {
		m.ApplyUI(msg.Prefs)
	}
	return m.refreshSettingsCmd()
}

func (m *Workspace) handleSessionPreference(msg sessionlist.PreferenceMsg) tea.Cmd {
	if m.UISaving {
		m.SessionPicker.FinishPreferenceSave(nil)
		return nil
	}
	m.UISaving = true
	m.SettingsGen++
	m.SessionGen++
	patch := daemon.UIPreferencesPatch{ETag: msg.ETag}
	switch msg.Field {
	case "pinned":
		patch.Pinned = &msg.Value
	case "archived":
		patch.Archived = &msg.Value
	}
	return m.patchUICmd(msg.ID, patch, m.SettingsGen)
}

// ApplyUI takes acknowledged shared preferences from the daemon.
func (m *Workspace) ApplyUI(prefs daemon.UIPreferences) {
	nameChanged := prefs.ETag != "" && m.UI.AssistantName != prefs.AssistantName
	if len(prefs.SessionETags) != 0 || len(prefs.Opens) != 0 {
		m.SessionGen++ // Earlier listings predate these acknowledged session facts.
	}
	if prefs.ETag != "" {
		if m.UI.AssistantName != prefs.AssistantName {
			m.UI.AssistantName = prefs.AssistantName
		}
		m.UI.Thinking, m.UI.Tools, m.UI.ETag = prefs.Thinking, prefs.Tools, prefs.ETag
		m.UI.LiveOutput = prefs.LiveOutput
		if prefs.DismissedNotices != nil {
			m.UI.DismissedNotices = slices.Clone(prefs.DismissedNotices)
		}
	}
	for i := range m.Sessions {
		m.Sessions[i] = applySessionPreferences(m.Sessions[i], prefs)
	}
	if m.ActiveSession != nil {
		captured := applySessionPreferences(*m.ActiveSession, prefs)
		m.ActiveSession = &captured
	}
	m.updateSessionPickerItems()
	m.Chat.applyDisplayPreferences(m.UI, nameChanged)
	m.SessionPicker.ApplyDisplayPreferences(m.UI)
}

func applySessionPreferences(session daemon.Session, prefs daemon.UIPreferences) daemon.Session {
	if etag, updated := prefs.SessionETags[session.ID]; updated {
		session.ETag = etag
		session.Pinned = slices.Contains(prefs.Pinned, session.ID)
		session.Archived = slices.Contains(prefs.Archived, session.ID)
	}
	if opens, updated := prefs.Opens[session.ID]; updated {
		session.Opens = opens
	}
	return session
}

func (m *Workspace) refreshSettingsCmd() tea.Cmd {
	if m.UISaving {
		return nil
	}
	m.SettingsGen++
	return m.loadSettingsCmd(m.SettingsGen)
}

func (m *Workspace) loadSettingsCmd(gen int) tea.Cmd {
	if m.UISaving {
		return nil
	}
	conn := m.Conn
	return func() tea.Msg {
		settings, err := daemon.GetSettings(context.Background(), conn)
		return settingsLoadedMsg{Settings: settings, Gen: gen, Err: err}
	}
}

// sessionAction is what a session's patch does, for a failure to name.
func sessionAction(patch daemon.UIPreferencesPatch) string {
	switch {
	case patch.Archived != nil && *patch.Archived:
		return "archive"
	case patch.Archived != nil:
		return "restore"
	case patch.Pinned != nil && *patch.Pinned:
		return "pin"
	case patch.Pinned != nil:
		return "unpin"
	}
	return ""
}

func (m *Workspace) patchUICmd(session string, patch daemon.UIPreferencesPatch, gen int) tea.Cmd {
	conn := m.Conn
	if session == "" {
		patch.ETag = m.UI.ETag
	}
	if patch.Thinking != nil {
		patch.Thinking = new(*patch.Thinking)
	}
	if patch.Tools != nil {
		patch.Tools = new(*patch.Tools)
	}
	if patch.Pinned != nil {
		patch.Pinned = new(*patch.Pinned)
	}
	if patch.Archived != nil {
		patch.Archived = new(*patch.Archived)
	}
	return func() tea.Msg {
		var prefs daemon.UIPreferences
		var err error
		if session == "" {
			prefs, err = daemon.PatchUI(context.Background(), conn, patch)
		} else {
			prefs, err = daemon.PatchSessionUI(context.Background(), conn, session, patch)
		}
		return uiSavedMsg{Prefs: prefs, Gen: gen, Session: session, Action: sessionAction(patch), Err: err}
	}
}

func (m *Workspace) recordOpenCmd(session string) tea.Cmd {
	conn := m.Conn
	return func() tea.Msg {
		prefs, err := daemon.RecordOpen(context.Background(), conn, session)
		return uiSavedMsg{Prefs: prefs, Open: true, Err: err}
	}
}

// termsLoadedMsg carries the daemon's sign-ins, for their terms warnings.
type termsLoadedMsg struct {
	err     error
	signIns []daemon.SignIn
}

// termsSeenMsg says the terms warning id was answered with a message sent.
type termsSeenMsg struct{ ID string }

// termsSavedMsg is the daemon's answer to saving a dismissed warning.
type termsSavedMsg struct {
	prefs daemon.UIPreferences
	err   error
}

func (m *Workspace) loadTermsCmd() tea.Cmd {
	conn := m.Conn
	if conn == nil {
		return nil
	}
	return func() tea.Msg {
		listed, err := daemon.SignInList(context.Background(), conn)
		return termsLoadedMsg{signIns: listed.Logins, err: err}
	}
}

func (m *Workspace) handleTerms(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case termsLoadedMsg:
		// Without the list no warning shows until a login screen reads it.
		if msg.err == nil {
			m.signIns = msg.signIns
		}
		return nil, true
	case termsSeenMsg:
		if !slices.Contains(m.UI.DismissedNotices, msg.ID) {
			m.UI.DismissedNotices = append(slices.Clip(m.UI.DismissedNotices), msg.ID)
		}
		conn, id := m.Conn, msg.ID
		return func() tea.Msg {
			prefs, err := daemon.DismissNotice(context.Background(), conn, id)
			return termsSavedMsg{prefs: prefs, err: err}
		}, true
	case termsSavedMsg:
		if msg.err != nil {
			m.AddError("Could not save that the terms warning was seen: " + msg.err.Error())
			return nil, true
		}
		m.ApplyUI(msg.prefs)
		return nil, true
	}
	return nil, false
}

// termsFor is the terms warning a message on profile still owes: the one its
// sign-in carries, while the profile has no API key of its own and the
// warning was never dismissed.
func (m *Workspace) termsFor(profile string) *daemon.Terms {
	settings, known := m.Profiles.Providers[cmp.Or(profile, m.Profiles.Active)]
	if !known || settings.HasKey {
		return nil
	}
	i := slices.IndexFunc(m.signIns, func(s daemon.SignIn) bool { return s.Provider == settings.Extension })
	if i < 0 {
		return nil
	}
	terms := m.signIns[i].Terms
	if terms == nil || slices.Contains(m.UI.DismissedNotices, terms.ID) {
		return nil
	}
	return terms
}

// Sign-in startup can finish after its screen closes. Cleanup must still run;
// credential mutation outcomes remain visible without selecting a stale flow.
func (m *Workspace) handleLoginOutcome(msg tea.Msg) (bool, tea.Cmd) {
	if accounts.IsSignInReply(msg) {
		var cmd tea.Cmd
		m.Login, cmd = m.Login.Update(msg)
		return true, cmd
	}
	notice, errText, handled := m.Login.StaleOutcome(msg, m.State == AppStateLogin)
	if !handled {
		return false, nil
	}
	if errText != "" {
		m.AddError(errText)
	} else if notice != "" {
		m.AddNotice(notice)
	}
	return true, nil
}

// The greeting asks again this often while the daemon counts the year, and
// gives up after this many tries.
const (
	greetingPollEvery = 5 * time.Second
	greetingPollLimit = 120
)

// wrappedGreeting is the startup check for a year's wrapped nobody has seen.
type wrappedGreeting struct {
	gen, polls int
	// start is the screen the client opened on, and takeover whether the
	// greeting may still open the player over it: not once the player was
	// skipped.
	start    AppState
	takeover bool
	// progress is how far the daemon had got at the last answer; a change
	// gives the greeting its tries back.
	progress *daemon.WrappedProgress
}

type (
	wrappedGreetingMsg struct {
		Err   error
		State daemon.WrappedState
		Gen   int
	}
	wrappedGreetingPollMsg struct{ Gen int }
)

// greetWrapped asks the daemon at startup whether this year's wrapped waits to
// be shown. A daemon without stats has no wrapped, and says nothing.
func (m *Workspace) greetWrapped() tea.Cmd {
	if m.StandaloneLogin || !daemon.StatsSupported(m.Conn) {
		return nil
	}
	m.greeting = wrappedGreeting{
		gen:      screenstate.NextGeneration(),
		start:    m.State,
		takeover: !m.nested && (m.State == AppStateChat || m.State == AppStateSessionPicker),
	}
	return m.readGreeting()
}

func (m *Workspace) readGreeting() tea.Cmd {
	conn, gen := m.Conn, m.greeting.gen
	return func() tea.Msg {
		state, err := daemon.GetWrapped(context.Background(), conn, time.Now().Year(), statsscreen.ClockOffset())
		return wrappedGreetingMsg{State: state, Err: err, Gen: gen}
	}
}

func (m *Workspace) handleWrappedGreeting(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case wrappedGreetingMsg:
		if msg.Gen != m.greeting.gen {
			return nil, true
		}
		return m.greeted(msg), true
	case wrappedGreetingPollMsg:
		if msg.Gen != m.greeting.gen {
			return nil, true
		}
		return m.readGreeting(), true
	}
	return nil, false
}

// greeted opens the player on a year nobody has seen while the screen the
// client started on is untouched: its story, or the card that waits for a
// first count. A year still being counted is otherwise asked for again
// quietly, and a ready one on a touched screen gets a notice instead.
func (m *Workspace) greeted(msg wrappedGreetingMsg) tea.Cmd {
	state := msg.State
	switch {
	case msg.Err != nil || !state.Available || state.Seen || state.Status == daemon.WrappedFailed:
		return nil
	case m.untouchedStart() && (state.Report != nil || state.Status == daemon.WrappedComputing):
		return m.playWrapped(statsscreen.GreetingFor(m.Conn, state, m.Tick))
	case state.Report == nil:
		if !statsscreen.SameProgress(m.greeting.progress, state.Progress) {
			m.greeting.polls, m.greeting.progress = 0, state.Progress
		}
		if state.Status != daemon.WrappedComputing || m.greeting.polls >= greetingPollLimit {
			return nil
		}
		m.greeting.polls++
		gen := m.greeting.gen
		return m.Tick(greetingPollEvery, func(time.Time) tea.Msg { return wrappedGreetingPollMsg{Gen: gen} })
	}
	m.AddNotice(fmt.Sprintf("your %d wrapped is ready ✧ /wrapped", state.Year))
	return nil
}

// untouchedStart reports whether the greeting may still open over the screen
// the client started on: the same screen, with an empty draft.
func (m *Workspace) untouchedStart() bool {
	return m.greeting.takeover && m.State == m.greeting.start && (m.State != AppStateChat || m.Chat.currentDraft().text == "")
}

// closeRecap leaves /stats or /wrapped for the screen they were opened from.
// A greeting skipped before its year was ready goes on asking for it, to say
// so once it is.
func (m *Workspace) closeRecap() tea.Cmd {
	skipped := m.State == AppStateWrapped && m.Wrapped.Greeting() && !m.Wrapped.Played()
	m.State = m.recapReturn
	if !skipped {
		return nil
	}
	m.greeting.gen = screenstate.NextGeneration()
	m.greeting.takeover = false
	return m.readGreeting()
}

// wrappedYear is the year /wrapped replays: this one in December, when it is
// offered, and the one before until then.
func wrappedYear(now time.Time) int {
	if now.Month() == time.December {
		return now.Year()
	}
	return now.Year() - 1
}

// openStats opens /stats on a year, this one for 0.
func (m *Workspace) openStats(year int) tea.Cmd {
	if year == 0 {
		year = time.Now().Year()
	}
	m.rememberRecapReturn()
	m.Stats = statsscreen.New(m.Conn, year)
	return m.openScreen(AppStateStats, &m.Stats)
}

// openWrapped replays the year's wrapped, which also settles the greeting.
func (m *Workspace) openWrapped() tea.Cmd {
	return m.playWrapped(statsscreen.NewPlayer(m.Conn, wrappedYear(time.Now())))
}

// invokeWrappedCommand is /wrapped with an optional year: the year's wrapped,
// or the one /wrapped plays without one.
func (m *Workspace) invokeWrappedCommand(args string) tea.Cmd {
	args = strings.TrimSpace(args)
	if args == "" {
		return m.openWrapped()
	}
	year, err := strconv.Atoi(args)
	if err != nil || year < 2000 || year > 9999 {
		m.AddError("/wrapped takes a year, like /wrapped " + strconv.Itoa(wrappedYear(time.Now())) + ".")
		return nil
	}
	return m.playWrapped(statsscreen.NewPlayer(m.Conn, year))
}

func (m *Workspace) playWrapped(player statsscreen.Player) tea.Cmd {
	m.greeting.gen = screenstate.NextGeneration()
	m.rememberRecapReturn()
	m.Wrapped = player
	return m.openScreen(AppStateWrapped, &m.Wrapped)
}

// rememberRecapReturn keeps the screen /stats and /wrapped were opened from,
// and keeps it while one opens the other.
func (m *Workspace) rememberRecapReturn() {
	if m.State != AppStateStats && m.State != AppStateWrapped {
		m.recapReturn = m.State
	}
}
