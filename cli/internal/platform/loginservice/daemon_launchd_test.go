package loginservice

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"albedo/cli/internal/testutil"
)

// Hostile launchd output cannot be produced reliably through daemon E2E. These
// tests run the parser and command boundary over native macOS 27.2 captures
// (testdata/launchd/README.md) and targeted edits of them.

var fixtureUnit = DaemonUnit{
	path: "/Users/fixture/Library/LaunchAgents/systems.albedo.daemon-fixture.plist",
	name: "systems.albedo.daemon-fixture",
	home: "/tmp/fixture home % $",
}

func nativeCapture(t *testing.T, name string) string {
	t.Helper()
	data := testutil.ReadFile(t, filepath.Join("testdata/launchd", name+".txt"))
	return strings.NewReplacer("@UID@", strconv.Itoa(os.Getuid()), "@LABEL@", fixtureUnit.name,
		"@PATH@", fixtureUnit.path, "@HOME@", fixtureUnit.home, "@LOG@", fixtureUnit.home+"/daemon.log",
		"@PROGRAM@", "/opt/albedo/bin/albedo").Replace(string(data))
}

func TestLaunchdParsesNativeLifecycleStates(t *testing.T) {
	idle, err := fixtureUnit.parseLaunchd(nativeCapture(t, "idle"))
	if err != nil || idle.State != "not running" || idle.PID != 0 || idle.ExitCode == nil || *idle.ExitCode != 0 {
		t.Fatalf("idle: %+v %v", idle, err)
	}
	running, err := fixtureUnit.parseLaunchd(nativeCapture(t, "running"))
	if err != nil || running.State != "running" || running.PID != 47506 || !running.NeverExited {
		t.Fatalf("running: %+v %v", running, err)
	}
	// macOS 26 prints no sanitizer flags.
	older, err := fixtureUnit.parseLaunchd(strings.Replace(nativeCapture(t, "running"), "\tsanitizer flags = 0x0\n", "", 1))
	if err != nil || older.State != "running" || older.PID != 47506 {
		t.Fatalf("macOS 26: %+v %v", older, err)
	}
	if _, flagged := fixtureUnit.parseLaunchd(strings.Replace(nativeCapture(t, "running"), "sanitizer flags = 0x0", "sanitizer flags = 0x1", 1)); flagged == nil {
		t.Fatal("a sanitizer flag was accepted")
	}
	// Captured on the same host during a bootstrap: the instant before exec.
	spawning, err := fixtureUnit.parseLaunchd(strings.Replace(nativeCapture(t, "running"), "state = running", "state = xpcproxy", 1))
	if err != nil || spawning.State != "xpcproxy" || spawning.PID != 47506 {
		t.Fatalf("spawning: %+v %v", spawning, err)
	}
	for _, history := range []struct {
		name, field string
		signal      bool
	}{
		{"retry", "last exit code = 75: EX_TEMPFAIL", false},
		{"signal", "last terminating signal = Killed: 9", true},
	} {
		input := strings.Replace(nativeCapture(t, "idle"), "state = not running", "state = spawn scheduled", 1)
		input = strings.Replace(input, "last exit code = 0", history.field, 1)
		job, err := fixtureUnit.parseLaunchd(input)
		if err != nil || job.State != "spawn scheduled" || (history.signal && (job.Signal == nil || *job.Signal != 9)) || (!history.signal && (job.ExitCode == nil || *job.ExitCode != 75)) {
			t.Fatalf("%s: %+v %v", history.name, job, err)
		}
	}
}

