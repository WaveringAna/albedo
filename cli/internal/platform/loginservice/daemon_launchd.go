package loginservice

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"
)

type LaunchdObservation struct {
	Definition       Definition
	ExitCode, Signal *int
	State, Path      string
	// OSReason is launchd's name for why the OS ended the last run, such as
	// OS_REASON_CODESIGNING; such a run leaves no exit code or signal.
	OSReason string
	// InheritedOverrides names the variables of the user's login session that
	// can change which daemon runs or how, and that the service does not set
	// itself. Values stay out because they can hold secrets.
	InheritedOverrides                          []string
	PID                                         int
	Runs                                        uint64
	Loaded, DomainAbsent, Disabled, NeverExited bool
}

func (s DaemonUnit) Target() string { return "gui/" + strconv.Itoa(os.Getuid()) + "/" + s.name }
func (s DaemonUnit) Bootstrap(ctx context.Context) error {
	return s.launchdMutation(ctx, "bootstrap", "gui/"+strconv.Itoa(os.Getuid()), s.path)
}

func (s DaemonUnit) Kickstart(ctx context.Context) error {
	return s.launchdMutation(ctx, "kickstart", s.Target())
}

func (s DaemonUnit) Bootout(ctx context.Context) error {
	return s.launchdMutation(ctx, "bootout", s.Target())
}

func (s DaemonUnit) launchdMutation(ctx context.Context, args ...string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	_, diagnostic, err := launchdCommand(ctx, args...)
	if diagnostic = strings.TrimSpace(diagnostic); err != nil && diagnostic != "" {
		return fmt.Errorf("%w: %s", err, diagnostic)
	}
	return err
}

type cappedOutput struct {
	bytes.Buffer

	overflow bool
}

func (b *cappedOutput) Write(p []byte) (int, error) {
	n := len(p)
	if b.Len()+n > 1<<20 {
		b.overflow = true
		p = p[:max(0, (1<<20)-b.Len())]
	}
	_, _ = b.Buffer.Write(p)
	return n, nil
}

// Launchctl runs one launchctl command and answers its standard output and
// standard error. An error with an ExitCode method stands for a nonzero exit.
type Launchctl func(ctx context.Context, args ...string) (stdout, stderr string, err error)

// launchctl stands in for launchd for daemon units when set.
var launchctl Launchctl

// UseLaunchctl answers daemon-unit launchctl calls with run instead of
// executing launchctl, and treats daemon units as launchd jobs on any
// platform, until restore is called. It exists for in-process tests of the
// launchd service reconciler, which must not run in parallel with each other.
func UseLaunchctl(run Launchctl) (restore func()) {
	previous := launchctl
	launchctl = run
	return func() { launchctl = previous }
}

// UsesLaunchd reports whether daemon units are launchd jobs: on macOS, or
// while UseLaunchctl stands in for launchd.
func UsesLaunchd() bool {
	return launchctl != nil || runtime.GOOS == "darwin"
}

func launchdCommand(ctx context.Context, args ...string) (string, string, error) {
	if run := launchctl; run != nil {
		bounded, cancel := context.WithTimeout(ctx, 15*time.Second)
		defer cancel()
		stdout, stderr, err := run(bounded, args...)
		if bounded.Err() != nil {
			return "", "", bounded.Err()
		}
		return stdout, stderr, err
	}
	name := os.Getenv("ALBEDO_LAUNCHCTL")
	if name == "" {
		name = "/bin/launchctl"
	}
	return boundedCommand(ctx, name, args...)
}

func boundedCommand(ctx context.Context, name string, args ...string) (string, string, error) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	var out, diagnostic cappedOutput
	command := serviceCommand(ctx, name, args...)
	command.Stdout = &out
	command.Stderr = &diagnostic
	err := command.Run()
	if out.overflow || diagnostic.overflow {
		return "", "", errors.New("manager output exceeds 1 MiB")
	}
	if ctx.Err() != nil {
		return "", "", ctx.Err()
	}
	return out.String(), diagnostic.String(), err
}

func launchdAbsent(err error, stdout, stderr, label string, uid int) (bool, bool) {
	var exit interface{ ExitCode() int }
	if !errors.As(err, &exit) || strings.TrimSpace(stdout) != "" {
		return false, false
	}
	diagnostic := strings.TrimSpace(stderr)
	absent := fmt.Sprintf("Could not find service %q in domain for user gui: %d", label, uid)
	if exit.ExitCode() == 113 && (diagnostic == absent || diagnostic == "Bad request.\n"+absent) {
		return true, false
	}
	domain := fmt.Sprintf("Bad request.\nCould not find domain for user gui: %d", uid)
	return false, exit.ExitCode() == 112 && diagnostic == domain
}

