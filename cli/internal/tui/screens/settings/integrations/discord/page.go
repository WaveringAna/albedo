// Package discord manages session Discord bots and their channels and direct messages.
package discord

import (
	"cmp"
	"context"
	"errors"
	"slices"
	"time"

	"albedo/cli/internal/terminalclient"
	"albedo/cli/internal/tui/screens/settings/forms"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
)

// Model is the Discord screen: every session's bot grouped by
// session with its live state, and for the open bot the channels it reads
// and the people who may DM it or give it instructions. Bots connect on their own time, so the
// screen polls while it is open.
type Model struct {
	widgets.ListView
	screenstate.PageStatus

	Conn   *daemon.Connection
	Form   *discordForm
	Person *discordPersonForm
	now    func() time.Time
	// editBot sends a bot's PATCH: daemon.EditDiscordBot outside tests.
	editBot   func(context.Context, *daemon.Connection, string, string, daemon.DiscordBotPatch) (daemon.DiscordBot, error)
	SessionID string
	// Open is the bot whose channels or DMs are shown; empty for the list.
	Open      string
	GuildsErr string
	// pollErr is the last failure a background refresh showed, so the next
	// good one can clear it.
	pollErr string
	// selected is the bot to put the cursor on once it is listed.
	selected string
	DMs      daemon.DiscordDMs
	confirm  chrome.Confirm
	Sessions []daemon.Session
	Bots     []daemon.DiscordBot
	// Guilds are the open bot's servers, read from the running bot;
	// GuildsErr says why they could not be, usually that it is offline.
	Guilds []daemon.DiscordGuild
	// inner is the open bot's channels or DMs, with its own filter.
	inner widgets.ListView
	Tab   discordTab
	// ticker tells this screen's poll ticks from an earlier one's.
	ticker int
	// Mounted reports the extension on globally; its API exists only then.
	Mounted bool
	// SessionOff reports the extension off for this session, whose agent
	// then cannot answer through its bot.
	SessionOff bool
	Loaded     bool
	// Missing reports a daemon without the extension at all.
	Missing bool
	// seen orders what the screen shows: the sequence of the newest load it
	// took, or of a saved bot it applied. A background load started before
	// either is older than the screen and is dropped.
	seen int
}

type discordTab int

const (
	discordChannels discordTab = iota
	discordDMs
)

type discordLoadedMsg struct {
	Err       error
	GuildsErr error
	DMs       *daemon.DiscordDMs
	Sessions  []daemon.Session
	Bots      []daemon.DiscordBot
	Guilds    []daemon.DiscordGuild
	Gen       int
	// Seq orders loads that share a generation, as background ones do.
	Seq        int
	Quiet      bool
	Mounted    bool
	SessionOff bool
	Missing    bool
}

type discordSavedMsg struct {
	Err error
	// Bot is the bot as the daemon answered a PATCH, shown before the reload.
	Bot *daemon.DiscordBot
	// Form is the edit form open when the change began.
	Form   *discordForm
	Notice string
	Gen    int
	Reload bool
}

type discordTickMsg struct{ ticker int }

type (
	DoneMsg struct{}
	OpenMsg struct{}
)

// discordPoll is how often an open screen refreshes bot state.
const discordPoll = 3 * time.Second

func New(conn *daemon.Connection, sessionID string) Model {
	return Model{
		Conn:       conn,
		SessionID:  sessionID,
		Mounted:    true,
		PageStatus: screenstate.NewPageStatus(true),
		ListView:   widgets.NewListView("find a bot"),
		inner:      widgets.NewListView("find a channel"),
		ticker:     screenstate.NextGeneration(),
		now:        time.Now,
		editBot:    daemon.EditDiscordBot,
	}
}

func (m *Model) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
	m.inner.SetListSize(width, height)
}

// Confirming reports a question waiting for enter or esc.
func (m *Model) Confirming() bool { return m.confirm.Asking() }

func (m *Model) Init() tea.Cmd {
	return tea.Batch(m.loadCmd(m.Generation, false), m.tick())
}

func (m *Model) tick() tea.Cmd {
	ticker := m.ticker
	return tea.Tick(discordPoll, func(time.Time) tea.Msg { return discordTickMsg{ticker} })
}

