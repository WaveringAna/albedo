package modelpicker

import (
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
)

func TestModelLabelShortensNamespaceAndKeepsSharedShortIDs(t *testing.T) {
	router := "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast"
	short := "deepseek-v4p1-flash-1214-ultrafast"
	for _, tc := range []struct {
		label string
		want  string
		names NameStyle
	}{
		{"", short, NamesIDs},
		{router, short, NamesIDs},
		{"DeepSeek V4", short, NamesIDs},
		{"", short, NamesLowercase},
		{"", short, NamesPretty},
		{"DeepSeek V4", "DeepSeek V4", NamesPretty},
		{"DeepSeek V4", "deepseek v4", NamesLowercase},
	} {
		model := daemon.Model{ID: router, Label: tc.label}
		if got := tc.names.ModelLabel(model); got != tc.want {
			t.Fatalf("%v label %q: got %q, want %q", tc.names, tc.label, got, tc.want)
		}
	}

	providers := []daemon.Model{
		{ID: "accounts/fireworks/routers/foo"},
		{ID: "accounts/fireworks/models/foo"},
		{ID: "accounts/fireworks/routers/bar"},
	}
	for _, names := range []NameStyle{NamesIDs, NamesLowercase, NamesPretty} {
		if got := names.ModelLabelAmong(providers[0], providers); got != providers[0].ID {
			t.Fatalf("%v shared short id: got %q, want the full id", names, got)
		}
		if got := names.ModelLabelAmong(providers[1], providers); got != providers[1].ID {
			t.Fatalf("%v shared short id: got %q, want the full id", names, got)
		}
		if got := names.ModelLabelAmong(providers[2], providers); got != "bar" {
			t.Fatalf("%v unique short id: got %q, want bar", names, got)
		}
	}
}

func TestPickerShowsShortModelIDAndSearchesTheFullID(t *testing.T) {
	profiles := config.Profiles{Active: "work", Providers: map[string]config.Settings{"work": {Model: "gpt-5"}}}
	m := newPicker(nil, profiles, "gpt-5", "work", "", NamesIDs)
	defer m.Close()
	router := "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast"
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.generation, Profile: "work", Models: []daemon.Model{
		{ID: "accounts/fireworks/routers/foo", Listed: true},
		{ID: "accounts/fireworks/models/foo", Listed: true},
		{ID: router, Listed: true},
	}})
	find := func(id string) modelRow {
		t.Helper()
		for _, r := range m.rows {
			if r.model.ID == id {
				return r
			}
		}
		t.Fatalf("%s is not listed", id)
		return modelRow{}
	}
	if got := find(router).displayName(); got != "deepseek-v4p1-flash-1214-ultrafast" {
		t.Fatalf("short id: got %q", got)
	}
	if got := find("accounts/fireworks/routers/foo").displayName(); got != "accounts/fireworks/routers/foo" {
		t.Fatalf("shared short id: got %q", got)
	}
	m.search.SetValue("accounts/fireworks/routers/deepseek")
	m.refilter(true)
	if row := find(router); len(row.hits) != 0 {
		t.Fatalf("full-id match underlined the short label: %v", row.hits)
	}
	m.search.SetValue("deepseek")
	m.refilter(true)
	row := find(router)
	if len(row.hits) != len("deepseek") {
		t.Fatalf("short-label match hits: got %v", row.hits)
	}
	for _, hit := range row.hits {
		if hit >= len(row.label) {
			t.Fatalf("hit %d is past the short label %q", hit, row.label)
		}
	}
}

func TestProxiedCatalogLabelNamesTheHostOnce(t *testing.T) {
	ids := func(s string) map[NameStyle]string {
		return map[NameStyle]string{NamesIDs: s, NamesLowercase: s, NamesPretty: s}
	}
	model, router := "accounts/fireworks/models/foo", "accounts/fireworks/routers/foo"
	colliding := []daemon.Model{{ID: "nexus/" + model}, {ID: "nexus/" + router}, {ID: "nexus-oai/" + model}}
	for _, tc := range []struct {
		model, label string
		listed       []daemon.Model
		want         map[NameStyle]string
	}{
		{"nexus/accounts/fireworks/models/nemotron-3-ultra-vfp4", "", nil, ids("nexus/nemotron-3-ultra-vfp4")},
		{"nexus/accounts/fireworks/models/nemotron-3-ultra-vfp4", "nexus/accounts/fireworks/models/nemotron-3-ultra-vfp4", nil, ids("nexus/nemotron-3-ultra-vfp4")},
		{"nexus/accounts/fireworks/models/nemotron-3-ultra-vfp4", "Nemotron 3 Ultra", nil, map[NameStyle]string{NamesIDs: "nexus/nemotron-3-ultra-vfp4", NamesLowercase: "nexus/nemotron 3 ultra", NamesPretty: "nexus/Nemotron 3 Ultra"}},
		{"nexus/accounts/fireworks/models/nemotron-3-ultra-vfp4", "nexus/Nemotron 3 Ultra", nil, map[NameStyle]string{NamesIDs: "nexus/nemotron-3-ultra-vfp4", NamesLowercase: "nexus/nemotron 3 ultra", NamesPretty: "nexus/Nemotron 3 Ultra"}},
		{"nemotron-bolt/nemotron-bolt", "", nil, ids("nemotron-bolt/nemotron-bolt")},
		// Only one host's models compete for a short name.
		{"nexus/" + model, "", colliding, ids("nexus/" + model)},
		{"nexus-oai/" + model, "", colliding, ids("nexus-oai/foo")},
		// An id without a host is an ordinary model.
		{"gpt-5.4", "GPT-5.4", nil, map[NameStyle]string{NamesIDs: "gpt-5.4", NamesLowercase: "gpt-5.4", NamesPretty: "GPT-5.4"}},
	} {
		m := daemon.Model{ID: tc.model, Label: tc.label}
		catalog := profileCatalog{proxied: true}
		catalog.setModels(tc.listed)
		for names, want := range tc.want {
			if got := catalog.label(names, m); got != want {
				t.Fatalf("%v %q: got %q, want %q", names, tc.model, got, want)
			}
		}
	}
}