func ambiguousLaunchd(value string) bool {
	for _, r := range value {
		if r < 32 || r == 127 || r == '{' || r == '}' {
			return true
		}
	}
	return false
}

func (s DaemonUnit) acceptsLaunchdEnvironment(key, value string) bool {
	if key == "ALBEDO_BIN" {
		return s.declarative && filepath.IsAbs(value)
	}
	return slices.Contains([]string{"PATH", "ALBEDO_HOME", "ALBEDO_DAEMON", "ALBEDO_ROOT"}, key)
}

func (s DaemonUnit) validateLaunchdDefinition(definition Definition) error {
	if !filepath.IsAbs(definition.Executable) || ambiguousLaunchd(definition.Executable) || ambiguousLaunchd(s.home) || ambiguousLaunchd(s.path) {
		return errors.New("launchd requires absolute executable and unambiguous paths")
	}
	if definition.Environment["ALBEDO_HOME"] != s.home {
		return errors.New("service home does not match")
	}
	if definition.Environment["PATH"] == "" {
		return errors.New("launchd service requires a captured PATH")
	}
	for key, value := range definition.Environment {
		if !s.acceptsLaunchdEnvironment(key, value) || ambiguousLaunchd(value) {
			return fmt.Errorf("unsupported launchd environment key or value for %s", key)
		}
	}
	return nil
}

func (s DaemonUnit) renderLaunchd(definition Definition) ([]byte, error) {
	if err := s.validateLaunchdDefinition(definition); err != nil {
		return nil, err
	}
	keys := make([]string, 0, len(definition.Environment))
	for key := range definition.Environment {
		keys = append(keys, key)
	}
	slices.Sort(keys)
	var b strings.Builder
	b.WriteString("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<!-- albedo daemon service v1 -->\n<plist version=\"1.0\"><dict>\n")
	fmt.Fprintf(&b, "<key>Label</key><string>%s</string>\n<key>ProgramArguments</key><array><string>%s</string><string>daemon</string><string>--serve</string></array>\n<key>EnvironmentVariables</key><dict>", xmlText(s.name), xmlText(definition.Executable))
	for _, key := range keys {
		fmt.Fprintf(&b, "<key>%s</key><string>%s</string>", key, xmlText(definition.Environment[key]))
	}
	b.WriteString("</dict>\n<key>RunAtLoad</key><true/>\n<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>\n<key>AbandonProcessGroup</key><true/>\n<key>ExitTimeOut</key><integer>45</integer>\n")
	fmt.Fprintf(&b, "<key>StandardOutPath</key><string>%s</string>\n<key>StandardErrorPath</key><string>%s</string>\n</dict></plist>\n", xmlText(filepath.Join(s.home, "daemon.log")), xmlText(filepath.Join(s.home, "daemon.log")))
	return []byte(b.String()), nil
}

type launchdPlistParser struct {
	definition  Definition
	previousKey string
	inEnv       bool
	inArguments bool
}

func (parser *launchdPlistParser) handleStartElement(decoder *xml.Decoder, element xml.StartElement) error {
	switch element.Name.Local {
	case "key":
		return decoder.DecodeElement(&parser.previousKey, &element)
	case "dict":
		if parser.previousKey == "EnvironmentVariables" {
			parser.inEnv = true
		}
	case "array":
		parser.inArguments = parser.previousKey == "ProgramArguments"
	case "string":
		var value string
		if err := decoder.DecodeElement(&value, &element); err != nil {
			return err
		}
		if parser.inEnv {
			parser.definition.Environment[parser.previousKey] = value
		} else if parser.inArguments && parser.definition.Executable == "" {
			parser.definition.Executable = value
		}
	}
	return nil
}

func (parser *launchdPlistParser) handleEndElement(element xml.EndElement) {
	if element.Name.Local == "dict" {
		parser.inEnv = false
	}
	if element.Name.Local == "array" {
		parser.inArguments = false
	}
}

// Exact re-rendering makes all edits, including duplicate keys, unowned.
func (s DaemonUnit) parseLaunchdDefinition(data []byte) (Definition, error) {
	parser := launchdPlistParser{
		definition: Definition{Environment: map[string]string{}},
	}
	decoder := xml.NewDecoder(bytes.NewReader(data))
	for {
		token, err := decoder.Token()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return parser.definition, err
		}
		switch typed := token.(type) {
		case xml.StartElement:
			if err := parser.handleStartElement(decoder, typed); err != nil {
				return parser.definition, err
			}
		case xml.EndElement:
			parser.handleEndElement(typed)
		}
	}
	expected, err := s.renderLaunchd(parser.definition)
	if err != nil {
		return parser.definition, err
	}
	if !bytes.Equal(expected, data) {
		return parser.definition, errors.New("plist contains edits outside generated format")
	}
	return parser.definition, nil
}

