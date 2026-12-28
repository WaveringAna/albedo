package discord

import (
	"cmp"
	"fmt"
	"slices"
	"strings"
	"time"

	"albedo/cli/internal/tui/screens/settings/forms"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// Page draws the bot list beside the highlighted bot, or the open bot's
// channels or DMs beside the highlighted one. A form takes the list's place,
// and a question takes the footer.
func (m *Model) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *Model) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	var empty string
	title := chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render("/discord")
	lv, right := m.ListView, chrome.DefaultStyles.Faint.Render("all sessions")
	bot, open := m.bot(m.Open)
	if open {
		title += chrome.DefaultStyles.Muted.Render(" › " + bot.Name)
		lv, right = m.inner, m.tabs()
		empty = m.innerEmpty(bot)
	} else {
		empty = "no bots match"
	}
	frame := lv.ListFrame(title, right, m.footer(render, max(1, m.Width)), empty)
	switch {
	case m.Form != nil:
		frame.Filter, frame.Detail = "", nil
		frame.List = func(width, height int) []string {
			frame.Pick.Offset = -max(0, 1+m.Form.Focus-height+1)
			return widgets.Inset(widgets.ScrollFormRows(m.Form.view(width-1, frame.Pick), 1+m.Form.Focus, height))
		}
	case m.Person != nil:
		frame.Filter, frame.Detail = "", nil
		frame.List = func(width, height int) []string { return widgets.Inset(m.Person.view(width-1, frame.Pick)) }
	case !m.Loaded || !m.Mounted || (!open && len(m.Bots) == 0):
		frame.Filter, frame.Detail = "", nil
		frame.List = func(width, _ int) []string { return m.guide(width) }
	case open:
		list := frame.List
		frame.List = func(width, height int) []string {
			head := m.statusRows(bot, width)
			if height < len(head)+3 {
				return list(width, height)
			}
			frame.Pick.Offset = len(head)
			return append(head, list(width, height-len(head))...)
		}
	}
	return frame
}

// tabs is the open bot's two lists, the shown one bright.
func (m *Model) tabs() string {
	channels := 0
	for _, g := range m.Guilds {
		for _, c := range g.Channels {
			if c.Delivery != "off" {
				channels++
			}
		}
	}
	names := []string{fmt.Sprintf("channels %d", channels), fmt.Sprintf("dms %d", 1+len(m.DMs.Allowed))}
	if n := len(m.DMs.Requests); n > 0 {
		names[1] += chrome.DefaultStyles.Warning.Render(fmt.Sprintf(" +%d", n))
	}
	for i := range names {
		if discordTab(i) == m.Tab {
			names[i] = chrome.DefaultStyles.Bold.Render(names[i])
		} else {
			names[i] = chrome.DefaultStyles.Faint.Render(names[i])
		}
	}
	return names[0] + chrome.DefaultStyles.Decor.Render(" │ ") + names[1]
}

// guide stands in for the list while there is nothing to list: loading,
// a failed load, the extension off, or no bots yet.
func (m *Model) guide(width int) []string {
	faint := chrome.DefaultStyles.Faint.Render
	switch {
	case m.Loading && !m.Loaded:
		return []string{faint("  loading discord bots…")}
	case !m.Loaded:
		return []string{faint("  discord bots did not load · ctrl+r retries")}
	case m.Missing:
		return slices.Concat(
			widgets.GuideText(width, chrome.DefaultStyles.Bold, "This daemon has no discord extension."),
			widgets.GuideText(width, chrome.DefaultStyles.Faint, "Update albedo, restart the daemon, and come back."),
		)
	case !m.Mounted:
		return slices.Concat(
			widgets.GuideText(width, chrome.DefaultStyles.Bold, "Discord bots are off."),
			[]string{""},
			widgets.GuideText(width, lipgloss.NewStyle(), "Open /extensions, select discord and press enter to turn it on for every session."),
			widgets.GuideText(width, chrome.DefaultStyles.Faint, "Come back here to add one."),
		)
	}
	rows := slices.Concat(
		widgets.GuideText(width, chrome.DefaultStyles.Bold, "Give a session its own Discord bot"),
		widgets.GuideText(width, chrome.DefaultStyles.Faint, "It reads the channels you pick and DMs from people you allow. It replies as the session."),
		[]string{""},
	)
	rows = append(rows, widgets.GuideStep(width, "1", "Create the bot in Discord", "discord.com/developers/applications → New Application → Bot → Reset Token, and turn on Message Content Intent on the same page.")...)
	rows = append(rows, widgets.GuideStep(width, "2", "Add it here with ctrl+o", "Paste the token and your Discord user ID. In Discord, turn on Developer Mode under Settings → Advanced. Right-click yourself and choose Copy User ID. You can always DM the bot.")...)
	rows = append(rows, widgets.GuideStep(width, "3", "Invite it with ctrl+l", "Copy the invite link, open it and pick a server. Then press enter on the bot to choose the channels it reads.")...)
	return rows
}