// loadCmd reads the bots, and the open bot's DMs and channels. A quiet
// load is a background refresh: it keeps the sessions it has and reads the
// channels again only while they are missing.
func (m *Model) loadCmd(gen int, quiet bool) tea.Cmd {
	conn, session, open := m.Conn, m.SessionID, m.Open
	wantGuilds := open != "" && (!quiet || m.Guilds == nil)
	seq := screenstate.NextGeneration()
	return func() tea.Msg {
		msg := discordLoadedMsg{Gen: gen, Seq: seq, Quiet: quiet, Mounted: true}
		if conn == nil {
			msg.Err = errors.New("daemon connection unavailable")
			return msg
		}
		ctx := context.Background()
		if !loadDiscordExtensionState(ctx, conn, session, &msg) {
			return msg
		}
		if !quiet {
			msg.Sessions, msg.Err = fetchDiscordSessions(ctx, conn, session)
			if msg.Err != nil {
				return msg
			}
		}
		if msg.Bots, msg.Err = daemon.ListDiscordBots(ctx, conn); msg.Err != nil || open == "" {
			return msg
		}
		loadDiscordOpenBot(ctx, conn, open, wantGuilds, &msg)
		return msg
	}
}

func loadDiscordExtensionState(ctx context.Context, conn *daemon.Connection, session string, msg *discordLoadedMsg) bool {
	extensions, err := daemon.ListExtensions(ctx, conn, session)
	if err != nil {
		msg.Err = err
		return false
	}
	i := slices.IndexFunc(extensions, func(ext daemon.ExtensionSummary) bool { return ext.Name == "discord" })
	if i < 0 {
		msg.Missing, msg.Mounted = true, false
		return false
	}
	msg.Mounted, msg.SessionOff = extensions[i].GlobalEnabled, !extensions[i].Enabled
	return msg.Mounted
}

func fetchDiscordSessions(ctx context.Context, conn *daemon.Connection, currentSession string) ([]daemon.Session, error) {
	all, err := daemon.ListAllSessions(ctx, conn)
	if err != nil {
		return nil, err
	}
	ordered := make([]daemon.Session, 0, len(all))
	for _, item := range all {
		if item.ID == currentSession {
			ordered = slices.Insert(ordered, 0, item)
		} else {
			ordered = append(ordered, item)
		}
	}
	return ordered, nil
}

func loadDiscordOpenBot(ctx context.Context, conn *daemon.Connection, open string, wantGuilds bool, msg *discordLoadedMsg) {
	dms, err := daemon.GetDiscordDMs(ctx, conn, open)
	if err != nil {
		msg.Err = err
		return
	}
	msg.DMs = &dms
	if wantGuilds {
		msg.Guilds, msg.GuildsErr = daemon.ListDiscordGuilds(ctx, conn, open)
	}
}

// reload starts a load the user asked for, which waits for keys.
func (m *Model) reload() (Model, tea.Cmd) {
	m.Error, m.Notice, m.pollErr = "", "", ""
	m.Loading, m.Generation = true, screenstate.NextGeneration()
	return *m, m.loadCmd(m.Generation, false)
}

// begin runs one change and reports it with notice; reload reads everything
// again afterwards. A change that answers with the bot returns it, to show
// before the reload.
func (m *Model) begin(notice string, reload bool, change func(context.Context, *daemon.Connection) (*daemon.DiscordBot, error)) (Model, tea.Cmd) {
	m.Error, m.Notice, m.pollErr = "", "", ""
	m.Saving = true
	m.Generation = screenstate.NextGeneration()
	conn, gen, form := m.Conn, m.Generation, m.Form
	return *m, func() tea.Msg {
		if conn == nil {
			return discordSavedMsg{Gen: gen, Form: form, Err: errors.New("daemon connection unavailable")}
		}
		bot, err := change(context.Background(), conn)
		return discordSavedMsg{Gen: gen, Form: form, Bot: bot, Notice: notice, Reload: reload, Err: err}
	}
}

// edited is the bot a PATCH answered, for begin.
func edited(bot daemon.DiscordBot, err error) (*daemon.DiscordBot, error) {
	if err != nil {
		return nil, err
	}
	return &bot, nil
}

// done is a change that answers without the bot, for begin.
func done(err error) (*daemon.DiscordBot, error) { return nil, err }