func parseDisabled(output, label string) (bool, error) {
	lines := strings.Split(strings.TrimSpace(output), "\n")
	if len(lines) < 2 || strings.TrimSpace(lines[0]) != "disabled services = {" || strings.TrimSpace(lines[len(lines)-1]) != "}" {
		return false, errors.New("invalid print-disabled block")
	}
	seen := map[string]bool{}
	disabled := false
	for _, line := range lines[1 : len(lines)-1] {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		key, value, ok := strings.Cut(line, " => ")
		if !ok || !strings.HasPrefix(key, "\"") {
			return false, errors.New("invalid disabled entry")
		}
		decoded, err := strconv.Unquote(key)
		if err != nil || decoded == "" || ambiguousLaunchd(decoded) || seen[decoded] || (value != "enabled" && value != "disabled") {
			return false, errors.New("invalid or duplicate disabled entry")
		}
		seen[decoded] = true
		if decoded == label {
			disabled = value == "disabled"
		}
	}
	return disabled, nil
}

type launchdFields struct {
	scalars map[string]string
	blocks  map[string][]string
}

func parseLaunchdFields(output, target string) (launchdFields, error) {
	fields := launchdFields{map[string]string{}, map[string][]string{}}
	lines := strings.Split(strings.TrimSpace(output), "\n")
	if len(output) > 1<<20 || len(lines) < 2 || lines[0] != target+" = {" || lines[len(lines)-1] != "}" {
		return fields, errors.New("invalid launchd root")
	}
	seen := map[string]bool{}
	for i := 1; i < len(lines)-1; i++ {
		line := lines[i]
		if line == "" {
			continue
		}
		key, value, err := parseLaunchdFieldHeader(line, seen)
		if err != nil {
			return fields, err
		}
		if value != "{" {
			if strings.ContainsAny(value, "{}") {
				return fields, fmt.Errorf("invalid launchd field %s", key)
			}
			fields.scalars[key] = value
			continue
		}
		entries, nextIndex, err := parseLaunchdBlockLines(key, lines, i+1)
		if err != nil {
			return fields, err
		}
		fields.blocks[key] = entries
		i = nextIndex
	}
	return fields, nil
}

func parseLaunchdFieldHeader(line string, seen map[string]bool) (string, string, error) {
	if !strings.HasPrefix(line, "\t") || strings.HasPrefix(line, "\t\t") {
		return "", "", errors.New("invalid launchd indentation")
	}
	key, value, ok := strings.Cut(line[1:], " = ")
	if !ok || seen[key] {
		return "", "", errors.New("invalid or duplicate launchd field")
	}
	seen[key] = true
	return key, value, nil
}

func parseLaunchdBlockLines(key string, lines []string, start int) ([]string, int, error) {
	if key == "LWCR" {
		return parseLaunchdLWCRBlock(lines, start)
	}
	if key == "inherited environment" {
		return parseLaunchdInheritedBlock(lines, start)
	}
	var entries []string
	for i := start; i < len(lines)-1; i++ {
		if lines[i] == "\t}" {
			return entries, i, nil
		}
		if !strings.HasPrefix(lines[i], "\t\t") || strings.HasPrefix(lines[i], "\t\t\t") || strings.ContainsAny(lines[i], "{}") {
			return nil, 0, fmt.Errorf("invalid launchd block %s", key)
		}
		entries = append(entries, lines[i][2:])
	}
	return nil, 0, errors.New("unterminated launchd block")
}

func parseLaunchdLWCRBlock(lines []string, start int) ([]string, int, error) {
	var entries []string
	for i := start; i < len(lines)-1; i++ {
		if lines[i] == "\t}" {
			if !validLaunchdLWCR(entries) {
				return nil, 0, errors.New("unsupported LWCR metadata")
			}
			return entries, i, nil
		}
		entries = append(entries, lines[i])
	}
	return nil, 0, errors.New("unsupported LWCR metadata")
}

// parseLaunchdInheritedBlock takes the block's lines as they are. launchctl
// prints the login session's variables without escaping, so a value can hold
// braces or line breaks.
func parseLaunchdInheritedBlock(lines []string, start int) ([]string, int, error) {
	for i := start; i < len(lines)-1; i++ {
		if lines[i] == "\t}" {
			return lines[start:i], i, nil
		}
	}
	return nil, 0, errors.New("unterminated launchd block")
}

var launchdRuntimeOverridePattern = regexp.MustCompile(`^\t\t((?:ALBEDO|DYLD|ERL)_[A-Za-z0-9_]+) => `)

