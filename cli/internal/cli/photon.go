package cli

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"

	"github.com/spf13/cobra"
)

type photonPairing struct {
	Session        string `json:"session"`
	Recipient      string `json:"recipient"`
	AssignedNumber string `json:"assignedNumber"`
	OptedIn        bool   `json:"optedIn"`
}

func newPhoton(deps Dependencies) *cobra.Command {
	root := &cobra.Command{Use: "photon", Short: "pair iMessage with an Albedo session"}
	var phone, session, importFile string
	setup := &cobra.Command{Use: "setup", Short: "connect a Photon iMessage line", Args: cobra.NoArgs}
	setup.Flags().StringVar(&phone, "phone", "", "your iMessage phone number in E.164 form")
	setup.Flags().StringVar(&session, "session", "", "existing session ID or prefix. Without it, setup uses the saved session or starts a session in the current folder.")
	setup.Flags().StringVar(&importFile, "env-file", "", "reuse an existing line with Photon project credentials from a .env file")
	setup.RunE = func(cmd *cobra.Command, _ []string) error {
		return setupPhoton(cmd, deps, phone, session, importFile)
	}
	status := &cobra.Command{Use: "status", Short: "show the paired number and whether the daemon is receiving texts", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		return printPhotonStatus(cmd, deps)
	}}
	root.AddCommand(setup, status)
	return root
}

func savedPhotonSession() (string, error) {
	pair, err := readPhoton(config.HomeDir())
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	}
	return pair.Session, err
}

func setupPhoton(cmd *cobra.Command, deps Dependencies, phone, session, importFile string) error {
	if !internationalNumber.MatchString(phone) {
		return errors.New("--phone requires an international phone number, such as +15551234567")
	}
	var err error
	if session == "" {
		session, err = savedPhotonSession()
		if err != nil {
			return err
		}
	}
	prepared, err := deps.Application.PrepareOpen(cmd.Context(), app.OpenOptions{Workspace: deps.Workspace, SessionID: session, Fresh: session == ""})
	if err != nil {
		return err
	}
	id := prepared.Selected.ID
	pair, err := pairPhoton(cmd.Context(), cmd.ErrOrStderr(), config.HomeDir(), id, phone, importFile)
	if err != nil {
		return err
	}
	if pair.Session != id || pair.Recipient != phone {
		return errors.New("the Photon service returned a different pairing than requested")
	}
	if err = enablePhoton(cmd.Context(), prepared); err != nil {
		return err
	}
	if pair.AssignedNumber == "" {
		_, err = fmt.Fprintln(cmd.OutOrStdout(), "Pairing saved. Photon has not assigned a number yet. Run albedo photon status to check.")
		return err
	}
	if _, err = fmt.Fprintf(cmd.OutOrStdout(), "iMessage line: %s\nSession: %s\n", pair.AssignedNumber, id); err != nil {
		return err
	}
	if !pair.OptedIn {
		_, err = fmt.Fprintf(cmd.OutOrStdout(), "To opt in, send one text to %s from %s. Run albedo photon status and wait for the ready state before your first question.\n", pair.AssignedNumber, phone)
		return err
	}
	if err = waitForPhoton(cmd.Context(), prepared.Connection, pair); err != nil {
		return err
	}
	_, err = fmt.Fprintf(cmd.OutOrStdout(), "Ready. Text %s from %s.\n", pair.AssignedNumber, phone)
	return err
}

func waitForPhoton(ctx context.Context, conn *daemon.Connection, pair photonPairing) error {
	// A saved pairing can still be connecting. Do not tell the person to
	// text the line until its initial replay checkpoint has committed.
	timeout, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	ticker := time.NewTicker(500 * time.Millisecond)
	defer ticker.Stop()
	for {
		status, err := daemon.GetPhotonStatus(timeout, conn)
		if err != nil && !errors.Is(err, context.DeadlineExceeded) {
			return fmt.Errorf("checking the saved pairing: %w", err)
		}
		if err == nil && status.Ready && status.Session != nil && *status.Session == pair.Session {
			return nil
		}
		select {
		case <-timeout.Done():
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return errors.New("pairing saved; readiness is still unconfirmed. Run albedo photon status before texting")
		case <-ticker.C:
		}
	}
}