// innerEmpty says why the open bot lists nothing.
func (m *Model) innerEmpty(bot daemon.DiscordBot) string {
	switch {
	case m.Loading:
		return "loading…"
	case m.Tab == discordDMs:
		return "No one matches."
	case m.GuildsErr != "" && bot.State == "failed":
		return "Channels show once the bot connects. Press ctrl+e to edit it."
	case m.GuildsErr != "" && bot.State == "disabled":
		return "The bot is off. Turn it on with ctrl+t in the bot list to see its channels."
	case m.GuildsErr != "" && bot.State != "online":
		return "Channels show once the bot is online; it is " + bot.State + "…"
	case m.GuildsErr != "":
		return "Channels did not load: " + m.GuildsErr
	case len(m.Guilds) == 0:
		return "The bot is in no server yet. Press ctrl+l to copy its invite link, open it and pick a server."
	}
	return "No channels match."
}

// statusRows head the open bot's lists: its state, and its invite link.
func (m *Model) statusRows(bot daemon.DiscordBot, width int) []string {
	lead, state := botState(bot)
	invite := chrome.DefaultStyles.Faint.Render("invite  appears once the bot has connected")
	if link := chrome.Text(bot.InviteURL); link != "" {
		invite = chrome.DefaultStyles.Faint.Render("invite  ") + link + chrome.DefaultStyles.Faint.Render("  ctrl+l copies")
	}
	rows := []string{"  " + lead + " " + state}
	if detail := chrome.Text(bot.Detail); bot.State == "failed" && detail != "" {
		for _, l := range widgets.WrapText(detail, max(1, width-6), 2) {
			rows = append(rows, "    "+chrome.DefaultStyles.Error.Render(l))
		}
	}
	rows = append(rows, "  "+invite, "")
	for i, row := range rows {
		rows[i] = chrome.Fit(row, width)
	}
	return rows
}

// botState is a bot's dot and what it is doing, in words.
func botState(bot daemon.DiscordBot) (string, string) {
	as := prefixed(" as @", botUser(bot))
	switch bot.State {
	case "online":
		return chrome.DefaultStyles.Success.Render("●"), "online" + as
	case "connecting":
		return chrome.DefaultStyles.Busy.Render("◌"), "connecting…"
	case "reconnecting":
		return chrome.DefaultStyles.Warning.Render("◌"), "reconnecting" + cmp.Or(prefixed(" · ", chrome.Text(bot.Detail)), "…")
	case "failed":
		return chrome.DefaultStyles.Error.Render("●"), "failed"
	}
	return chrome.DefaultStyles.Faint.Render("○"), "off"
}

// botUser is the bot's Discord username, empty until it has connected.
func botUser(bot daemon.DiscordBot) string {
	if bot.User == nil {
		return ""
	}
	return bot.User.Username
}

func prefixed(prefix, text string) string {
	if text == "" {
		return ""
	}
	return prefix + text
}