// Regression: after the service's program was replaced, macOS killed the next
// spawn for code signing and left the one after it in xpcproxy. launchctl then
// printed these fields, and rejecting them left the service unmanageable.
func TestLaunchdParsesCodeSigningKill(t *testing.T) {
	killed := strings.Replace(nativeCapture(t, "running"), "state = running", "state = xpcproxy", 1)
	killed = strings.Replace(killed, "last exit code = (never exited)", "last exit reason = OS_REASON_CODESIGNING", 1)
	killed = strings.Replace(killed, "\tprogram = ", "\tBTM uuid = 2992D830-925E-4641-B4DC-7F2478B8D2BF\n\tprogram = ", 1)
	killed = strings.Replace(killed, "properties = runatload", "properties = needs LWCR update | managed LWCR | has LWCR | runatload", 1)
	job, err := fixtureUnit.parseLaunchd(killed)
	if err != nil || job.State != "xpcproxy" || job.OSReason != "OS_REASON_CODESIGNING" || job.ExitCode != nil || job.Signal != nil {
		t.Fatalf("stuck spawn: %+v %v", job, err)
	}
	idle := strings.Replace(nativeCapture(t, "idle"), "last exit code = 0", "last exit reason = OS_REASON_CODESIGNING", 1)
	if job, err = fixtureUnit.parseLaunchd(idle); err != nil || job.OSReason == "" {
		t.Fatalf("idle after kill: %+v %v", job, err)
	}
	for _, bad := range []string{
		strings.Replace(killed, "OS_REASON_CODESIGNING", "killed; runs = 2", 1),
		strings.Replace(killed, "2992D830-", "2992D830", 1),
	} {
		if _, err = fixtureUnit.parseLaunchd(bad); err == nil {
			t.Fatalf("accepted %q", bad)
		}
	}
}

func TestLaunchdRejectsAutomaticRestartTriggers(t *testing.T) {
	base := nativeCapture(t, "idle")
	semaphore := "\tsemaphores = {\n\t\tsuccessful exit => 0\n\t}\n"
	for name, input := range map[string]string{
		"timer":                  strings.Replace(base, "\tminimum runtime = 10", "\trun interval = 2 seconds\n\tminimum runtime = 10", 1),
		"path trigger":           strings.Replace(base, "\tminimum runtime = 10", nativeCapture(t, "path-trigger")+"\tminimum runtime = 10", 1),
		"keepalive":              strings.Replace(base, "properties = runatload | abandon process group | inferred program", "properties = runatload | keepalive | abandon process group | inferred program", 1),
		"missing exit condition": strings.Replace(base, semaphore, "", 1),
		"extra condition":        strings.Replace(base, "successful exit => 0", "successful exit => 0\n\t\tafter crash => 1", 1),
		"wrong exit condition":   strings.Replace(base, "successful exit => 0", "successful exit => 1", 1),
		"crash only":             strings.Replace(base, "successful exit => 0", "after crash => 1", 1),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := fixtureUnit.parseLaunchd(input); err == nil {
				t.Fatal("automatic restart trigger accepted")
			}
		})
	}
}

// macOS 15 injects no OSLogRateLimit and prints a probabilistic guard malloc
// policy block; see testdata/launchd/README.md.
func TestLaunchdParsesMacOS15Running(t *testing.T) {
	job, err := fixtureUnit.parseLaunchd(nativeCapture(t, "macos15"))
	if err != nil || job.State != "running" || job.PID != 1279 || !job.NeverExited || job.Runs != 1 {
		t.Fatalf("macOS 15: %+v %v", job, err)
	}
	if job.Definition.Environment["ALBEDO_HOME"] != fixtureUnit.home {
		t.Fatalf("macOS 15 environment: %+v", job.Definition)
	}
}

// Edited macOS 15 output must stay rejected in the same dimensions as the
// native captures: wrong guard values, extra or removed policy entries, and
// injected log rate limits are hostilities, not shapes.
func TestLaunchdRejectsMacOS15Edits(t *testing.T) {
	base := nativeCapture(t, "macos15")
	for name, input := range map[string]string{
		"wrong guard activation": strings.Replace(base, "activation rate = 1/1000", "activation rate = 1/999", 1),
		"extra guard entry":      strings.Replace(base, "\t\tsample rate = 1/0", "\t\tsample rate = 1/0\n\t\textra rate = 1/0", 1),
		"removed guard entry":    strings.Replace(base, "\t\tsample rate = 1/0\n", "", 1),
		"wrong oslog rate limit": strings.Replace(base, "\t\tPATH => /usr/bin:/bin", "\t\tPATH => /usr/bin:/bin\n\t\tOSLogRateLimit => 100", 1),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := fixtureUnit.parseLaunchd(input); err == nil {
				t.Fatal("edited macOS 15 manager output accepted")
			}
		})
	}
}

func TestLaunchdEnvironmentErrorDoesNotExposeValue(t *testing.T) {
	input := strings.Replace(nativeCapture(t, "idle"), "OSLogRateLimit => 64", "ERL_FLAGS => secret\n\t\tOSLogRateLimit => 64", 1)
	_, err := fixtureUnit.parseLaunchd(input)
	if err == nil || !strings.Contains(err.Error(), "ERL_FLAGS") || strings.Contains(err.Error(), "secret") {
		t.Fatalf("environment diagnostic: %v", err)
	}
}