func printPhotonStatus(cmd *cobra.Command, deps Dependencies) error {
	pair, err := photonStatus(cmd.Context(), config.HomeDir())
	if err != nil {
		return err
	}
	if _, err = fmt.Fprintf(cmd.OutOrStdout(), "iMessage line: %s\nPaired phone: %s\nSession: %s\n", pair.AssignedNumber, pair.Recipient, pair.Session); err != nil {
		return err
	}
	conn, err := deps.Application.Existing(cmd.Context())
	if err != nil {
		return err
	}
	if conn == nil {
		_, err = fmt.Fprintln(cmd.OutOrStdout(), "Daemon: not running")
		return err
	}
	live, err := daemon.GetPhotonStatus(cmd.Context(), conn)
	if err != nil {
		return err
	}
	state := "State: connecting"
	if !pair.OptedIn {
		state = "State: waiting for opt-in text"
	} else if live.Ready && live.Session != nil && *live.Session == pair.Session {
		state = "State: ready"
	}
	_, err = fmt.Fprintln(cmd.OutOrStdout(), state)
	return err
}

func enablePhoton(ctx context.Context, prepared app.PreparedOpen) error {
	conn, id := prepared.Connection, prepared.Selected.ID
	settings := prepared.Settings
	var extensions []daemon.ExtensionSummary
	var err error
	if !settings.Extensions["photon"] {
		extensions, err = daemon.SelectExtension(ctx, conn, id, daemon.CapabilitySelectionRequest{Name: "photon", Scope: "global", ETag: settings.ETags["extensions"], Enabled: new(true)})
	} else {
		extensions, err = daemon.ListExtensions(ctx, conn, id)
	}
	if err != nil {
		return err
	}
	for _, ext := range extensions {
		if ext.Name != "photon" {
			continue
		}
		if ext.Quarantined != "" {
			return errors.New(ext.Quarantined)
		}
		if ext.Overridden && !ext.Enabled {
			if _, err = daemon.SelectExtension(ctx, conn, id, daemon.CapabilitySelectionRequest{Name: "photon", Scope: "session", ETag: ext.SessionETag, Enabled: new(true)}); err != nil {
				return err
			}
		}
		result, err := daemon.ReloadSession(ctx, conn, id, daemon.ReloadRequest{Target: new("session")})
		if err != nil {
			return err
		}
		if result.Session == nil || result.Session.State != "applied" {
			return errors.New(result.Message())
		}
		return nil
	}
	return errors.New("the daemon does not have the Photon extension installed")
}

type photonProject struct {
	Assigned  *string `json:"assignedNumber"`
	ID        string  `json:"projectId"`
	Secret    string  `json:"projectSecret"`
	Session   string  `json:"session"`
	Recipient string  `json:"recipient"`
}

var (
	internationalNumber = regexp.MustCompile(`^\+[1-9][0-9]{7,14}$`)
	phonePunctuation    = regexp.MustCompile(`[^+0-9]`)
)

func (p *photonProject) valid() bool {
	return p.ID != "" && p.Secret != "" && p.Session != "" && internationalNumber.MatchString(p.Recipient) && (p.Assigned == nil || internationalNumber.MatchString(*p.Assigned))
}

func openPhotonFile(home string) (*os.File, os.FileInfo, error) {
	root, err := os.OpenRoot(home)
	if err != nil {
		return nil, nil, err
	}
	defer func() { _ = root.Close() }()
	st, err := root.Lstat("photon.json")
	if err != nil {
		return nil, nil, err
	}
	if !st.Mode().IsRegular() || st.Mode().Perm()&0o077 != 0 || st.Size() > 65536 {
		return nil, nil, errors.New("invalid Photon pairing file")
	}
	f, err := root.Open("photon.json")
	if err != nil {
		return nil, nil, err
	}
	return f, st, nil
}