func (m *Model) Update(msg tea.Msg) (Model, tea.Cmd) {
	switch msg := msg.(type) {
	case discordLoadedMsg:
		return m.loaded(msg), nil
	case discordSavedMsg:
		return m.handleSaved(msg)
	case discordTickMsg:
		return m.handleTick(msg)
	case tea.KeyPressMsg:
		return m.handleKey(msg)
	case tea.PasteMsg:
		return m.handlePaste(msg)
	}
	return *m, nil
}

func (m *Model) handleSaved(msg discordSavedMsg) (Model, tea.Cmd) {
	if msg.Gen != m.Generation {
		return *m, nil
	}
	m.Saving = false
	if msg.Err != nil {
		return m.handleSaveError(msg)
	}
	m.Form, m.Person, m.Notice = nil, nil, msg.Notice
	if msg.Bot != nil {
		m.apply(*msg.Bot)
	}
	if !msg.Reload {
		// A channel change is a configuration write and so moves the
		// bot's ETag: read the bots again quietly, keeping the channels
		// shown.
		return *m, m.loadCmd(m.Generation, true)
	}
	m.Loading, m.Generation = true, screenstate.NextGeneration()
	return *m, m.loadCmd(m.Generation, false)
}

func (m *Model) handleSaveError(msg discordSavedMsg) (Model, tea.Cmd) {
	m.Error = msg.Err.Error()
	if _, uncertain := errors.AsType[*daemon.UncertainOutcomeError](msg.Err); uncertain {
		return *m, nil
	}
	if chrome.RefusedConfiguration(msg.Err) {
		// Nothing was written: show the bot as it is now, and let the
		// form that saved, if it is still open, save again against it
		// with what was typed.
		m.Error = "The bot changed elsewhere; it now shows as it is. Nothing was overwritten."
		if m.Form != nil && m.Form == msg.Form && m.Form.refusedSave() {
			m.Error = "The bot changed elsewhere; nothing was overwritten. Check the form and save again."
		}
	}
	// What was shown ahead of the daemon may be wrong now.
	m.Loading, m.Generation = true, screenstate.NextGeneration()
	return *m, m.loadCmd(m.Generation, false)
}

func (m *Model) handleTick(msg discordTickMsg) (Model, tea.Cmd) {
	if msg.ticker != m.ticker {
		return *m, nil
	}
	if m.Loading || m.Saving || !m.Loaded || !m.Mounted {
		return *m, m.tick()
	}
	return *m, tea.Batch(m.tick(), m.loadCmd(m.Generation, true))
}

func (m *Model) handlePaste(msg tea.PasteMsg) (Model, tea.Cmd) {
	var cmd tea.Cmd
	switch {
	case m.Saving:
	case m.Form != nil:
		_, cmd = m.Form.update(msg)
	case m.Person != nil:
		_, cmd = m.Person.update(msg)
	}
	return *m, cmd
}

// loaded takes a load's reply. A background refresh that fails shows its
// failure until one succeeds; one that succeeds never moves the cursor.
func (m *Model) loaded(msg discordLoadedMsg) Model {
	if msg.Gen != m.Generation || msg.Quiet && msg.Seq < m.seen {
		return *m
	}
	m.seen = max(m.seen, msg.Seq)
	if !m.settleLoaded(msg) {
		return *m
	}
	m.Loaded = true
	m.Mounted, m.SessionOff, m.Missing = msg.Mounted, msg.SessionOff, msg.Missing
	if msg.Sessions != nil {
		m.Sessions = msg.Sessions
	}
	m.setBots(msg.Bots)
	m.followForm()
	if m.selected != "" && slices.ContainsFunc(m.Bots, func(b daemon.DiscordBot) bool { return b.ID == m.selected }) {
		m.selectRow(m.selected)
		m.selected = ""
	}
	m.applyOpenBotLoad(msg)
	return *m
}

func (m *Model) settleLoaded(msg discordLoadedMsg) bool {
	if !msg.Quiet {
		return m.Settle(msg.Gen, msg.Err, &m.Loading)
	}
	if msg.Err != nil {
		m.Error, m.pollErr = msg.Err.Error(), msg.Err.Error()
		return false
	}
	if m.Error != "" && m.Error == m.pollErr {
		m.Error = ""
	}
	m.pollErr = ""
	return true
}