// Regression: one variable set for the login session, such as SSH_ASKPASS or
// XQuartz's DISPLAY, made the registration unsupported, so a stopped daemon
// could not be started again.
func TestLaunchdAcceptsAnyInheritedEnvironment(t *testing.T) {
	base := nativeCapture(t, "idle")
	for name, test := range map[string]struct {
		inherited string
		overrides []string
	}{
		"display":            {"\t\tDISPLAY => /private/tmp/com.apple.launchd.fixture/org.xquartz:0\n", nil},
		"askpass":            {"\t\tSSH_ASKPASS_REQUIRE => force\n\t\tSSH_ASKPASS => /opt/askpass\n", nil},
		"braces":             {"\t\tFIXTURE => {\"a\": 1}\n", nil},
		"line break":         {"\t\tFIXTURE => first\nsecond\n", nil},
		"empty":              {"\t\tFIXTURE => \n", nil},
		"overrides":          {"\t\tERL_FLAGS => secret\n\t\tDYLD_INSERT_LIBRARIES => secret\n", []string{"DYLD_INSERT_LIBRARIES", "ERL_FLAGS"}},
		"set by the service": {"\t\tALBEDO_HOME => /elsewhere\n", nil},
	} {
		t.Run(name, func(t *testing.T) {
			input := strings.Replace(base, "\t\tSSH_AUTH_SOCK => /tmp/fixture.sock\n", test.inherited, 1)
			job, err := fixtureUnit.parseLaunchd(input)
			if err != nil || job.State != "not running" {
				t.Fatalf("inherited environment refused: %+v %v", job, err)
			}
			if !slices.Equal(job.InheritedOverrides, test.overrides) {
				t.Fatalf("overrides: got %q, want %q", job.InheritedOverrides, test.overrides)
			}
		})
	}
}

func TestLaunchdRejectsMalformedOrContradictoryOutput(t *testing.T) {
	base := nativeCapture(t, "idle")
	running := nativeCapture(t, "running")
	edit := func(input, old, replacement string) string {
		if !strings.Contains(input, old) {
			t.Fatalf("fixture lacks %q", old)
		}
		return strings.Replace(input, old, replacement, 1)
	}
	for name, input := range map[string]string{
		"truncated":                   strings.TrimSuffix(base, "}\n"),
		"trailing text":               base + "extra\n",
		"duplicate scalar":            edit(base, "\tstate = not running", "\tstate = not running\n\tstate = running"),
		"duplicate block":             edit(base, "\tsemaphores = {", "\tsemaphores = {\n\t\tsuccessful exit => 0\n\t}\n\tsemaphores = {"),
		"duplicate block entry":       edit(base, "\t\tsuccessful exit => 0", "\t\tsuccessful exit => 0\n\t\tsuccessful exit => 0"),
		"nested coalition state":      edit(base, "\t\ttype = resource", "\t\ttype = resource\n\t\tstate = {"),
		"injected environment":        edit(base, "\t\tOSLogRateLimit => 64", "\t\tERL_FLAGS => secret\n\t\tOSLogRateLimit => 64"),
		"inherited value fakes state": edit(base, "/tmp/fixture.sock", "a\n\t}\n\tstate = running"),
		"unknown state":               edit(base, "state = not running", "state = waiting"),
		"running without pid":         edit(base, "state = not running", "state = running"),
		"not running with pid":        edit(running, "state = running", "state = not running"),
		"pid overflow":                edit(running, "pid = 47506", "pid = 2147483648"),
		"pid without runs":            edit(running, "runs = 1", "runs = 0"),
		"signed runs":                 edit(base, "runs = 1", "runs = +1"),
		"exit code past 255":          edit(base, "last exit code = 0", "last exit code = 256"),
		"signal past 31":              edit(base, "last exit code = 0", "last terminating signal = Unknown: 32"),
		"exit and signal":             edit(base, "last exit code = 0", "last exit code = 0\n\tlast terminating signal = Killed: 9"),
		"suspended start":             edit(base, "\truns = 1", "\tstarted suspended = 1\n\truns = 1"),
		"other uid domain":            edit(base, "\tdomain = gui/", "\tdomain = gui/9"),
		"arguments past contract":     edit(base, "\t\t--serve", "\t\t--serve\n\t\t--debug"),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := fixtureUnit.parseLaunchd(input); err == nil {
				t.Fatal("unsafe manager output accepted")
			}
		})
	}
}