func inheritedOverrides(lines []string, declared map[string]string) []string {
	var names []string
	for _, line := range lines {
		match := launchdRuntimeOverridePattern.FindStringSubmatch(line)
		if match == nil {
			continue
		}
		if _, ok := declared[match[1]]; ok {
			continue
		}
		names = append(names, match[1])
	}
	slices.Sort(names)
	return slices.Compact(names)
}

func blockAssignments(lines []string, separator string) (map[string]string, error) {
	result := map[string]string{}
	for _, line := range lines {
		key, value, ok := strings.Cut(line, separator)
		if !ok || key == "" {
			return nil, errors.New("invalid block entry")
		}
		if _, exists := result[key]; exists {
			return nil, errors.New("duplicate block entry")
		}
		result[key] = value
	}
	return result, nil
}

func decimal(value string, bits int) (uint64, error) {
	if value == "" || strings.Trim(value, "0123456789") != "" {
		return 0, errors.New("invalid decimal")
	}
	return strconv.ParseUint(value, 10, bits)
}

func (s DaemonUnit) parseLaunchd(output string) (*LaunchdObservation, error) {
	fields, err := parseLaunchdFields(output, s.Target())
	if err != nil {
		return nil, err
	}
	scalars := fields.scalars
	job := &LaunchdObservation{Loaded: true, Path: scalars["path"], State: scalars["state"]}
	if err = s.validateLaunchdScalars(scalars); err != nil {
		return nil, err
	}
	if err = parseLaunchdCounters(scalars, job); err != nil {
		return nil, err
	}
	if err = parseLaunchdDiagnostics(scalars, job); err != nil {
		return nil, err
	}
	if err = validateLaunchdState(job); err != nil {
		return nil, err
	}
	if err = s.parseLaunchdBlocks(scalars, fields.blocks, job); err != nil {
		return nil, err
	}
	for _, key := range []string{"arguments", "environment", "default environment", "semaphores"} {
		if _, ok := fields.blocks[key]; !ok {
			return nil, invalidLaunchdField(key)
		}
	}
	if err = s.validateLaunchdDefinition(job.Definition); err != nil {
		return nil, invalidLaunchdField("environment")
	}
	job.InheritedOverrides = inheritedOverrides(fields.blocks["inherited environment"], job.Definition.Environment)
	return job, nil
}

func invalidLaunchdField(key string) error {
	return fmt.Errorf("unsupported loaded launchd field %s", key)
}

func (s DaemonUnit) validateLaunchdScalars(scalars map[string]string) error {
	expected := s.expectedLaunchdScalars()
	for key, value := range expected {
		if scalars[key] != value {
			return invalidLaunchdField(key)
		}
	}
	if err := validateAllowedLaunchdScalarKeys(scalars, expected); err != nil {
		return err
	}
	// macOS 26 does not print sanitizer flags; later releases print 0x0.
	if value, ok := scalars["sanitizer flags"]; ok && value != "0x0" {
		return invalidLaunchdField("sanitizer flags")
	}
	if value, exists := scalars["job state"]; exists && value != "running" && value != "exited" {
		return invalidLaunchdField("job state")
	}
	if err := validateLaunchdProperties(scalars["properties"]); err != nil {
		return err
	}
	return validateLaunchdDomainASID(scalars)
}

func (s DaemonUnit) expectedLaunchdScalars() map[string]string {
	logPath := filepath.Join(s.home, "daemon.log")
	return map[string]string{
		"path":                           s.path,
		"type":                           "LaunchAgent",
		"stdout path":                    logPath,
		"stderr path":                    logPath,
		"minimum runtime":                "10",
		"exit timeout":                   "45",
		"spawn type":                     "daemon (3)",
		"jetsam priority":                "40",
		"jetsam memory limit (active)":   "(unlimited)",
		"jetsam memory limit (inactive)": "(unlimited)",
		"jetsamproperties category":      "daemon",
		"jetsam thread limit":            "32",
		"cpumon":                         "default",
	}
}

func validateAllowedLaunchdScalarKeys(scalars, expected map[string]string) error {
	allowed := make(map[string]bool, len(expected)+25)
	for key := range expected {
		allowed[key] = true
	}
	for _, key := range []string{
		"sanitizer flags",
		"program",
		"state",
		"runs",
		"pid",
		"active count",
		"last exit code",
		"last terminating signal",
		"last exit reason",
		"BTM uuid",
		"immediate reason",
		"forks",
		"execs",
		"initialized",
		"trampolined",
		"started suspended",
		"proxy started suspended",
		"checked allocations",
		"checked allocations reason",
		"checked allocations flags",
		"domain",
		"asid",
		"properties",
		"job state",
	} {
		allowed[key] = true
	}
	for key := range scalars {
		if !allowed[key] {
			return invalidLaunchdField(key)
		}
	}
	return nil
}