func (m *Model) applyOpenBotLoad(msg discordLoadedMsg) {
	if m.Open == "" {
		return
	}
	if _, ok := m.bot(m.Open); !ok {
		// Deleted elsewhere: back to the list.
		m.Open, m.Guilds, m.GuildsErr = "", nil, ""
		return
	}
	if msg.DMs != nil {
		m.DMs = *msg.DMs
	}
	switch {
	case msg.GuildsErr != nil:
		m.Guilds, m.GuildsErr = nil, msg.GuildsErr.Error()
	case msg.Guilds != nil:
		m.Guilds, m.GuildsErr = msg.Guilds, ""
	}
	m.setInner()
}

// followForm keeps the edit form on the bot's newest configuration. The
// ETag is the bot's configuration revision, so it moves only when a
// configuration write lands. The form then takes the new revision and the
// new values of the fields left as they were, unless a field typed in it was
// changed there too: it then keeps the older ETag, the daemon refuses the
// save, and nothing typed overwrites the change unseen. After that refusal
// the form moves onto the bot, keeps what was typed, and names the fields
// that collided.
func (m *Model) followForm() {
	if m.Form == nil || m.Form.Editing == nil {
		return
	}
	form := m.Form
	fresh, ok := m.bot(form.Editing.ID)
	if !ok {
		m.Form, m.Error = nil, "The bot was deleted elsewhere."
		return
	}
	if notice := form.followBot(fresh); notice != "" {
		m.Error = notice
	}
}

// apply shows the bot a PATCH answered with at once. A background load
// started before the answer is older and is dropped.
func (m *Model) apply(bot daemon.DiscordBot) {
	i := slices.IndexFunc(m.Bots, func(b daemon.DiscordBot) bool { return b.ID == bot.ID })
	if i < 0 {
		return
	}
	bots := slices.Clone(m.Bots)
	bots[i] = bot
	m.setBots(bots)
	m.seen = screenstate.NextGeneration()
}

// setBots lists the bots under the sessions they speak for, current first,
// keeping the cursor on its bot.
func (m *Model) setBots(bots []daemon.DiscordBot) {
	rank := func(id string) int {
		if i := slices.IndexFunc(m.Sessions, func(s daemon.Session) bool { return s.ID == id }); i >= 0 {
			return i
		}
		return len(m.Sessions)
	}
	bots = slices.Clone(bots)
	slices.SortStableFunc(bots, func(a, b daemon.DiscordBot) int { return cmp.Compare(rank(a.SessionID), rank(b.SessionID)) })
	m.Bots = bots
	rows := make([]widgets.ListRow, len(bots))
	for i, bot := range bots {
		rows[i] = m.botEntry(bot)
	}
	m.SetRows(rows)
}

// setInner lists the open bot's channels or DMs, keeping the cursor.
func (m *Model) setInner() {
	if m.Tab == discordDMs {
		m.inner.SetRows(m.dmEntries())
	} else {
		m.inner.SetRows(m.channelEntries())
	}
}

func (m *Model) bot(id string) (daemon.DiscordBot, bool) {
	i := slices.IndexFunc(m.Bots, func(b daemon.DiscordBot) bool { return b.ID == id })
	if i < 0 {
		return daemon.DiscordBot{}, false
	}
	return m.Bots[i], true
}

// current is the bot under the cursor, or the open one.
func (m *Model) current() (daemon.DiscordBot, bool) {
	if m.Open != "" {
		return m.bot(m.Open)
	}
	row, ok := m.HighlightedListRow()
	if !ok {
		return daemon.DiscordBot{}, false
	}
	return m.bot(row.Key)
}

// freeSessions are the sessions without a bot, in order, for a new one.
func (m *Model) freeSessions() forms.SessionChoice {
	var free []daemon.Session
	for _, s := range m.Sessions {
		if !slices.ContainsFunc(m.Bots, func(b daemon.DiscordBot) bool { return b.SessionID == s.ID }) {
			free = append(free, s)
		}
	}
	choice := forms.SessionChoice{Sessions: free, Current: m.SessionID}
	if len(free) > 0 {
		choice.Chosen = free[0].ID
	}
	return choice
}

