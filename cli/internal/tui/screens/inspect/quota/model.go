// Package quota implements the quota inspection screen.
package quota

import (
	"context"
	"slices"
	"strings"
	"time"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

type CancelMsg struct{}

type quotaLoadedMsg struct {
	Err      error
	Readings []daemon.QuotaObservation
	At       time.Time
	Gen      int
}

// quotaHistoryMsg is the readings of one limit over the span the pane draws,
// oldest first.
type quotaHistoryMsg struct {
	Err    error
	Key    string
	Points []quotaPoint
	Counts []quotaCount
	Gen    int
}

// quotaCount is one reading of a text limit: its words and when it was seen.
type quotaCount struct {
	At   time.Time
	Text string
}

// quotaTrail is what the pane knows of a limit's past: the readings, that they
// could not be had, or that they were asked for and have not come.
type quotaTrail struct {
	points  []quotaPoint
	counts  []quotaCount
	failed  bool
	pending bool
}

// Model shows the latest reading of every limit of every account the
// daemon polls, with the highlighted limit's recent past beside it.
type Model struct {
	screenstate.PageStatus
	widgets.ListView

	Conn     *daemon.Connection
	readings []daemon.QuotaObservation
	trails   map[string]quotaTrail
	at       time.Time // when the readings were fetched; every age and countdown is against it
}

func New(conn *daemon.Connection) Model {
	return Model{
		Conn:       conn,
		trails:     map[string]quotaTrail{},
		PageStatus: screenstate.NewPageStatus(true),
		ListView:   widgets.NewListView("find an account or limit"),
	}
}

func (m *Model) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
}

func (m *Model) Init() tea.Cmd { return m.loadCmd(m.Generation) }

func (m *Model) load() tea.Cmd {
	m.Loading, m.Error = true, ""
	m.Generation = screenstate.NextGeneration()
	return m.loadCmd(m.Generation)
}

func (m *Model) loadCmd(gen int) tea.Cmd {
	conn := m.Conn
	return func() tea.Msg {
		readings, err := daemon.GetLatestQuota(context.Background(), conn)
		return quotaLoadedMsg{Readings: readings, Err: err, At: time.Now(), Gen: gen}
	}
}

// fetchTrail asks for the trail of the limit under the cursor, once: a limit
// with nothing to draw (it failed, or reported nothing about use) has no
// past to ask for, and one already asked for waits for its answer.
func (m *Model) fetchTrail() tea.Cmd {
	r, ok := m.current()
	if !ok || m.Loading || r.Error != nil {
		return nil
	}
	if _, _, known := usedOf(r); !known {
		return nil
	}
	key := quotaKey(r)
	if _, asked := m.trails[key]; asked {
		return nil
	}
	m.trails[key] = quotaTrail{pending: true}
	return m.trailCmd(r, m.Generation)
}

// trailSince is how far back a limit's trail is read: as far as the pane draws.
func (m *Model) trailSince(r daemon.QuotaObservation) time.Time {
	return m.at.Add(-quotaTrailSpan(r))
}

func (m *Model) trailCmd(r daemon.QuotaObservation, gen int) tea.Cmd {
	conn := m.Conn
	key, since := quotaKey(r), m.trailSince(r)
	return func() tea.Msg {
		readings, err := daemon.GetQuotaTrail(context.Background(), conn, daemon.QuotaTrailQuery{
			Provider: r.Provider, Account: r.AccountID, Limit: r.LimitID, Since: since,
		})
		return quotaHistoryMsg{Points: quotaPoints(readings), Counts: quotaCounts(readings), Err: err, Key: key, Gen: gen}
	}
}

// quotaPoints are the readings that carry a percent and a time, in the order
// they came.
func quotaPoints(readings []daemon.QuotaObservation) []quotaPoint {
	points := make([]quotaPoint, 0, len(readings))
	for _, r := range readings {
		if at, ok := parseStamp(r.ObservedAt); ok && r.UsedPercent != nil {
			points = append(points, quotaPoint{At: at, Percent: *r.UsedPercent})
		}
	}
	return points
}

// quotaCounts are the readings that carry words and a time, in the order
// they came.
func quotaCounts(readings []daemon.QuotaObservation) []quotaCount {
	counts := make([]quotaCount, 0, len(readings))
	for _, r := range readings {
		_, text, known := usedOf(r)
		if at, ok := parseStamp(r.ObservedAt); ok && known && text != "" {
			counts = append(counts, quotaCount{At: at, Text: text})
		}
	}
	return counts
}

// current is the reading under the cursor.
func (m *Model) current() (daemon.QuotaObservation, bool) {
	row, ok := m.HighlightedListRow()
	if !ok {
		return daemon.QuotaObservation{}, false
	}
	i := slices.IndexFunc(m.readings, func(r daemon.QuotaObservation) bool { return quotaKey(r) == row.Key })
	if i < 0 {
		return daemon.QuotaObservation{}, false
	}
	return m.readings[i], true
}

// setReadings groups the limits by provider and account, which the daemon
// does not: it orders by account alone.
func (m *Model) setReadings(readings []daemon.QuotaObservation, at time.Time) {
	m.readings = slices.Clone(readings)
	slices.SortStableFunc(m.readings, func(a, b daemon.QuotaObservation) int {
		return strings.Compare(quotaSection(a), quotaSection(b))
	})
	m.at = at
	m.rebuild()
}

func (m *Model) rebuild() {
	rows := make([]widgets.ListRow, len(m.readings))
	for i, r := range m.readings {
		rows[i] = m.entry(r)
	}
	m.SetRows(rows)
}

func (m *Model) entry(r daemon.QuotaObservation) widgets.ListRow {
	return widgets.ListRow{
		Key:     quotaKey(r),
		Section: quotaSection(r),
		Name:    quotaName(r),
		Desc:    quotaDesc(r),
		Tag:     quotaTag(r, m.at),
		Search:  []string{r.Provider, r.AccountID, r.LimitID},
		Detail:  func(width int) []string { return m.details(r, width) },
	}
}

// Update asks for the highlighted limit's trail after whatever else the
// message did, so moving the cursor onto a limit is what loads its past.
func (m *Model) Update(msg tea.Msg) (Model, tea.Cmd) {
	if key, ok := msg.(tea.KeyPressMsg); ok && (key.String() == "esc" || key.String() == "ctrl+c") {
		return *m, func() tea.Msg { return CancelMsg{} }
	}
	cmd := m.update(msg)
	if trail := m.fetchTrail(); trail != nil {
		cmd = tea.Batch(cmd, trail)
	}
	return *m, cmd
}

func (m *Model) update(msg tea.Msg) tea.Cmd {
	switch msg := msg.(type) {
	case quotaLoadedMsg:
		if !m.Settle(msg.Gen, msg.Err, &m.Loading) {
			return nil
		}
		m.trails = map[string]quotaTrail{}
		m.setReadings(msg.Readings, msg.At)
		return nil

	case quotaHistoryMsg:
		if msg.Gen != m.Generation {
			return nil
		}
		m.trails[msg.Key] = quotaTrail{points: msg.Points, counts: msg.Counts, failed: msg.Err != nil}
		m.rebuild()
		return nil

	case tea.KeyPressMsg:
		if msg.String() == "ctrl+r" {
			if !m.Loading {
				return m.load()
			}
			return nil
		}
	}
	return m.UpdateList(msg)
}
