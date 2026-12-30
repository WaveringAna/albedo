package modelpicker

import (
	"slices"
	"strings"
	"unicode"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui/pickersearch"
)

// mergeModels lists seeds first, then the rest of listed, each id once. A
// listed entry lends its catalog facts to the seed of the same id.
func mergeModels(seeds []string, listed []daemon.Model) []daemon.Model {
	byID := make(map[string]daemon.Model, len(listed))
	for _, m := range listed {
		byID[m.ID] = m
	}
	seen := map[string]bool{"": true}
	var out []daemon.Model
	add := func(m daemon.Model) {
		if !seen[m.ID] {
			seen[m.ID] = true
			out = append(out, m)
		}
	}
	for _, id := range seeds {
		m, ok := byID[id]
		if !ok {
			m = daemon.Model{ID: id}
		}
		add(m)
	}
	for _, m := range listed {
		add(m)
	}
	return out
}

// matchModel ranks a model against the search words. Each word must fuzzy
// match the model's name, id or profile name; typing profile and id together
// is an exact match too.
func matchModel(words []string, profile string, model daemon.Model, label string) (rank pickersearch.Rank, hits []int, ok bool) {
	rank, hits, ok = pickersearch.Match(words, label, model.ID, profile, model.Label)
	if whole := strings.Join(words, ""); ok && whole != "" && whole == pickersearch.Key(profile+model.ID) {
		rank[0] = 1
	}
	return rank, hits, ok
}

// Rows rank within their profile, and profiles by their best
// row. Ties, and an empty search, keep the catalog order.
type scoredModelRow struct {
	row  modelRow
	rank pickersearch.Rank
}

// refilter rebuilds the rows from the catalogs and the search text. The
// cursor stays on its row unless reset.
func (m *Picker) refilter(reset bool) {
	keep := ""
	if r, ok := m.highlighted(); ok && !reset {
		keep = r.key()
	}
	query := strings.TrimSpace(m.search.Value())
	words := pickersearch.Words(query)

	var groups [][]scoredModelRow
	var typed []modelRow
	canType := canTypeModelID(query)
	for _, catalog := range m.catalogs {
		if group := filterCatalogModels(m.names, catalog, words); len(group) > 0 {
			groups = append(groups, group)
		}
		// An id has no spaces, so a search of several words offers none.
		if canType && !slices.ContainsFunc(catalog.models, func(model daemon.Model) bool { return model.ID == query }) {
			typed = append(typed, modelRow{profile: catalog.name, model: daemon.Model{ID: query}, typed: true})
		}
	}
	slices.SortStableFunc(groups, func(a, b []scoredModelRow) int { return b[0].rank.Compare(a[0].rank) })
	m.rows = flattenScoredModelGroups(groups, typed)
	m.cursor = max(0, slices.IndexFunc(m.rows, func(r modelRow) bool { return r.key() == keep }))
}

func canTypeModelID(query string) bool {
	return query != "" && !strings.ContainsFunc(query, unicode.IsSpace) && ValidateID(query) == nil
}

func filterCatalogModels(names NameStyle, catalog profileCatalog, words []string) []scoredModelRow {
	var group []scoredModelRow
	allowCyber := !catalog.loading && !catalog.failed
	for _, model := range catalog.models {
		label := catalog.label(names, model)
		// Don't let "nem" join the ne in nexus to the m in minimax.
		offset := 0
		if catalog.proxied && strings.Contains(model.ID, "/") {
			offset = strings.IndexByte(label, '/') + 1
		}
		if rank, hits, ok := matchModel(words, catalog.name, model, label[offset:]); ok {
			group = append(group, scoredModelRow{modelRow{profile: catalog.name, model: model, label: label, hits: shiftHits(hits, offset)}, rank})
		}
		if allowCyber && model.CyberStatus == "supported" {
			if rank, hits, ok := pickersearch.Match(words, label[offset:], model.ID, catalog.name, "Daybreak Blue", model.Label); ok {
				group = append(group, scoredModelRow{modelRow{profile: catalog.name, model: model, label: label, hits: shiftHits(hits, offset), cyberAccess: "daybreak_blue"}, rank})
			}
		}
	}
	if len(group) > 0 {
		slices.SortStableFunc(group, func(a, b scoredModelRow) int { return b.rank.Compare(a.rank) })
	}
	return group
}

func shiftHits(hits []int, offset int) []int {
	for i := range hits {
		hits[i] += offset
	}
	return hits
}

func flattenScoredModelGroups(groups [][]scoredModelRow, typed []modelRow) []modelRow {
	var rows []modelRow
	for _, group := range groups {
		for _, item := range group {
			rows = append(rows, item.row)
		}
	}
	return append(rows, typed...)
}