// handleKey routes a key to the open part of the screen: a form, the
// question, the open bot, or the list.
func (m *Model) handleKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	key := msg.String()
	switch {
	case m.Form != nil:
		return m.formKey(msg)
	case m.Person != nil:
		return m.personKey(msg)
	case m.confirm.Asking():
		return m.confirmKey(msg)
	case (key == "esc" || key == "ctrl+c") && m.Open != "":
		m.Open, m.Guilds, m.GuildsErr, m.Error, m.Notice = "", nil, "", "", ""
		m.Generation = screenstate.NextGeneration() // a detail load in flight is stale now
		m.Loading = false
		return *m, nil
	case key == "esc" || key == "ctrl+c":
		return *m, func() tea.Msg { return DoneMsg{} }
	case m.Saving || m.Loading:
		return *m, nil
	case key == "ctrl+r":
		return m.reload()
	case !m.Loaded || !m.Mounted:
		return *m, nil
	case m.Open != "":
		return m.detailKey(msg)
	}
	return m.browseKey(msg)
}

func (m *Model) formKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	if msg.String() == "esc" {
		m.Form, m.Error = nil, ""
		return *m, nil
	}
	if m.Saving {
		return *m, nil
	}
	submit, cmd := m.Form.update(msg)
	if !submit {
		return *m, cmd
	}
	if m.Form.Editing == nil {
		request, err := m.Form.create()
		if err != nil {
			m.Error = err.Error()
			return *m, nil
		}
		note := "Added " + request.Name + ". Copy its invite link with ctrl+l, then choose its channels."
		return m.begin(note, true, func(ctx context.Context, conn *daemon.Connection) (*daemon.DiscordBot, error) {
			return edited(daemon.CreateDiscordBot(ctx, conn, request))
		})
	}
	patch, changed, err := m.Form.patch()
	switch {
	case err != nil:
		m.Error = err.Error()
		return *m, nil
	case !changed:
		m.Form = nil
		m.Error, m.Notice = "", "No changes made."
		return *m, nil
	}
	id, etag, name, edit := m.Form.Editing.ID, m.Form.Editing.ETag, m.Form.Value(discordFieldName), m.editBot
	return m.begin("Saved "+name+".", true, func(ctx context.Context, conn *daemon.Connection) (*daemon.DiscordBot, error) {
		return edited(edit(ctx, conn, id, etag, patch))
	})
}

func (m *Model) personKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	if msg.String() == "esc" {
		m.Person, m.Error = nil, ""
		return *m, nil
	}
	if m.Saving {
		return *m, nil
	}
	submit, cmd := m.Person.update(msg)
	if !submit {
		return *m, cmd
	}
	user, name, err := m.Person.person()
	if err != nil {
		m.Error = err.Error()
		return *m, nil
	}
	bot := m.Open
	return m.begin("They can DM the bot now.", true, func(ctx context.Context, conn *daemon.Connection) (*daemon.DiscordBot, error) {
		return done(daemon.SetDiscordPerson(ctx, conn, bot, user, name, daemon.DiscordAccess{DM: new(true)}))
	})
}

// confirmKey runs the change a question asked about on enter; esc cancels and
// every other key is ignored.
func (m *Model) confirmKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	if !m.confirm.Key(msg) {
		return *m, nil
	}
	what, target := m.confirm.What, m.confirm.Target
	m.confirm.Dismiss()
	switch what {
	case "delete":
		bot, ok := m.bot(target)
		if !ok {
			return *m, nil
		}
		m.Open = ""
		return m.begin("Deleted "+bot.Name+".", true, func(ctx context.Context, conn *daemon.Connection) (*daemon.DiscordBot, error) {
			return done(daemon.DeleteDiscordBot(ctx, conn, bot.ID, bot.ETag))
		})
	case "remove":
		bot := m.Open
		return m.begin("Removed. Their DMs will show up as requests again.", true, func(ctx context.Context, conn *daemon.Connection) (*daemon.DiscordBot, error) {
			return done(daemon.RemoveDiscordDM(ctx, conn, bot, target))
		})
	}
	return *m, nil
}

