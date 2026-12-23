package modelpicker

import (
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"

	tea "charm.land/bubbletea/v2"
)

func TestModelPickerSourceSwitchPreservesSearchAndWaitsForApply(t *testing.T) {
	profiles := config.Profiles{Active: "work", Providers: map[string]config.Settings{"work": {Model: "reasoner", Effort: new("high")}}}
	m := newPicker(nil, profiles, "reasoner", "work", "inherit", NamesIDs)
	defer m.Close()
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.generation, Profile: "work", Models: []daemon.Model{{ID: "reasoner", DefaultEffort: "medium", Efforts: []string{"low", "medium", "high"}}}})
	m.search.SetValue("reason")
	m.refilter(true)
	m, cmd := m.Update(tea.KeyPressMsg{Code: 't', Mod: tea.ModCtrl})
	row, ok := m.highlighted()
	if !ok || cmd != nil || m.rowEffort(row) != "default" || m.effort != "inherit" || m.search.Value() != "reason" {
		t.Fatal("source preview changed saved state or the search")
	}
	_, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	applied, ok := cmd().(SelectMsg)
	if !ok || applied.Effort != "default" {
		t.Fatalf("wrong source on apply: %#v", applied)
	}
}

func TestModelPickerSavingReasoningRequiresSeparateConfirmation(t *testing.T) {
	profiles := config.Profiles{Active: "work", Providers: map[string]config.Settings{"work": {Model: "reasoner"}}}
	m := newPicker(nil, profiles, "reasoner", "work", "high", NamesIDs)
	defer m.Close()
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.generation, Profile: "work", Models: []daemon.Model{{ID: "reasoner", Efforts: []string{"low", "high"}}}})
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	esc := tea.KeyPressMsg{Code: tea.KeyEscape}
	_, cmd := m.Update(enter)
	if cmd().(SelectMsg).SaveEffort {
		t.Fatal("enter must leave the profile's reasoning alone")
	}
	save := tea.KeyPressMsg{Code: 's', Mod: tea.ModCtrl}
	m, cmd = m.Update(save)
	if cmd != nil || !m.confirm.Asking() {
		t.Fatal("saving a profile's reasoning must ask first")
	}
	m, cmd = m.Update(esc)
	if cmd != nil || m.confirm.Asking() {
		t.Fatal("escape must cancel saving reasoning")
	}
	m, _ = m.Update(save)
	_, cmd = m.Update(enter)
	if !cmd().(SelectMsg).SaveEffort {
		t.Fatal("confirmation must dispatch the explicit save")
	}
}

// A carried level the highlighted model lacks must never reach the daemon,
// which refuses it. The picker starts that row at medium, or at the model
// default when the model has no levels.
func TestPickerStartsUnsupportedCarriedEffortAtMediumOrDefault(t *testing.T) {
	profiles := config.Profiles{Active: "work", Providers: map[string]config.Settings{"work": {Model: "reasoner", Effort: new("high")}}}
	picker := newPicker(nil, profiles, "reasoner", "work", "inherit", NamesIDs)
	defer picker.Close()
	picker, _ = picker.Update(modelCatalogLoadedMsg{Generation: picker.generation, Profile: "work", Models: []daemon.Model{
		{ID: "plain", Listed: true},
		{ID: "reasoner", Listed: true, DefaultEffort: "medium", Efforts: []string{"low", "medium"}},
	}})
	for id, want := range map[string]string{"reasoner": "medium", "plain": "default"} {
		i := slices.IndexFunc(picker.rows, func(r modelRow) bool { return r.model.ID == id })
		if i < 0 {
			t.Fatalf("%s is not listed", id)
		}
		row := picker.rows[i]
		if got := picker.rowEffort(row); got != want || strings.Contains(picker.effortSource(row), "Unsupported") {
			t.Fatalf("%s starts at %q (%s), want %q", id, got, picker.effortSource(row), want)
		}
	}
	picker.efforts[picker.rows[0].key()] = "high"
	if got := picker.rowEffort(picker.rows[0]); got != "high" {
		t.Fatalf("an explicit pick was replaced: %q", got)
	}
}