func validateLaunchdDomainASID(scalars map[string]string) error {
	asid, err := decimal(scalars["asid"], 64)
	if err != nil || asid == 0 || scalars["domain"] != "gui/"+strconv.Itoa(os.Getuid())+" ["+scalars["asid"]+"]" {
		return invalidLaunchdField("domain/asid")
	}
	return nil
}

func validateLaunchdProperties(raw string) error {
	properties := map[string]bool{}
	for property := range strings.SplitSeq(raw, " | ") {
		if properties[property] || !slices.Contains([]string{"abandon process group", "inferred program", "runatload", "managed LWCR", "has LWCR", "needs LWCR update"}, property) {
			return invalidLaunchdField("properties")
		}
		properties[property] = true
	}
	for _, required := range []string{"abandon process group", "inferred program", "runatload"} {
		if !properties[required] {
			return invalidLaunchdField("properties")
		}
	}
	return nil
}

func parseLaunchdCounters(scalars map[string]string, job *LaunchdObservation) error {
	for _, key := range []string{"runs", "active count", "forks", "execs", "initialized", "trampolined", "started suspended", "proxy started suspended"} {
		value, exists := scalars[key]
		if !exists && key != "runs" && key != "active count" {
			continue
		}
		number, e := decimal(value, 64)
		if e != nil {
			return invalidLaunchdField(key)
		}
		switch key {
		case "runs":
			job.Runs = number
		case "initialized", "trampolined":
			if number > 1 {
				return invalidLaunchdField(key)
			}
		case "started suspended", "proxy started suspended":
			if number != 0 {
				return invalidLaunchdField(key)
			}
		}
	}
	if value, exists := scalars["pid"]; exists {
		pid, e := decimal(value, 31)
		if e != nil || pid == 0 || pid > math.MaxInt32 {
			return invalidLaunchdField("pid")
		}
		job.PID = int(pid)
	}
	return nil
}

var (
	launchdOSReasonPattern = regexp.MustCompile(`^OS_REASON_[A-Z0-9_]+$`)
	launchdBTMUUIDPattern  = regexp.MustCompile(`^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$`)
	launchdCheckedAllocPat = regexp.MustCompile(`^[0-9]+ \(queried = [0-9]+\)$`)
)

func parseLaunchdDiagnostics(scalars map[string]string, job *LaunchdObservation) error {
	for key, value := range scalars {
		if err := parseLaunchdDiagnosticField(key, value, job); err != nil {
			return err
		}
	}
	return nil
}

func parseLaunchdDiagnosticField(key, value string, job *LaunchdObservation) error {
	switch key {
	case "last exit code":
		return parseLaunchdExitCode(value, job)
	case "last terminating signal":
		return parseLaunchdSignal(value, job)
	case "last exit reason":
		if !launchdOSReasonPattern.MatchString(value) {
			return invalidLaunchdField(key)
		}
		job.OSReason = value
		return nil
	default:
		return validateLaunchdDiagnosticScalar(key, value)
	}
}

func validateLaunchdDiagnosticScalar(key, value string) error {
	switch key {
	case "BTM uuid":
		if !launchdBTMUUIDPattern.MatchString(value) {
			return invalidLaunchdField(key)
		}
	case "immediate reason":
		if !slices.Contains([]string{"speculative", "non-ipc demand", "semaphore", "inefficient", "one-shot"}, value) {
			return invalidLaunchdField(key)
		}
	case "checked allocations":
		if !launchdCheckedAllocPat.MatchString(value) {
			return invalidLaunchdField(key)
		}
	case "checked allocations reason":
		if value != "no host" {
			return invalidLaunchdField(key)
		}
	case "checked allocations flags":
		if value != "0x0" {
			return invalidLaunchdField(key)
		}
	}
	return nil
}

func parseLaunchdExitCode(value string, job *LaunchdObservation) error {
	if value == "(never exited)" {
		job.NeverExited = true
		return nil
	}
	number, diagnostic, has := strings.Cut(value, ": ")
	code, e := decimal(number, 8)
	if e != nil || code > math.MaxUint8 || (has && (diagnostic == "" || ambiguousLaunchd(diagnostic))) {
		return invalidLaunchdField("last exit code")
	}
	exit := int(code)
	job.ExitCode = &exit
	return nil
}

func parseLaunchdSignal(value string, job *LaunchdObservation) error {
	description, number, ok := strings.Cut(value, ": ")
	signal, e := decimal(number, 8)
	if !ok || description == "" || ambiguousLaunchd(description) || e != nil || signal == 0 || signal > 31 {
		return invalidLaunchdField("last terminating signal")
	}
	sig := int(signal)
	job.Signal = &sig
	return nil
}