func TestLaunchdDisabledList(t *testing.T) {
	data, err := os.ReadFile("testdata/launchd/disabled.txt")
	if err != nil {
		t.Fatal(err)
	}
	native := string(data)
	if disabled, err := parseDisabled(native, fixtureUnit.name); err != nil || disabled {
		t.Fatalf("absent label: %v %v", disabled, err)
	}
	if disabled, err := parseDisabled(native, "fixture.enabled"); err != nil || disabled {
		t.Fatalf("enabled label: %v %v", disabled, err)
	}
	if disabled, err := parseDisabled(native, "fixture.disabled"); err != nil || !disabled {
		t.Fatalf("disabled label: %v %v", disabled, err)
	}
	for _, input := range []string{
		"disabled services = {\n\"ours\" => enabled\n\"ours\" => enabled\n}",
		"disabled services = {\n\"ours\" => true\n}",
		"disabled services = {\n\"ours\" => enabled",
	} {
		if _, err := parseDisabled(input, "ours"); err == nil {
			t.Fatalf("malformed disabled list accepted: %q", input)
		}
	}
}

// fakeLaunchctl answers print with the given exit status and output streams.
func fakeLaunchctl(t *testing.T, status int, stdout, stderr string) {
	t.Helper()
	directory := t.TempDir()
	for name, content := range map[string]string{"stdout": stdout, "stderr": stderr} {
		if err := os.WriteFile(filepath.Join(directory, name), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	script := fmt.Sprintf("#!/bin/sh\nif [ \"$1\" = print-disabled ]; then printf 'disabled services = {\\n}\\n'; exit 0; fi\ncat %q\ncat %q >&2\nexit %d\n", filepath.Join(directory, "stdout"), filepath.Join(directory, "stderr"), status)
	path := filepath.Join(directory, "launchctl")
	testutil.WriteExecutable(t, path, script)
	t.Setenv("ALBEDO_LAUNCHCTL", path)
}

func TestLaunchdPrintFailuresProveAbsenceOnlyExactly(t *testing.T) {
	uid := os.Getuid()
	serviceAbsent := fmt.Sprintf("Bad request.\nCould not find service %q in domain for user gui: %d\n", "systems.albedo.daemon-fixture", uid)
	domainAbsent := fmt.Sprintf("Bad request.\nCould not find domain for user gui: %d\n", uid)
	for _, test := range []struct {
		name, stdout, stderr string
		status               int
		file, absent, domain bool
	}{
		{name: "service absent", status: 113, stderr: serviceAbsent, absent: true},
		{name: "service absent without prefix", status: 113, stderr: strings.TrimPrefix(serviceAbsent, "Bad request.\n"), absent: true},
		{name: "other label", status: 113, stderr: strings.Replace(serviceAbsent, "fixture", "other", 1)},
		{name: "other uid", status: 113, stderr: strings.Replace(serviceAbsent, strconv.Itoa(uid)+"\n", strconv.Itoa(uid+1)+"\n", 1)},
		{name: "absence diagnostic on stdout", status: 113, stdout: serviceAbsent},
		{name: "absence text under another status", status: 1, stderr: serviceAbsent},
		{name: "domain absent", status: 112, stderr: domainAbsent, domain: true},
		{name: "domain absent beside file", status: 112, stderr: domainAbsent, file: true},
		{name: "domain absent for another uid", status: 112, stderr: strings.Replace(domainAbsent, strconv.Itoa(uid)+"\n", strconv.Itoa(uid+1)+"\n", 1)},
		{name: "unsupported domain", status: 125, stderr: "Could not print domain: 125: Domain does not support specified action\n"},
		{name: "oversized output", status: 113, stdout: strings.Repeat("a", 1<<20+1)},
	} {
		t.Run(test.name, func(t *testing.T) {
			unit := fixtureUnit
			unit.path = filepath.Join(t.TempDir(), "agent.plist")
			if test.file {
				if err := os.WriteFile(unit.path, []byte("foreign"), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			fakeLaunchctl(t, test.status, test.stdout, test.stderr)
			observation, err := unit.observeLaunchd(context.Background())
			proven := test.absent || test.domain
			if proven != (err == nil) {
				t.Fatalf("error %v, want proven=%v", err, proven)
			}
			if proven && (observation.Launchd.Loaded || observation.Launchd.DomainAbsent != test.domain || observation.Available != test.absent) {
				t.Fatalf("observation %+v", observation.Launchd)
			}
		})
	}
}

func TestLaunchdMissingManagerPreservesOnlyFileFreeStandalone(t *testing.T) {
	unit := fixtureUnit
	unit.path = filepath.Join(t.TempDir(), "agent.plist")
	t.Setenv("ALBEDO_LAUNCHCTL", filepath.Join(t.TempDir(), "no-launchctl"))
	if observation, err := unit.observeLaunchd(context.Background()); err != nil || observation.Available || observation.Launchd.Loaded {
		t.Fatalf("missing manager without file: %+v %v", observation, err)
	}
	if err := os.WriteFile(unit.path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := unit.observeLaunchd(context.Background()); err == nil {
		t.Fatal("missing manager beside a file permitted standalone")
	}
}

func TestLaunchdFileOwnership(t *testing.T) {
	unit := fixtureUnit
	unit.home = "/tmp/home <&%$ é"
	unit.path = filepath.Join(t.TempDir(), "agent.plist")
	definition := Definition{Executable: "/tmp/cli <&%$", Environment: map[string]string{"ALBEDO_HOME": unit.home, "PATH": "/bin"}}
	data, err := unit.renderLaunchd(definition)
	if err != nil {
		t.Fatal(err)
	}
	if parsed, parseErr := unit.parseLaunchdDefinition(data); parseErr != nil || parsed.Executable != definition.Executable {
		t.Fatalf("generated plist not owned: %+v %v", parsed, parseErr)
	}
	for name, edited := range map[string]string{
		"duplicate key": strings.Replace(string(data), "<key>RunAtLoad</key>", "<key>RunAtLoad</key><true/><key>RunAtLoad</key>", 1),
		"extra key":     strings.Replace(string(data), "<key>RunAtLoad</key>", "<key>StartInterval</key><integer>1</integer><key>RunAtLoad</key>", 1),
		"no marker":     strings.Replace(string(data), "<!-- albedo daemon service v1 -->\n", "", 1),
	} {
		if _, parseErr := unit.parseLaunchdDefinition([]byte(edited)); parseErr == nil {
			t.Fatalf("%s accepted", name)
		}
	}
	for _, value := range []string{"/bin\n/injected"} {
		definition.Environment["PATH"] = value
		if _, err = unit.renderLaunchd(definition); err == nil {
			t.Fatalf("ambiguous value %q accepted", value)
		}
	}
	definition.Environment["PATH"] = ""
	if _, err = unit.renderLaunchd(definition); err == nil {
		t.Fatal("missing PATH accepted")
	}
	fakeLaunchctl(t, 113, "", fmt.Sprintf("Could not find service %q in domain for user gui: %d\n", unit.name, os.Getuid()))
	target := filepath.Join(t.TempDir(), "target.plist")
	if err = os.WriteFile(target, data, 0o600); err != nil {
		t.Fatal(err)
	}
	if err = os.Symlink(target, unit.path); err != nil {
		t.Fatal(err)
	}
	if observation, observeErr := unit.observeLaunchd(context.Background()); observeErr != nil || observation.File == OwnedFile || observation.Problem == "" {
		t.Fatalf("symlinked plist claimed: %+v %v", observation, observeErr)
	}
}

func TestLaunchdLoadedWrapperArguments(t *testing.T) {
	base := nativeCapture(t, "idle")
	wrap := func(command string) string {
		wrapped := strings.Replace(base, "program = /opt/albedo/bin/albedo", "program = /bin/sh", 1)
		return strings.Replace(wrapped, "\t\t/opt/albedo/bin/albedo\n\t\tdaemon\n\t\t--serve", "\t\t/bin/sh\n\t\t-c\n\t\t"+command, 1)
	}
	if _, err := fixtureUnit.parseLaunchd(wrap("/bin/wait4path /nix/store && exec /opt/albedo/bin/albedo daemon --serve")); err != nil {
		t.Fatalf("loaded wrapper: %v", err)
	}
	for _, command := range []string{
		"exec /opt/albedo/bin/albedo daemon --serve",
		"/bin/wait4path /nix/store && exec /opt/albedo/bin/albedo daemon",
	} {
		if _, err := fixtureUnit.parseLaunchd(wrap(command)); err == nil {
			t.Fatalf("command that is not the wait4path serve wrapper accepted: %s", command)
		}
	}
}

func TestLaunchdObservedShellDiagnostics(t *testing.T) {
	base := nativeCapture(t, "idle")
	// Narrow insertion from fallarbor-existing-agents.txt, preserving canonical lifecycle data.
	lwcr := `	LWCR = {
		"reqs" => {
			"signing-identifier" => "com.apple.sh"
			"validation-category" => 1
		}
		"vers" => 1
		"comp" => 1
		"ccat" => 0
	}
`
	insert := func(text string) string {
		return strings.Replace(base, "\tminimum runtime = 10", text+"\tminimum runtime = 10", 1)
	}
	for _, test := range []struct {
		name     string
		input    string
		accepted bool
	}{
		{"exited job", insert("\tjob state = exited\n"), true},
		{"shell requirement", insert(lwcr), true},
		{"requirement properties", strings.Replace(base, "properties = runatload", "properties = managed LWCR | has LWCR | runatload", 1), true},
		{"running shell", insert(lwcr + "\tjob state = running\n"), true},
		{"unknown job state", insert("\tjob state = unknown\n"), false},
		{"unknown requirement category", insert(strings.Replace(lwcr, `"ccat" => 0`, `"ccat" => 1`, 1)), false},
		{"duplicate requirement version", insert(strings.Replace(lwcr, `"vers" => 1`, `"vers" => 1`+"\n\t\t\"vers\" => 1", 1)), false},
		{"unknown signing identity", insert(strings.Replace(lwcr, `"signing-identifier" => "com.apple.sh"`, `"signing-identifier" => "other"`, 1)), false},
		{"duplicate requirement property", strings.Replace(base, "properties = runatload", "properties = has LWCR | has LWCR | runatload", 1), false},
	} {
		t.Run(test.name, func(t *testing.T) {
			_, err := fixtureUnit.parseLaunchd(test.input)
			if (err == nil) != test.accepted {
				t.Fatalf("accepted=%t: %v", test.accepted, err)
			}
		})
	}
}

// macOS 27 replaced the shell signing requirement with a cdhash requirement
// list. testdata/launchd/lwcr-cdhash.txt is the capture of a running agent
// whose LWCR block launchd printed in that shape.
func TestLaunchdParsesCDHashRequirement(t *testing.T) {
	job, err := fixtureUnit.parseLaunchd(nativeCapture(t, "lwcr-cdhash"))
	if err != nil || job.State != "running" || job.PID != 2465 || !job.NeverExited || job.Runs != 1 {
		t.Fatalf("cdhash requirement: %+v %v", job, err)
	}
	// The empty list carries no hash; a listed hash is the same shape.
	for name, input := range map[string]string{
		"hashed":     strings.Replace(nativeCapture(t, "lwcr-cdhash"), "0 = \t\t\t\t]", "0 = \t\t\t\t\t0123456789abcdef\n\t\t\t\t]", 1),
		"two hashes": strings.Replace(nativeCapture(t, "lwcr-cdhash"), "0 = \t\t\t\t]", "0 = \t\t\t\t\t0123456789abcdef\n\t\t\t\t\t1 = \t\t\t\t\tfedcba9876543210\n\t\t\t\t]", 1),
	} {
		if _, err := fixtureUnit.parseLaunchd(input); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}
	base := nativeCapture(t, "lwcr-cdhash")
	list := "0 = \t\t\t\t]"
	for name, input := range map[string]string{
		"unterminated list": strings.Replace(base, list, "0 = \t\t\t\t", 1),
		"unknown reqs key":  strings.Replace(base, "\t\t\t\"cdhash\" => {", "\t\t\t\"cdhash\" => {\n\t\t\t\"extra\" => 1", 1),
		"not a hash":        strings.Replace(base, list, "0 = \t\t\t\t\tnot a hash\n\t\t\t\t]", 1),
		"skipped index":     strings.Replace(base, list, "1 = \t\t\t\t\t0123456789abcdef\n\t\t\t\t]", 1),
		"unknown list key":  strings.Replace(base, list, "0 = {\n\t\t\t\t]", 1),
		"unnested cdhash":   strings.Replace(base, "\t\t\t\"cdhash\" => {\n\t\t\t\t\"$in\" => [\n\t\t\t\t\t0 = \t\t\t\t]\n\t\t\t}", "\t\t\t\"cdhash\" => [\n\t\t\t\t0 = \t\t\t\t]", 1),
		"shell and cdhash":  strings.Replace(base, "\t\t\t\"cdhash\" => {", "\t\t\t\"signing-identifier\" => \"com.apple.sh\"\n\t\t\t\"cdhash\" => {", 1),
		"wrong comp":        strings.Replace(base, `"comp" => 1`, `"comp" => 2`, 1),
		"missing ccat":      strings.Replace(base, "\t\t\"ccat\" => 0\n", "", 1),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := fixtureUnit.parseLaunchd(input); err == nil {
				t.Fatal("edited cdhash requirement accepted")
			}
		})
	}
}

func TestLaunchdHomeManagerDeclarationDoesNotGrantOwnership(t *testing.T) {
	data, err := os.ReadFile("testdata/home-manager/daemon.plist")
	if err != nil {
		t.Fatal(err)
	}
	unit := fixtureUnit
	dir := t.TempDir()
	unit.path = filepath.Join(dir, "agent.plist")
	source := strings.NewReplacer("@HOME@", xmlText(unit.home), "@LABEL@", unit.name, "@PATH@", "/usr/bin:/bin", "@EXECUTABLE@", "/opt/albedo/bin/albedo", "@BIN@", "/opt/albedo/bin/albedo").Replace(string(data))
	if _, parseErr := unit.parseLaunchdDefinition([]byte(source)); parseErr == nil {
		t.Fatal("HM plist acquired file ownership")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	err = root.WriteFile("agent.plist", []byte(source), 0o600)
	_ = root.Close()
	if err != nil {
		t.Fatal(err)
	}
	fakeLaunchctl(t, 113, "", fmt.Sprintf("Could not find service %q in domain for user gui: %d\n", unit.name, os.Getuid()))
	observation, err := unit.observeLaunchd(context.Background())
	if err != nil || observation.File != ForeignFile || observation.Problem == "" {
		t.Fatalf("HM plist under the hashed name: %+v %v", observation, err)
	}
}

func TestLaunchdDeclarativeFileIsNotRead(t *testing.T) {
	unit := fixtureUnit
	unit.declarative = true
	unit.path = filepath.Join(t.TempDir(), "systems.albedo.daemon.plist")
	// A dangling symlink exists for Lstat but fails every read, so classification
	// as declared proves the content was never consulted.
	if err := os.Symlink(filepath.Join(t.TempDir(), "missing.plist"), unit.path); err != nil {
		t.Fatal(err)
	}
	fakeLaunchctl(t, 113, "", fmt.Sprintf("Could not find service %q in domain for user gui: %d\n", unit.name, os.Getuid()))
	observation, err := unit.observeLaunchd(context.Background())
	if err != nil || observation.File != DeclaredFile || observation.Problem != "" || observation.Data != nil {
		t.Fatalf("declarative observation: %+v %v", observation, err)
	}
	if err := unit.CheckFileOwnership(); !errors.Is(err, ErrServiceFileNotOwned) {
		t.Fatalf("declarative unit offered for install: %v", err)
	}
}

func TestLaunchdRejectsMalformedCDHashRequirement(t *testing.T) {
	base := nativeCapture(t, "lwcr-cdhash")
	const entry = "\t\t\t\t\t0 = \t\t\t\t]"
	const openList = "\t\t\t\t\"$in\" => [\n"
	const shellScalars = "\t\t\t\"signing-identifier\" => \"com.apple.sh\"\n" +
		"\t\t\t\"validation-category\" => 1\n"
	for name, input := range map[string]string{
		"missing list with shell scalars": strings.Replace(base, openList+entry+"\n\t\t\t}\n", "\t\t\t}\n"+shellScalars, 1),
		"closed list with zero entries":   strings.Replace(base, entry, "\t\t\t\t]", 1),
		"blank line in list":              strings.Replace(base, entry, "\n"+entry, 1),
		"tabs-only line in list":          strings.Replace(base, entry, "\t\t\t\t\n"+entry, 1),
		"unindented standalone close":     strings.Replace(base, entry, "\t\t\t\t\t0 = \n]", 1),
		"over-indented standalone close":  strings.Replace(base, entry, "\t\t\t\t\t0 = \n\t\t\t\t\t]", 1),
	} {
		t.Run(name, func(t *testing.T) {
			if input == base {
				t.Fatal("fixture edit did not match")
			}
			if _, err := fixtureUnit.parseLaunchd(input); err == nil {
				t.Fatal("incomplete cdhash requirement accepted")
			}
		})
	}
}