func readPhoton(home string) (photonProject, error) {
	var p photonProject
	f, st, err := openPhotonFile(home)
	if err != nil {
		return p, err
	}
	defer func() { _ = f.Close() }()
	current, err := f.Stat()
	if err != nil {
		return p, err
	}
	if !os.SameFile(current, st) || current.Mode().Perm()&0o077 != 0 {
		return p, errors.New("invalid Photon pairing file")
	}
	data, err := io.ReadAll(io.LimitReader(f, 65537))
	if len(data) > 65536 {
		return p, errors.New("saved Photon pairing exceeds the size limit")
	}
	if err != nil {
		return p, err
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(data, &fields) != nil || fields["assignedNumber"] == nil || json.Unmarshal(data, &p) != nil || !p.valid() {
		return p, errors.New("invalid Photon pairing")
	}
	return p, nil
}

func (p *photonProject) save(home string) error {
	data, err := json.Marshal(p) //nolint:gosec // G117: persists project credentials to a 0600 file in Albedo home
	if err != nil || !p.valid() || len(data) >= 65536 {
		return errors.New("invalid Photon pairing")
	}
	if err = os.MkdirAll(home, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(home, ".photon-*.json")
	if err != nil {
		return err
	}
	defer func() { _ = os.Remove(f.Name()) }()
	_, err = f.Write(append(data, '\n'))
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(f.Name(), filepath.Join(home, "photon.json"))
}

func photonHost(variable, fallback string) string {
	if v := os.Getenv(variable); v != "" {
		return v
	}
	return fallback
}

func dashboard() string { return photonHost("PHOTON_DASHBOARD_HOST", "https://app.photon.codes") }
func spectrum() string  { return photonHost("PHOTON_SPECTRUM_HOST", "https://spectrum.photon.codes") }

type photonResponse struct {
	header http.Header
	data   json.RawMessage
	status int
}

func hasPhotonError(raw json.RawMessage) bool {
	if len(raw) == 0 || string(raw) == "null" {
		return false
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return s != ""
	}
	return true
}

func (r photonResponse) payload() (json.RawMessage, error) {
	if r.status < 200 || r.status >= 300 || len(r.data) == 0 {
		return nil, fmt.Errorf("request to Photon failed (HTTP %d)", r.status)
	}
	var envelope struct {
		Succeed *bool           `json:"succeed"`
		Error   json.RawMessage `json:"error"`
		Data    json.RawMessage `json:"data"`
	}
	if json.Unmarshal(r.data, &envelope) == nil {
		if (envelope.Succeed != nil && !*envelope.Succeed) || hasPhotonError(envelope.Error) {
			return nil, fmt.Errorf("request to Photon failed (HTTP %d)", r.status)
		}
		if len(envelope.Data) > 0 && string(envelope.Data) != "null" {
			return envelope.Data, nil
		}
	}
	return r.data, nil
}

func photonRequest(ctx context.Context, host, path, auth string, body json.RawMessage) (photonResponse, error) {
	var result photonResponse
	baseURL, err := parsePhotonAPIHost(host)
	if err != nil {
		return result, err
	}
	req, err := newPhotonHTTPRequest(ctx, baseURL, path, auth, body)
	if err != nil {
		return result, err
	}
	client := http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		return result, errors.New("unable to reach Photon API")
	}
	defer func() { _ = resp.Body.Close() }()
	result.status = resp.StatusCode
	result.header = resp.Header
	var raw json.RawMessage
	if json.NewDecoder(io.LimitReader(resp.Body, 8<<20)).Decode(&raw) == nil && string(raw) != "null" {
		result.data = raw
	}
	return result, nil
}

func parsePhotonAPIHost(host string) (*url.URL, error) {
	parsed, err := url.Parse(host)
	if err != nil || parsed.Host == "" || parsed.User != nil {
		return nil, errors.New("invalid Photon API host")
	}
	hostname := parsed.Hostname()
	localHTTP := parsed.Scheme == "http" && (hostname == "127.0.0.1" || hostname == "::1" || hostname == "localhost")
	if parsed.Scheme != "https" && !localHTTP {
		return nil, errors.New("use HTTPS for the Photon API")
	}
	return parsed, nil
}

func newPhotonHTTPRequest(ctx context.Context, baseURL *url.URL, path, auth string, body json.RawMessage) (*http.Request, error) {
	method := http.MethodGet
	var payload io.Reader = http.NoBody
	if body != nil {
		method = http.MethodPost
		payload = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, baseURL.Scheme+"://"+baseURL.Host+path, payload)
	if err != nil {
		return nil, err
	}
	if auth != "" {
		req.Header.Set("Authorization", auth)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	return req, nil
}

func photonJSON(ctx context.Context, host, path, auth string, body json.RawMessage) (json.RawMessage, error) {
	r, err := photonRequest(ctx, host, path, auth, body)
	if err != nil {
		return nil, err
	}
	return r.payload()
}

func photonItems(raw json.RawMessage, keys ...string) ([]json.RawMessage, bool) {
	var list []json.RawMessage
	if json.Unmarshal(raw, &list) == nil && list != nil {
		return list, true
	}
	var obj map[string]json.RawMessage
	if json.Unmarshal(raw, &obj) != nil {
		return nil, false
	}
	for _, k := range keys {
		var nested []json.RawMessage
		if len(obj[k]) > 0 && json.Unmarshal(obj[k], &nested) == nil && nested != nil {
			return nested, true
		}
	}
	return nil, false
}

type photonUser struct {
	PhoneNumber         string `json:"phoneNumber"`
	AssignedPhoneNumber string `json:"assignedPhoneNumber"`
	Meta                struct {
		OptIn json.RawMessage `json:"opt_in"`
	} `json:"meta"`
}

func opted(user *photonUser) bool {
	if user == nil || len(user.Meta.OptIn) == 0 || string(user.Meta.OptIn) == "null" {
		return false
	}
	var b bool
	if json.Unmarshal(user.Meta.OptIn, &b) == nil {
		return b
	}
	var n float64
	if json.Unmarshal(user.Meta.OptIn, &n) == nil {
		return n != 0
	}
	var s string
	if json.Unmarshal(user.Meta.OptIn, &s) == nil {
		return s != ""
	}
	return true
}

func (p *photonProject) user(ctx context.Context, create bool) (*photonUser, error) {
	auth := "Basic " + base64.StdEncoding.EncodeToString([]byte(p.ID+":"+p.Secret))
	path := "/projects/" + url.PathEscape(p.ID) + "/users/"
	value, err := photonJSON(ctx, spectrum(), path, auth, nil)
	if err != nil {
		return nil, err
	}
	users, ok := photonItems(value, "users", "items")
	if !ok {
		return nil, errors.New("invalid Photon user list")
	}
	var match *photonUser
	for _, v := range users {
		var u photonUser
		if json.Unmarshal(v, &u) != nil {
			continue
		}
		if phonePunctuation.ReplaceAllString(u.PhoneNumber, "") == p.Recipient {
			if opted(&u) {
				return &u, nil
			}
			if match == nil {
				match = &u
			}
		}
	}
	if match != nil || !create {
		return match, nil
	}
	body, err := json.Marshal(map[string]string{"type": "shared", "phoneNumber": p.Recipient})
	if err != nil {
		return nil, err
	}
	value, err = photonJSON(ctx, spectrum(), path, auth, body)
	if err != nil {
		return nil, err
	}
	var wrapped struct {
		User *photonUser `json:"user"`
	}
	if err := json.Unmarshal(value, &wrapped); err != nil {
		return nil, err
	}
	if wrapped.User != nil {
		return wrapped.User, nil
	}
	var created photonUser
	if err := json.Unmarshal(value, &created); err != nil {
		return nil, err
	}
	return &created, nil
}

func (p *photonProject) public(u *photonUser) photonPairing {
	assigned := ""
	if u != nil {
		assigned = u.AssignedPhoneNumber
	}
	n := phonePunctuation.ReplaceAllString(assigned, "")
	switch {
	case internationalNumber.MatchString(n):
		p.Assigned = &n
	case p.Assigned != nil:
		n = *p.Assigned
	default:
		n = ""
	}
	return photonPairing{Session: p.Session, Recipient: p.Recipient, AssignedNumber: n, OptedIn: opted(u)}
}

func photonStatus(ctx context.Context, home string) (photonPairing, error) {
	p, err := readPhoton(home)
	if errors.Is(err, os.ErrNotExist) {
		return photonPairing{}, errors.New("no saved Photon session; run albedo photon setup")
	}
	if err != nil {
		return photonPairing{}, err
	}
	u, err := p.user(ctx, false)
	return p.public(u), err
}

type photonProjectSummary struct {
	Name string `json:"name"`
}

func authorizePhotonToken(ctx context.Context, host string, response photonResponse) (string, []photonProjectSummary, error) {
	for _, candidate := range photonTokenCandidates(response) {
		if auth, projects, ok := tryAuthorizePhotonToken(ctx, host, candidate); ok {
			return auth, projects, nil
		}
	}
	return "", nil, errors.New("device login returned no token authorized to manage projects")
}

func photonTokenCandidates(response photonResponse) []string {
	var parsed struct {
		AccessToken      string `json:"access_token"`
		AccessTokenCamel string `json:"accessToken"`
		Session          struct {
			AccessToken string `json:"access_token"`
		} `json:"session"`
		Data struct {
			AccessToken      string `json:"access_token"`
			AccessTokenCamel string `json:"accessToken"`
		} `json:"data"`
	}
	_ = json.Unmarshal(response.data, &parsed)
	return []string{
		parsed.AccessToken,
		parsed.AccessTokenCamel,
		parsed.Session.AccessToken,
		parsed.Data.AccessToken,
		parsed.Data.AccessTokenCamel,
		response.header.Get("Set-Auth-Token"),
	}
}

func tryAuthorizePhotonToken(ctx context.Context, host, candidate string) (string, []photonProjectSummary, bool) {
	token := strings.TrimSpace(candidate)
	if len(token) >= 7 && strings.EqualFold(token[:7], "Bearer ") {
		token = strings.TrimSpace(token[7:])
	}
	if token == "" {
		return "", nil, false
	}
	auth := "Bearer " + token
	sessionRaw, err := photonJSON(ctx, host, "/api/auth/get-session", auth, nil)
	if err != nil {
		return "", nil, false
	}
	var session struct {
		User map[string]json.RawMessage `json:"user"`
	}
	if json.Unmarshal(sessionRaw, &session) != nil || len(session.User) == 0 {
		return "", nil, false
	}
	projectsRaw, err := photonJSON(ctx, host, "/api/projects/", auth, nil)
	if err != nil {
		return "", nil, false
	}
	projects, ok := parsePhotonProjectSummaries(projectsRaw)
	if !ok {
		return "", nil, false
	}
	return auth, projects, true
}

func parsePhotonProjectSummaries(raw json.RawMessage) ([]photonProjectSummary, bool) {
	list, ok := photonItems(raw, "projects", "items")
	if !ok {
		return nil, false
	}
	projects := make([]photonProjectSummary, 0, len(list))
	for _, item := range list {
		var summary photonProjectSummary
		if json.Unmarshal(item, &summary) == nil {
			projects = append(projects, summary)
		}
	}
	return projects, true
}

type photonDeviceCode struct {
	VerificationURIComplete string  `json:"verification_uri_complete"`
	VerificationURI         string  `json:"verification_uri"`
	DeviceCode              string  `json:"device_code"`
	UserCode                string  `json:"user_code"`
	ExpiresIn               float64 `json:"expires_in"`
	Interval                float64 `json:"interval"`
}

func photonLogin(ctx context.Context, out io.Writer) (string, []photonProjectSummary, error) {
	host := dashboard()
	code, link, err := requestPhotonDeviceCode(ctx, host)
	if err != nil {
		return "", nil, err
	}
	if _, err = fmt.Fprintf(out, "Open %s and approve code %s.\n", link, code.UserCode); err != nil {
		return "", nil, err
	}
	return pollPhotonDeviceToken(ctx, host, code)
}

func requestPhotonDeviceCode(ctx context.Context, host string) (photonDeviceCode, string, error) {
	codeBody, err := json.Marshal(map[string]string{"client_id": "photon-cli", "scope": "openid profile email"})
	if err != nil {
		return photonDeviceCode{}, "", err
	}
	value, err := photonJSON(ctx, host, "/api/auth/device/code", "", codeBody)
	if err != nil {
		return photonDeviceCode{}, "", err
	}
	var code photonDeviceCode
	if err = json.Unmarshal(value, &code); err != nil {
		return photonDeviceCode{}, "", err
	}
	link := code.VerificationURIComplete
	if link == "" {
		link = code.VerificationURI
	}
	parsedLink, err := url.Parse(link)
	expected, _ := url.Parse(host)
	if err != nil || parsedLink.Scheme != expected.Scheme || !strings.EqualFold(parsedLink.Host, expected.Host) || parsedLink.User != nil || code.DeviceCode == "" || code.UserCode == "" {
		return photonDeviceCode{}, "", errors.New("invalid Photon device login")
	}
	return code, link, nil
}

func pollPhotonDeviceToken(ctx context.Context, host string, code photonDeviceCode) (string, []photonProjectSummary, error) {
	expiresIn := code.ExpiresIn
	if expiresIn <= 0 {
		expiresIn = 300
	}
	deadline := time.Now().Add(time.Duration(expiresIn) * time.Second)
	pollSeconds := code.Interval
	if pollSeconds == 0 {
		pollSeconds = 5
	}
	interval := time.Duration(max(1, pollSeconds)) * time.Second
	tokenBody, err := json.Marshal(map[string]string{
		"client_id":   "photon-cli",
		"device_code": code.DeviceCode,
		"grant_type":  "urn:ietf:params:oauth:grant-type:device_code",
	})
	if err != nil {
		return "", nil, err
	}
	for time.Now().Add(interval).Before(deadline) {
		select {
		case <-ctx.Done():
			return "", nil, ctx.Err()
		case <-time.After(interval):
		}
		response, err := photonRequest(ctx, host, "/api/auth/device/token", "", tokenBody)
		if err != nil {
			return "", nil, err
		}
		backoff, retry, err := photonTokenPollStatus(response)
		if err != nil {
			return "", nil, err
		}
		if retry {
			interval += backoff
			continue
		}
		return authorizePhotonToken(ctx, host, response)
	}
	return "", nil, errors.New("device login timed out")
}

func photonTokenPollStatus(response photonResponse) (time.Duration, bool, error) {
	if response.status == http.StatusTooManyRequests {
		return 10 * time.Second, true, nil
	}
	if response.status/100 == 2 {
		return 0, false, nil
	}
	var failure struct {
		Error   string `json:"error"`
		Message string `json:"message"`
	}
	_ = json.Unmarshal(response.data, &failure)
	message := failure.Error
	if message == "" {
		message = failure.Message
	}
	switch message {
	case "slow_down":
		return 5 * time.Second, true, nil
	case "authorization_pending":
		return 0, true, nil
	default:
		return 0, false, fmt.Errorf("device approval failed (HTTP %d)", response.status)
	}
}

func (p *photonProject) create(ctx context.Context, out io.Writer, home string) error {
	auth, projects, err := photonLogin(ctx, out)
	if err != nil {
		return err
	}
	for _, pr := range projects {
		if strings.EqualFold(pr.Name, "Albedo") {
			return errors.New("an Albedo project exists; supply its PHOTON_PROJECT_ID and PHOTON_PROJECT_SECRET")
		}
	}
	createBody, err := json.Marshal(struct {
		Name          string `json:"name"`
		Location      string `json:"location"`
		Template      bool   `json:"template"`
		Observability bool   `json:"observability"`
	}{
		Name:          "Albedo",
		Location:      "United States",
		Template:      false,
		Observability: false,
	})
	if err != nil {
		return err
	}
	data, err := photonJSON(ctx, dashboard(), "/api/projects", auth, createBody)
	if err != nil {
		return err
	}
	var created struct {
		ID string `json:"id"`
	}
	if err = json.Unmarshal(data, &created); err != nil {
		return err
	}
	p.ID = created.ID
	if p.ID == "" {
		return errors.New("missing project ID in Photon response")
	}
	secretRaw, err := photonJSON(ctx, dashboard(), "/api/projects/"+url.PathEscape(p.ID)+"/regenerate-secret", auth, json.RawMessage(`{}`))
	if err != nil {
		return err
	}
	var secret struct {
		ProjectSecret string `json:"projectSecret"`
	}
	if err := json.Unmarshal(secretRaw, &secret); err != nil {
		return err
	}
	if strings.TrimSpace(secret.ProjectSecret) == "" {
		return errors.New("missing project secret in Photon response")
	}
	p.Secret = secret.ProjectSecret
	return p.save(home)
}

func pairPhoton(ctx context.Context, out io.Writer, home, session, phone, envFile string) (photonPairing, error) {
	previous, id, secret, err := resolvePhotonCredentials(home, envFile)
	if err != nil {
		return photonPairing{}, err
	}
	project := photonProject{Session: session, Recipient: phone, ID: id, Secret: secret}
	if previous.ID == id && previous.Recipient == phone {
		project.Assigned = previous.Assigned
	}
	if project.ID == "" {
		if err = project.create(ctx, out, home); err != nil {
			return photonPairing{}, err
		}
	}
	user, err := project.user(ctx, envFile == "")
	if err != nil {
		return photonPairing{}, err
	}
	pair := project.public(user)
	if envFile != "" && (user == nil || project.Assigned == nil) {
		return photonPairing{}, errors.New("this phone has no assigned iMessage number in the Photon project")
	}
	return pair, project.save(home)
}

func resolvePhotonCredentials(home, envFile string) (photonProject, string, string, error) {
	if envFile != "" {
		id, secret, err := readPhotonEnvCredentials(envFile)
		return photonProject{}, id, secret, err
	}
	id, secret := os.Getenv("PHOTON_PROJECT_ID"), os.Getenv("PHOTON_PROJECT_SECRET")
	previous, err := readPhoton(home)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return photonProject{}, "", "", err
	}
	if (id == "") != (secret == "") {
		return photonProject{}, "", "", errors.New("configure both PHOTON_PROJECT_ID and PHOTON_PROJECT_SECRET")
	}
	if id == "" {
		id, secret = previous.ID, previous.Secret
	}
	return previous, id, secret, nil
}

func readPhotonEnvCredentials(envFile string) (string, string, error) {
	data, err := os.ReadFile(envFile) //nolint:gosec // G304: user-supplied --env-file credential file
	if err != nil {
		return "", "", err
	}
	vars, err := parsePhotonEnvVars(string(data))
	if err != nil {
		return "", "", err
	}
	id, secret := vars["PHOTON_PROJECT_ID"], vars["PHOTON_PROJECT_SECRET"]
	if id == "" || secret == "" {
		return "", "", errors.New("credentials file must contain PHOTON_PROJECT_ID and PHOTON_PROJECT_SECRET")
	}
	return id, secret, nil
}

func parsePhotonEnvVars(content string) (map[string]string, error) {
	vars := map[string]string{}
	lines := strings.Split(content, "\n")
	for index := 0; index < len(lines); index++ {
		key, rawValue, ok := strings.Cut(strings.TrimPrefix(strings.TrimSpace(lines[index]), "export "), "=")
		if !ok {
			continue
		}
		value, nextIndex, err := parsePhotonEnvValue(lines, index, strings.TrimSpace(rawValue))
		if err != nil {
			return nil, err
		}
		index = nextIndex
		vars[strings.TrimSpace(key)] = value
	}
	return vars, nil
}

func parsePhotonEnvValue(lines []string, index int, raw string) (string, int, error) {
	if raw == "" || !strings.ContainsRune("\"'`", rune(raw[0])) {
		unquoted, _, _ := strings.Cut(raw, "#")
		return strings.TrimSpace(unquoted), index, nil
	}
	quote := raw[0]
	value := raw
	end := strings.IndexByte(value[1:], quote)
	for end < 0 && index+1 < len(lines) {
		index++
		value += "\n" + lines[index]
		end = strings.IndexByte(value[1:], quote)
	}
	if end < 0 {
		return "", index, errors.New("invalid quoted Photon credential")
	}
	return value[1 : end+1], index, nil
}