func validateLaunchdState(job *LaunchdObservation) error {
	if job.Signal != nil && (job.ExitCode != nil || job.NeverExited) {
		return invalidLaunchdField("exit history")
	}
	if job.PID != 0 && job.Runs == 0 {
		return invalidLaunchdField("pid/runs")
	}
	if err := validateLaunchdStatePID(job); err != nil {
		return err
	}
	if job.State == "not running" && !hasLaunchdExitHistory(job) && job.Runs != 0 {
		return invalidLaunchdField("idle history")
	}
	return nil
}

func validateLaunchdStatePID(job *LaunchdObservation) error {
	switch job.State {
	// xpcproxy is the native state between spawn and exec of the job's program.
	case "running", "xpcproxy":
		if job.PID == 0 || job.Runs == 0 {
			return invalidLaunchdField("state/pid")
		}
	case "not running", "spawn scheduled":
		if job.PID != 0 {
			return invalidLaunchdField("state/pid")
		}
	case "SIGTERMed":
	default:
		return invalidLaunchdField("state")
	}
	return nil
}

func hasLaunchdExitHistory(job *LaunchdObservation) bool {
	return job.ExitCode != nil || job.Signal != nil || job.OSReason != ""
}

func (s DaemonUnit) parseLaunchdBlocks(scalars map[string]string, blocks map[string][]string, job *LaunchdObservation) error {
	for key, lines := range blocks {
		if err := s.parseLaunchdBlock(key, lines, scalars, job); err != nil {
			return err
		}
	}
	return nil
}

func (s DaemonUnit) parseLaunchdBlock(key string, lines []string, scalars map[string]string, job *LaunchdObservation) error {
	switch key {
	case "LWCR":
		return nil
	case "inherited environment":
		// The login session's variables, not part of the registration.
		return nil
	case "arguments":
		if len(lines) != 3 || lines[0] != scalars["program"] || !launchdServeArguments(lines) {
			return invalidLaunchdField(key)
		}
		job.Definition.Executable = lines[0]
		return nil
	case "environment", "default environment", "semaphores":
		return s.parseLaunchdAssignmentBlock(key, lines, job)
	case "probabilistic guard malloc policy":
		return validateLaunchdGuardMallocPolicy(key, lines)
	case "resource coalition", "jetsam coalition":
		return s.validateLaunchdCoalition(key, lines)
	default:
		return invalidLaunchdField(key)
	}
}

func validateLaunchdGuardMallocPolicy(key string, lines []string) error {
	// macOS 15 prints this fixed two-entry policy block.
	values, err := blockAssignments(lines, " = ")
	if err != nil || len(values) != 2 || values["activation rate"] != "1/1000" || values["sample rate"] != "1/0" {
		return invalidLaunchdField(key)
	}
	return nil
}

func (s DaemonUnit) parseLaunchdAssignmentBlock(key string, lines []string, job *LaunchdObservation) error {
	values, err := blockAssignments(lines, " => ")
	if err != nil {
		return invalidLaunchdField(key)
	}
	switch key {
	case "environment":
		environment, err := s.parseLaunchdEnvironment(values)
		if err != nil {
			return err
		}
		job.Definition.Environment = environment
	case "default environment":
		if len(values) != 1 || values["PATH"] != "/usr/bin:/bin:/usr/sbin:/sbin" {
			return invalidLaunchdField(key)
		}
	case "semaphores":
		if len(values) != 1 || values["successful exit"] != "0" {
			return invalidLaunchdField(key)
		}
	}
	return nil
}

func (s DaemonUnit) parseLaunchdEnvironment(values map[string]string) (map[string]string, error) {
	if value, ok := values["OSLogRateLimit"]; ok && value != "64" {
		return nil, invalidLaunchdField("environment")
	}
	if values["XPC_SERVICE_NAME"] != s.name {
		return nil, invalidLaunchdField("environment")
	}
	delete(values, "OSLogRateLimit")
	delete(values, "XPC_SERVICE_NAME")
	for name, value := range values {
		if !s.acceptsLaunchdEnvironment(name, value) {
			return nil, invalidLaunchdField("environment " + name)
		}
	}
	return values, nil
}

func (s DaemonUnit) validateLaunchdCoalition(key string, lines []string) error {
	values, e := blockAssignments(lines, " = ")
	if e != nil || len(values) != 5 {
		return invalidLaunchdField(key)
	}
	id, e := decimal(values["ID"], 64)
	if e != nil || id == 0 {
		return invalidLaunchdField(key)
	}
	if _, e := decimal(values["active count"], 64); e != nil {
		return invalidLaunchdField(key)
	}
	if values["type"] != strings.TrimSuffix(key, " coalition") || values["state"] != "active" || values["name"] != s.name {
		return invalidLaunchdField(key)
	}
	return nil
}

