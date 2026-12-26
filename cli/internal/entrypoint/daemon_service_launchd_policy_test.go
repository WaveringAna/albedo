package entrypoint

import (
	"testing"

	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/platform/loginservice"
)

func TestLaunchdStatusNamesInheritedOverrides(t *testing.T) {
	view := localdaemon.ServiceView{Class: localdaemon.ManagedService, Observation: loginservice.Observation{
		Launchd: &loginservice.LaunchdObservation{Loaded: true, State: "running", InheritedOverrides: []string{"DYLD_LIBRARY_PATH", "ERL_FLAGS"}},
	}}
	want := "the login session sets DYLD_LIBRARY_PATH, ERL_FLAGS, which can change how the daemon runs; to clear, run launchctl unsetenv DYLD_LIBRARY_PATH ERL_FLAGS"
	if note := launchdStatus(view).Note; note != want {
		t.Fatalf("note: %q", note)
	}
}