func (m *Model) browseKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	bot, selected := m.current()
	switch msg.String() {
	case "enter":
		if selected {
			return m.openBot(bot)
		}
	case "ctrl+o":
		choice := m.freeSessions()
		if len(choice.Sessions) == 0 {
			m.Error = "Every session already has a bot; delete one or start a new session."
			return *m, nil
		}
		m.Error, m.Notice = "", ""
		m.Form = newDiscordForm(nil, choice)
	case "ctrl+e":
		if selected {
			m.Error, m.Notice = "", ""
			m.Form = newDiscordForm(&bot, forms.SessionChoice{Sessions: m.Sessions, Current: m.SessionID})
		}
	case "ctrl+d", "ctrl+x":
		if selected {
			m.Error = ""
			m.confirm.Ask("delete", bot.ID, "delete", "The bot goes offline and forgets its channels and DM list. The Discord application stays. Delete "+bot.Name+"?")
		}
	case "ctrl+t":
		if selected {
			return m.toggleBot(bot)
		}
	case "ctrl+l":
		if selected {
			return m.copyInvite(bot)
		}
	default:
		cmd := m.UpdateList(msg)
		return *m, cmd
	}
	return *m, nil
}

// openBot shows a bot's channels, starting a load of them and its DMs.
func (m *Model) openBot(bot daemon.DiscordBot) (Model, tea.Cmd) {
	m.Open, m.Tab = bot.ID, discordChannels
	m.Guilds, m.GuildsErr, m.DMs = nil, "", daemon.DiscordDMs{}
	m.inner = widgets.NewListView("find a channel")
	m.inner.SetListSize(m.Width, m.Height)
	return m.reload()
}

// toggleBot turns a bot on or off now; off disconnects it from Discord.
func (m *Model) toggleBot(bot daemon.DiscordBot) (Model, tea.Cmd) {
	enabled := !bot.Enabled
	note := bot.Name + " is off; it left Discord and its messages stop."
	if enabled {
		note = bot.Name + " is on; it is connecting to Discord."
	}
	patch := daemon.DiscordBotPatch{Enabled: protocol.SetPatch(enabled)}
	edit := m.editBot
	return m.begin(note, true, func(ctx context.Context, conn *daemon.Connection) (*daemon.DiscordBot, error) {
		return edited(edit(ctx, conn, bot.ID, bot.ETag, patch))
	})
}

func (m *Model) copyInvite(bot daemon.DiscordBot) (Model, tea.Cmd) {
	if chrome.Text(bot.InviteURL) == "" {
		m.Error, m.Notice = "No invite link yet. It appears after the bot connects with a valid token.", ""
		return *m, nil
	}
	m.Error, m.Notice = "", "Invite link copied. Open it in a browser and pick a server."
	return *m, terminalclient.CopyText(*bot.InviteURL)
}

func (m *Model) detailKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	bot, _ := m.current()
	switch msg.String() {
	case "tab", "shift+tab":
		m.Tab = 1 - m.Tab
		m.inner = widgets.NewListView(map[discordTab]string{discordChannels: "find a channel", discordDMs: "find a person"}[m.Tab])
		m.inner.SetListSize(m.Width, m.Height)
		m.setInner()
		return *m, nil
	case "ctrl+l":
		return m.copyInvite(bot)
	case "ctrl+e":
		m.Error, m.Notice = "", ""
		m.Form = newDiscordForm(&bot, forms.SessionChoice{Sessions: m.Sessions, Current: m.SessionID})
		return *m, nil
	}
	if m.Tab == discordDMs {
		return m.dmKey(msg)
	}
	return m.channelKey(msg)
}

// channelKey changes the highlighted channel at once and in place; the
// daemon's answer is trusted unless it refuses, which reloads.
func (m *Model) channelKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	row, ok := m.inner.HighlightedListRow()
	key := msg.String()
	if !ok || (key != "space" && key != "enter" && key != "ctrl+t") {
		cmd := m.inner.UpdateList(msg)
		return *m, cmd
	}
	guild, channel, found := m.channel(row.Key)
	if !found {
		return *m, nil
	}
	if key == "ctrl+t" {
		channel.MentionsOnly = !channel.MentionsOnly
		if channel.Delivery == "off" {
			channel.Delivery = "turn"
		}
	} else {
		channel.Delivery = nextDelivery(channel.Delivery)
	}
	m.setChannel(channel)
	change := daemon.DiscordChannelChange{GuildID: guild.ID, GuildName: guild.Name, ChannelID: channel.ID, ChannelName: channel.Name, Delivery: channel.Delivery, MentionsOnly: channel.MentionsOnly}
	bot := m.Open
	return m.begin("", false, func(ctx context.Context, conn *daemon.Connection) (*daemon.DiscordBot, error) {
		return done(daemon.SetDiscordChannel(ctx, conn, bot, change))
	})
}