// Recognize direct arguments or the home-manager wrapper layout. The service
// owner is responsible for the shell command; this is not shell validation.
func launchdServeArguments(arguments []string) bool {
	program := arguments[0]
	if program == "/bin/sh" {
		command := arguments[2]
		return arguments[1] == "-c" && strings.HasPrefix(command, "/bin/wait4path /nix/store && exec ") && strings.HasSuffix(command, " daemon --serve")
	}
	return filepath.IsAbs(program) && slices.Equal(arguments[1:], []string{"daemon", "--serve"})
}

type lwcrState int

const (
	lwcrFields lwcrState = iota
	lwcrRequirements
	lwcrCDHash
	lwcrCDHashList
)

type lwcrParser struct {
	fields             map[string]string
	requirements       map[string]string
	state              lwcrState
	closedRequirements bool
	closedCDHash       bool
	closedList         bool
	hashes             uint64
}

// launchctl prints this code requirement metadata in two fixed shapes: a shell
// signing requirement, and the cdhash requirement list a current macOS prints.
// Anything else is not this CLI's agent.
func validLaunchdLWCR(lines []string) bool {
	p := lwcrParser{
		fields:       map[string]string{},
		requirements: map[string]string{},
		state:        lwcrFields,
	}
	for _, line := range lines {
		if !p.step(line) {
			return false
		}
	}
	return p.accepts()
}

func (p *lwcrParser) accepts() bool {
	return p.state == lwcrFields && p.closedRequirements && len(p.fields) == 3 &&
		p.fields[`"vers"`] == "1" && p.fields[`"comp"`] == "1" && p.fields[`"ccat"`] == "0" &&
		validLaunchdRequirements(p.requirements, p.closedCDHash)
}

func (p *lwcrParser) step(line string) bool {
	switch p.state {
	case lwcrFields:
		return p.stepFields(line)
	case lwcrRequirements:
		return p.stepRequirements(line)
	case lwcrCDHash:
		return p.stepCDHash(line)
	case lwcrCDHashList:
		return p.stepCDHashList(line)
	}
	return false
}

func (p *lwcrParser) stepFields(line string) bool {
	if line == "\t\t\"reqs\" => {" {
		if len(p.fields) != 0 || p.closedRequirements {
			return false
		}
		p.state = lwcrRequirements
		return true
	}
	return launchdLWCScalar(line, "\t\t", p.fields)
}

func (p *lwcrParser) stepRequirements(line string) bool {
	switch {
	case line == "\t\t}":
		p.state, p.closedRequirements = lwcrFields, true
		return true
	case line == "\t\t\t\"cdhash\" => {" && !p.closedCDHash:
		p.state = lwcrCDHash
		return true
	default:
		return launchdLWCScalar(line, "\t\t\t", p.requirements)
	}
}

func (p *lwcrParser) stepCDHash(line string) bool {
	switch {
	case line == "\t\t\t}":
		if !p.closedList || p.hashes == 0 {
			return false
		}
		p.state, p.closedCDHash = lwcrRequirements, true
		return true
	case line == "\t\t\t\t\"$in\" => [" && !p.closedList:
		p.state = lwcrCDHashList
		return true
	default:
		return false
	}
}

func (p *lwcrParser) stepCDHashList(line string) bool {
	entry, closed := strings.CutSuffix(line, "]")
	// launchd pads out to the closing bracket with tabs, and the last
	// entry shares its line with it. Only the tabs go, so an entry
	// without a hash still reads as "index = ".
	entry = strings.TrimRight(entry, "\t")
	if entry == "" {
		if line != "\t\t\t\t]" {
			return false
		}
	} else {
		if !strings.HasPrefix(entry, "\t\t\t\t\t") || strings.HasPrefix(entry, "\t\t\t\t\t\t") {
			return false
		}
		index, value, ok := strings.Cut(strings.TrimPrefix(entry, "\t\t\t\t\t"), " = ")
		number, e := decimal(index, 31)
		if !ok || e != nil || number != p.hashes || !launchdLWCHash(strings.TrimSpace(value)) {
			return false
		}
		p.hashes++
	}
	if closed {
		p.state, p.closedList = lwcrCDHash, true
	}
	return true
}