// footer is the keys for what is open and one status.
func (m *Model) footer(render chrome.FooterRenderer, width int) string {
	switch {
	case m.Form != nil:
		return m.formFooter(render, width, m.Form.footer(render, width))
	case m.Person != nil:
		return m.formFooter(render, width, m.Person.footer(render, width))
	case m.confirm.Asking():
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	status, urgent := m.status()
	return render(width, m.hints(), status, urgent)
}

// status is the footer's state beside the keys.
func (m *Model) status() (string, bool) {
	switch {
	case m.Error != "":
		return chrome.DefaultStyles.Error.Render(m.Error), true
	case m.Saving:
		return chrome.DefaultStyles.Busy.Render("saving…"), true
	case m.Loading:
		return chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Notice != "":
		return chrome.DefaultStyles.Success.Render(m.Notice), true
	case m.SessionOff && m.Mounted:
		return chrome.DefaultStyles.Warning.Render("discord is off for this session · /extensions"), false
	}
	return "", false
}

// hints are the keys of what is shown, the row's main action first.
func (m *Model) hints() []chrome.Hint {
	switch {
	case !m.Loaded || !m.Mounted:
		return []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, {Key: "esc", Does: "back"}}
	case m.Open != "" && m.Tab == discordDMs:
		row, selected := m.inner.HighlightedListRow()
		kind, _ := dmRowKind(row.Key)
		var hints []chrome.Hint
		switch {
		case selected && kind == "request":
			hints = append(hints, chrome.Hint{Key: "enter", Does: "allow"}, chrome.Hint{Key: "ctrl+x", Does: "dismiss"})
		case selected && kind == "allowed":
			hints = append(hints, chrome.Hint{Key: "space", Does: "DMs"}, chrome.Hint{Key: "ctrl+t", Does: "instructions"}, chrome.Hint{Key: "ctrl+d", Does: "remove"})
		}
		return append(hints, chrome.Hint{Key: "ctrl+o", Does: "add person"}, chrome.Hint{Key: "tab", Does: "channels"}, chrome.Hint{Key: "ctrl+l", Does: "copy invite"}, chrome.Hint{Key: "ctrl+e", Does: "edit bot"}, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
	case m.Open != "":
		var hints []chrome.Hint
		if _, selected := m.inner.HighlightedListRow(); selected {
			hints = append(hints, chrome.Hint{Key: "space", Does: "delivery"}, chrome.Hint{Key: "ctrl+t", Does: "mentions only"})
		}
		return append(hints, chrome.Hint{Key: "tab", Does: "dms"}, chrome.Hint{Key: "ctrl+l", Does: "copy invite"}, chrome.Hint{Key: "ctrl+e", Does: "edit bot"}, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
	}
	bot, selected := m.current()
	var hints []chrome.Hint
	if selected {
		hints = append(hints, chrome.Hint{Key: "enter", Does: "channels & dms"}, chrome.Hint{Key: "ctrl+l", Does: "copy invite"})
	}
	hints = append(hints, chrome.Hint{Key: "ctrl+o", Does: "add bot"})
	if selected {
		hints = append(hints, chrome.Hint{Key: "ctrl+t", Does: "turn " + chrome.OnOff(!bot.Enabled)}, chrome.Hint{Key: "ctrl+e", Does: "edit"}, chrome.Hint{Key: "ctrl+d", Does: "delete"})
	}
	return append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
}

// formFooter is a form's keys, with a failure or the save in flight above them.
func (m *Model) formFooter(render chrome.FooterRenderer, width int, line string) string {
	switch {
	case m.Error != "":
		return render(width, nil, chrome.DefaultStyles.Error.Render(m.Error), true) + "\n" + line
	case m.Saving:
		return render(width, nil, chrome.DefaultStyles.Busy.Render("saving…"), true) + "\n" + line
	}
	return line
}

// botEntry is how a bot reads in the list: its dot, its name, its Discord
// user and reach, and refused DMs waiting at the edge.
func (m *Model) botEntry(bot daemon.DiscordBot) widgets.ListRow {
	lead, _ := botState(bot)
	desc := plural(bot.Channels, "channel") + " · " + dmReach(bot.Allowed)
	if user := botUser(bot); user != "" {
		desc = "@" + user + " · " + desc
	}
	tag := ""
	switch {
	case bot.Requests > 0:
		tag = chrome.DefaultStyles.Warning.Render(plural(bot.Requests, "DM request"))
	case bot.State == "failed":
		tag = chrome.DefaultStyles.Error.Render("failed")
	}
	section := forms.SessionLabel(m.Sessions, bot.SessionID, m.SessionID)
	return widgets.ListRow{
		Key: bot.ID, Section: section, Lead: lead, LeadAction: chrome.Hint{Key: "ctrl+t", Does: "turn " + chrome.OnOff(!bot.Enabled)}, Name: bot.Name, Desc: desc, Tag: tag,
		Search: []string{section, bot.State},
		Detail: func(width int) []string { return m.botDetails(bot, width) },
	}
}

// botDetails is the list's pane: what the bot is doing and why, where it
// lives, who may reach it, and how to invite it.
func (m *Model) botDetails(bot daemon.DiscordBot, width int) []string {
	_, state := botState(bot)
	lines := widgets.PaneTitle(bot.Name, state, width)
	if bot.State == "failed" || bot.State == "reconnecting" {
		for _, l := range widgets.WrapText(cmp.Or(chrome.Text(bot.Detail), "no reason given"), width, 4) {
			lines = append(lines, chrome.DefaultStyles.Error.Render(l))
		}
		lines = append(lines, "")
	}
	lines = append(lines, widgets.FactRows("session", forms.SessionLabel(m.Sessions, bot.SessionID, m.SessionID), width)...)
	lines = append(lines, widgets.FactRows("owner", bot.OwnerID, width)...)
	lines = append(lines, widgets.FactRows("reads", plural(bot.Channels, "channel"), width)...)
	dms := dmReach(bot.Allowed)
	if bot.Requests > 0 {
		dms += " · " + plural(bot.Requests, "request") + " waiting"
	}
	lines = append(lines, widgets.FactRows("dms", dms, width)...)
	lines = append(lines, widgets.FactRows("invite", ansi.Truncate(cmp.Or(chrome.Text(bot.InviteURL), "once the bot connects"), max(1, width-widgets.FactLabelWidth), "…"), width)...)
	lines = append(lines, "")
	return append(lines, widgets.PaneNote("Enter chooses its channels and who may DM it.", width)...)
}

// channelEntries lay each server out as Discord does: channels without a
// category first, then each category's channels under it.
func (m *Model) channelEntries() []widgets.ListRow {
	var rows []widgets.ListRow
	for _, guild := range m.Guilds {
		rows = append(rows, m.guildChannelEntries(guild)...)
	}
	return rows
}

func (m *Model) guildChannelEntries(guild daemon.DiscordGuild) []widgets.ListRow {
	channels := slices.Clone(guild.Channels)
	slices.SortStableFunc(channels, func(a, b daemon.DiscordChannel) int { return cmp.Compare(a.Position, b.Position) })
	categories := make(map[string]bool)
	for _, channel := range channels {
		if channel.Type == channelCategory {
			categories[channel.ID] = true
		}
	}
	var rows []widgets.ListRow
	for _, channel := range channels {
		if channel.Type != channelCategory && !categories[chrome.Text(channel.ParentID)] {
			rows = append(rows, m.channelEntry(guild, guild.Name, "", channel))
		}
	}
	for _, category := range channels {
		if category.Type == channelCategory {
			rows = append(rows, m.categoryChannelEntries(guild, category, channels)...)
		}
	}
	return rows
}

func (m *Model) categoryChannelEntries(guild daemon.DiscordGuild, category daemon.DiscordChannel, channels []daemon.DiscordChannel) []widgets.ListRow {
	var rows []widgets.ListRow
	section := guild.Name + " › " + category.Name
	for _, channel := range channels {
		if chrome.Text(channel.ParentID) == category.ID && channel.Type != channelCategory {
			rows = append(rows, m.channelEntry(guild, section, category.Name, channel))
		}
	}
	return rows
}

const channelCategory = 4

func (m *Model) channelEntry(g daemon.DiscordGuild, section, category string, c daemon.DiscordChannel) widgets.ListRow {
	desc := map[int64]string{2: "voice chat", 5: "announcements", 15: "forum"}[c.Type]
	tag := ""
	if c.MentionsOnly && c.Delivery != "off" {
		tag = chrome.DefaultStyles.Muted.Render("@mentions only")
	}
	return widgets.ListRow{
		Key: c.ID, Section: section, Lead: deliveryBadge(c.Delivery), LeadAction: chrome.Hint{Key: "space", Does: "delivery"}, Name: "#" + c.Name, Desc: desc, Tag: tag,
		Search: []string{section},
		Detail: func(width int) []string { return channelDetails(g, category, c, width) },
	}
}

// deliveryBadge is a channel's delivery as the list shows it.
func deliveryBadge(delivery string) string {
	switch delivery {
	case "turn":
		return chrome.DefaultStyles.Success.Render("end of turn")
	case "tool":
		return chrome.DefaultStyles.Prompt.Render("after tool")
	}
	return chrome.DefaultStyles.Faint.Render("off")
}

// channelDetails explain what the channel's setting does.
func channelDetails(g daemon.DiscordGuild, category string, c daemon.DiscordChannel, width int) []string {
	what := map[string]string{
		"off":  "not read",
		"turn": "messages wait while the session works, then start its next turn",
		"tool": "messages reach a working session after its current tool call",
	}[c.Delivery]
	lines := widgets.PaneTitle("#"+c.Name, what, width)
	lines = append(lines, widgets.FactRows("server", g.Name, width)...)
	if category != "" {
		lines = append(lines, widgets.FactRows("category", category, width)...)
	}
	mentions := "every message"
	if c.MentionsOnly {
		mentions = "only messages that @mention the bot"
	}
	lines = append(lines, widgets.FactRows("reads", mentions, width)...)
	lines = append(lines, widgets.FactRows("id", c.ID, width)...)
	lines = append(lines, "")
	return append(lines, widgets.PaneNote("Press space to cycle through off, end of turn, and after tool call. Press ctrl+t to toggle mentions-only. Threads use their channel's settings. Messages from other bots follow the same rules.", width)...)
}

// dmEntries are you, the people you listed, and the people asking.
func (m *Model) dmEntries() []widgets.ListRow {
	owner := m.DMs.Owner
	rows := []widgets.ListRow{{
		Key: "owner:" + owner.UserID, Section: "you", Name: cmp.Or(chrome.Text(owner.Name), "you"), Desc: owner.UserID,
		Tag:    chrome.DefaultStyles.Faint.Render("always DMs · instructions"),
		Detail: func(width int) []string { return m.personDetails("owner", owner.UserID, width) },
	}}
	for _, p := range m.DMs.Allowed {
		rows = append(rows, widgets.ListRow{
			Key: "allowed:" + p.UserID, Section: "people", Name: cmp.Or(chrome.Text(p.Name), p.UserID), Desc: p.UserID,
			Tag:    chrome.DefaultStyles.Faint.Render(switches(p)),
			Detail: func(width int) []string { return m.personDetails("allowed", p.UserID, width) },
		})
	}
	now := m.now()
	for _, r := range m.DMs.Requests {
		rows = append(rows, widgets.ListRow{
			Key: "request:" + r.UserID, Section: "wants to DM you", Name: "@" + r.Username, Desc: `"` + r.Preview + `"`,
			Tag:    chrome.DefaultStyles.Warning.Render(plural(r.Count, "message") + " · " + ago(now, r.LastAt)),
			Search: []string{r.UserID},
			Detail: func(width int) []string { return m.personDetails("request", r.UserID, width) },
		})
	}
	return rows
}

// personDetails is the DMs pane for one person.
func (m *Model) personDetails(kind, user string, width int) []string {
	now := m.now()
	switch kind {
	case "owner":
		lines := widgets.PaneTitle(cmp.Or(chrome.Text(m.DMs.Owner.Name), "you"), "bot owner", width)
		lines = append(lines, widgets.FactRows("user id", user, width)...)
		lines = append(lines, widgets.FactRows("DMs", "always on", width)...)
		return append(lines, widgets.FactRows("instructions", "always on", width)...)
	case "allowed":
		i := slices.IndexFunc(m.DMs.Allowed, func(p daemon.DiscordPerson) bool { return p.UserID == user })
		if i < 0 {
			return nil
		}
		p := m.DMs.Allowed[i]
		lines := widgets.PaneTitle(cmp.Or(chrome.Text(p.Name), p.UserID), switches(p), width)
		lines = append(lines, widgets.FactRows("user id", p.UserID, width)...)
		lines = append(lines, widgets.FactRows("added", ago(now, p.AddedAt), width)...)
		lines = append(lines, widgets.FactRows("DMs", chrome.OnOff(p.Dm), width)...)
		return append(lines, widgets.FactRows("instructions", chrome.OnOff(p.Instructions), width)...)
	}
	i := slices.IndexFunc(m.DMs.Requests, func(r daemon.DiscordRequest) bool { return r.UserID == user })
	if i < 0 {
		return nil
	}
	r := m.DMs.Requests[i]
	lines := widgets.PaneTitle("@"+r.Username, "", width)
	lines = append(lines, widgets.FactRows("user id", r.UserID, width)...)
	lines = append(lines, widgets.FactRows("sent", plural(r.Count, "message")+" · last "+ago(now, r.LastAt), width)...)
	lines = append(lines, "", chrome.DefaultStyles.Muted.Render("latest"))
	for _, l := range widgets.WrapText(r.Preview, max(1, width-2), 6) {
		lines = append(lines, "  "+l)
	}
	return append(append(lines, ""), widgets.PaneNote("Refused DMs never reach the session. enter allows them from now on; ctrl+x dismisses.", width)...)
}

// switches names what a person may do: DM the bot, give it instructions, or
// both.
func switches(p daemon.DiscordPerson) string {
	switch {
	case p.Dm && p.Instructions:
		return "DMs · instructions"
	case p.Instructions:
		return "instructions"
	}
	return "DMs"
}

// dmReach says who may DM a bot besides its owner.
func dmReach(allowed int64) string {
	if allowed == 0 {
		return "only you can DM"
	}
	return fmt.Sprintf("you + %d can DM", allowed)
}

// dmRowKind splits a DMs row key into its kind and user ID.
func dmRowKind(key string) (string, string) {
	kind, user, _ := strings.Cut(key, ":")
	return kind, user
}

// ago is how long before now a unix-millisecond time was.
func ago(now time.Time, ms int64) string {
	if ms <= 0 {
		return "a while ago"
	}
	return widgets.DurationSpan(now.Sub(time.UnixMilli(ms))) + " ago"
}

// plural counts n of a thing.
func plural(n int64, one string) string {
	if n == 1 {
		return "1 " + one
	}
	return fmt.Sprintf("%d %ss", n, one)
}

func (m *Model) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