func (m *Model) dmKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	row, selected := m.inner.HighlightedListRow()
	kind, user := dmRowKind(row.Key)
	bot := m.Open
	switch msg.String() {
	case "ctrl+o":
		m.Error, m.Notice = "", ""
		m.Person = newDiscordPersonForm()
		return *m, nil
	case "enter":
		if selected && kind == "request" {
			return m.begin("Allowed. Their next DM reaches the session.", true, func(ctx context.Context, conn *daemon.Connection) (*daemon.DiscordBot, error) {
				return done(daemon.SetDiscordPerson(ctx, conn, bot, user, "", daemon.DiscordAccess{DM: new(true)}))
			})
		}
		return *m, nil
	case "space", "ctrl+t":
		if selected && kind == "allowed" {
			return m.toggle(user, msg.String() == "ctrl+t")
		}
	case "ctrl+x", "ctrl+d":
		switch {
		case selected && kind == "request" && msg.String() == "ctrl+x":
			return m.begin("Dismissed. If they DM again, they show up here again.", true, func(ctx context.Context, conn *daemon.Connection) (*daemon.DiscordBot, error) {
				return done(daemon.DismissDiscordRequest(ctx, conn, bot, user))
			})
		case selected && kind == "allowed":
			m.Error = ""
			m.confirm.Ask("remove", user, "remove", "Remove "+row.Name+"?")
		}
		return *m, nil
	}
	cmd := m.inner.UpdateList(msg)
	return *m, cmd
}

// toggle flips a person's DMs, or with instructions their instructions,
// keeping one of the two on: taking both away is removing them.
func (m *Model) toggle(user string, instructions bool) (Model, tea.Cmd) {
	i := slices.IndexFunc(m.DMs.Allowed, func(p daemon.DiscordPerson) bool { return p.UserID == user })
	if i < 0 {
		return *m, nil
	}
	p := m.DMs.Allowed[i]
	var access daemon.DiscordAccess
	if instructions {
		p.Instructions = !p.Instructions
		access.Instructions = new(p.Instructions)
	} else {
		p.Dm = !p.Dm
		access.DM = new(p.Dm)
	}
	if !p.Dm && !p.Instructions {
		m.Error, m.Notice = "One of DMs and instructions stays on. ctrl+x removes them.", ""
		return *m, nil
	}
	m.DMs.Allowed = slices.Clone(m.DMs.Allowed)
	m.DMs.Allowed[i] = p
	m.setInner()
	bot := m.Open
	return m.begin("", true, func(ctx context.Context, conn *daemon.Connection) (*daemon.DiscordBot, error) {
		return done(daemon.SetDiscordPerson(ctx, conn, bot, user, chrome.Text(p.Name), access))
	})
}

// channel finds a listed channel and its server.
func (m *Model) channel(id string) (daemon.DiscordGuild, daemon.DiscordChannel, bool) {
	for _, g := range m.Guilds {
		if i := slices.IndexFunc(g.Channels, func(c daemon.DiscordChannel) bool { return c.ID == id }); i >= 0 {
			return g, g.Channels[i], true
		}
	}
	return daemon.DiscordGuild{}, daemon.DiscordChannel{}, false
}

// setChannel shows a channel's new setting ahead of the daemon's answer.
func (m *Model) setChannel(channel daemon.DiscordChannel) {
	m.Guilds = slices.Clone(m.Guilds)
	for gi, g := range m.Guilds {
		if i := slices.IndexFunc(g.Channels, func(c daemon.DiscordChannel) bool { return c.ID == channel.ID }); i >= 0 {
			m.Guilds[gi].Channels = slices.Clone(g.Channels)
			m.Guilds[gi].Channels[i] = channel
		}
	}
	m.setInner()
}

// nextDelivery cycles off → end of turn → after tool call → off.
func nextDelivery(delivery string) string {
	switch delivery {
	case "off":
		return "turn"
	case "turn":
		return "tool"
	}
	return "off"
}

// selectRow puts the list's cursor on a bot, clearing a filter that hides it.
func (m *Model) selectRow(id string) {
	m.selected = id
	m.RevealKey(id)
}