// launchdLWCScalar reads one "key" => value line of a requirement block.
func launchdLWCScalar(line, prefix string, target map[string]string) bool {
	if !strings.HasPrefix(line, prefix) || strings.HasPrefix(line, prefix+"\t") {
		return false
	}
	key, value, ok := strings.Cut(strings.TrimPrefix(line, prefix), " => ")
	if !ok {
		return false
	}
	if _, exists := target[key]; exists {
		return false
	}
	target[key] = value
	return true
}

// launchdLWCHash accepts an absent hash or a hexadecimal hash of the lengths
// launchd may print.
func launchdLWCHash(value string) bool {
	if value == "" {
		return true
	}
	if len(value) < 2 || len(value) > 128 || len(value)%2 != 0 {
		return false
	}
	for _, r := range value {
		if !strings.ContainsRune("0123456789abcdefABCDEF", r) {
			return false
		}
	}
	return true
}

// validLaunchdRequirements accepts the shell signing requirement, or nothing
// beside the cdhash block that carries the required hashes.
func validLaunchdRequirements(requirements map[string]string, cdhash bool) bool {
	if cdhash {
		return len(requirements) == 0
	}
	return len(requirements) == 2 && requirements[`"signing-identifier"`] == `"com.apple.sh"` && requirements[`"validation-category"`] == "1"
}

// launchdRemovedProblem marks this CLI's agent that launchd still holds
// after its plist was removed. Only a bootout remains to finish the removal.
const launchdRemovedProblem = "service file removed while launchd still holds the agent; finish the removal with albedo daemon uninstall"

func (s DaemonUnit) observeLaunchd(ctx context.Context) (Observation, error) {
	observation := Observation{File: AbsentFile, Properties: map[string]string{}, Launchd: &LaunchdObservation{}}
	if err := s.inspectLaunchdFile(&observation); err != nil {
		return observation, err
	}
	done, err := s.observeLaunchdPrint(ctx, &observation)
	if err != nil || done {
		return observation, err
	}
	observation.Available = true
	observation.Launchd.Disabled, err = s.observeLaunchdDisabled(ctx)
	return observation, err
}

func (s DaemonUnit) inspectLaunchdFile(observation *Observation) error {
	info, err := os.Lstat(s.path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	observation.Info = info
	if s.declarative {
		observation.File = DeclaredFile
		return nil
	}
	if !info.Mode().IsRegular() {
		observation.File = ForeignFile
		observation.Problem = "service file is not a regular file"
		return nil
	}
	data, err := readServiceFile(s.path)
	if err != nil {
		return err
	}
	observation.Data = data
	definition, parseErr := s.parseLaunchdDefinition(data)
	if parseErr != nil {
		observation.File = ForeignFile
		observation.Problem = parseErr.Error()
	} else {
		observation.File = OwnedFile
		observation.Definition = definition
	}
	return nil
}

func (s DaemonUnit) observeLaunchdPrint(ctx context.Context, observation *Observation) (bool, error) {
	output, diagnostic, err := launchdCommand(ctx, "print", s.Target())
	if err != nil {
		return s.handleLaunchdPrintError(err, output, diagnostic, observation)
	}
	if strings.TrimSpace(diagnostic) != "" {
		return false, errors.New("unexpected launchctl print diagnostic")
	}
	loaded, err := s.parseLaunchd(output)
	if err != nil {
		return false, err
	}
	observation.Launchd = loaded
	if s.declarative {
		observation.Definition = loaded.Definition
	} else if observation.File == AbsentFile {
		// parseLaunchd has checked that launchd loaded it from this path.
		observation.Problem = launchdRemovedProblem
	}
	return false, nil
}

func (s DaemonUnit) handleLaunchdPrintError(err error, output, diagnostic string, observation *Observation) (bool, error) {
	if (errors.Is(err, exec.ErrNotFound) || errors.Is(err, os.ErrNotExist)) && observation.File == AbsentFile {
		return true, nil
	}
	absent, domainAbsent := launchdAbsent(err, output, diagnostic, s.name, os.Getuid())
	if domainAbsent {
		observation.Launchd.DomainAbsent = true
		if observation.File != AbsentFile {
			return false, errors.New("GUI domain unavailable with service file present")
		}
		return true, nil
	}
	if !absent {
		return false, fmt.Errorf("launchctl print unavailable: %w", err)
	}
	return false, nil
}

func (s DaemonUnit) observeLaunchdDisabled(ctx context.Context) (bool, error) {
	output, diagnostic, err := launchdCommand(ctx, "print-disabled", "gui/"+strconv.Itoa(os.Getuid()))
	if err != nil {
		return false, fmt.Errorf("launchctl print-disabled unavailable: %w", err)
	}
	if strings.TrimSpace(diagnostic) != "" {
		return false, errors.New("unexpected print-disabled diagnostic")
	}
	return parseDisabled(output, s.name)
}
