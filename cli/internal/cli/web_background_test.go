// --new-link relaunches a background server from web.json, so the argv it
// builds must carry every option that started it: a tailnet-https server that
// came back as --public-url would be rejected by cobra (the flags are
// exclusive), a lost --local would share it with the tailnet, and a lost --allow
// would close it to the devices it was opened to. The same file pins what a
// second albedo web does against a recorded server: attach with the same
// options, refuse different ones, and treat --allow as a set; and the links it
// prints for a published origin. e2e/scenarios/clients/web_test.py covers one round trip;
// these cover every combination of options without spawning a server each.
package cli

import (
	"bytes"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"

	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/terminal"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
	"pgregory.net/rapid"
)

func TestServeArgsCarryTheOptions(t *testing.T) {
	for _, test := range []struct {
		name    string
		want    []string
		options webui.Options
	}{
		{
			name:    "loopback",
			options: webui.Options{Port: 4317},
			want:    []string{"--serve", "--no-open", "--port", "4317"},
		},
		{
			name:    "this machine only",
			options: webui.Options{Port: 4317, Local: true},
			want:    []string{"--serve", "--no-open", "--port", "4317", "--local"},
		},
		{
			name:    "shared with networks",
			options: webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8", "100.64.0.0/10"}},
			want:    []string{"--serve", "--no-open", "--port", "4317", "--allow", "10.0.0.0/8", "--allow", "100.64.0.0/10"},
		},
		{
			name:    "shared and published",
			options: webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8"}, Public: "https://albedo.example"},
			want:    []string{"--serve", "--no-open", "--port", "4317", "--allow", "10.0.0.0/8", "--public-url", "https://albedo.example"},
		},
		{
			name:    "declared proxy",
			options: webui.Options{Port: 4317, Public: "https://albedo.example:443"},
			want:    []string{"--serve", "--no-open", "--port", "4317", "--public-url", "https://albedo.example"},
		},
		{
			name:    "tailnet https",
			options: webui.Options{Port: 4317, Public: "https://albedo.example.ts.net", TailnetHTTPS: true},
			want:    []string{"--serve", "--no-open", "--port", "4317", "--tailnet-https"},
		},
		{
			name:    "an origin that no longer parses",
			options: webui.Options{Port: 4317, Public: "ftp://albedo.example"},
			want:    []string{"--serve", "--no-open", "--port", "4317"},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			if args := serveArgs(listenerConfig{flags: test.options}); !slices.Equal(args, test.want) {
				t.Errorf("serveArgs(%+v) = %q, want %q", test.options, args, test.want)
			}
		})
	}
}

// A second albedo web attaches to the recorded gateway and prints its public
// origin. The origin gets the key only when a challenge sent through it comes
// back from this gateway: a proxy pointing at another backend gets the link
// without the key, and the signed direct link is printed beside it.
func TestBackgroundWebAttachesToTheRecordedOrigin(t *testing.T) {
	for _, test := range []struct {
		proxy  func(backend string) http.Handler
		name   string
		signed bool
	}{
		{name: "proxy to this gateway", signed: true, proxy: func(backend string) http.Handler {
			target, _ := url.Parse(backend)
			return httputil.NewSingleHostReverseProxy(target)
		}},
		{name: "proxy to another backend", proxy: func(string) http.Handler {
			return http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, "not a proof") })
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			backend := recordedWeb(t, webui.Options{Port: 4317})
			proxy := httptest.NewServer(test.proxy(backend))
			t.Cleanup(proxy.Close)
			manifest, err := webui.ReadManifest(webui.ManifestPath())
			if err != nil {
				t.Fatal(err)
			}
			manifest.Public = proxy.URL
			writeGateway(t, webui.ManifestPath(), manifest)
			var out bytes.Buffer
			var opened []string
			deps := Dependencies{Terminal: &terminal.Service{OpenBrowser: func(link string) { opened = append(opened, link) }}}
			streams := Streams{In: strings.NewReader(""), Out: &out, Err: io.Discard}
			if err = ExecuteComponent(t.Context(), WebRoot, []string{"--port", "4317"}, deps, streams); err != nil {
				t.Fatal(err)
			}
			key, err := os.ReadFile(webui.KeyPath())
			if err != nil {
				t.Fatal(err)
			}
			signedPublic, bare := proxy.URL+"/?key="+string(key), proxy.URL+"/\n"
			direct := backend + "/?key=" + string(key)
			switch printed := out.String(); {
			case test.signed && (!strings.Contains(printed, signedPublic) || !slices.Equal(opened, []string{signedPublic})):
				t.Errorf("printed %q and opened %q, want the signed public link", printed, opened)
			case !test.signed && (strings.Contains(printed, signedPublic) || !strings.Contains(printed, bare) || !strings.Contains(printed, direct) || !slices.Equal(opened, []string{direct})):
				t.Errorf("printed %q and opened %q, want the public link without the key and the signed direct link", printed, opened)
			}
			out.Reset()
			opened = nil
			if err = ExecuteComponent(t.Context(), WebRoot, []string{"--print-url"}, deps, streams); err != nil {
				t.Fatal(err)
			}
			if out.String() != direct+"\n" || len(opened) != 0 {
				t.Fatal("--print-url must emit only the direct sign-in URL and leave the browser closed")
			}
		})
	}
}

func TestBackgroundWebTreatsAllowedNetworksAsASet(t *testing.T) {
	recordedWeb(t, webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8", "100.64.0.0/10"}})
	streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
	args := []string{
		"--allow", "100.64.0.0/10",
		"--allow", "10.0.0.0",
		"--allow", "100.64.0.0/10",
	}
	if err := ExecuteComponent(t.Context(), WebRoot, args, Dependencies{}, streams); err != nil {
		t.Fatalf("the same networks in another order conflicted: %v", err)
	}
}

func TestBackgroundWebRefusesDifferentOptions(t *testing.T) {
	recordedWeb(t, webui.Options{Port: 4317})
	streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
	err := ExecuteComponent(t.Context(), WebRoot, []string{"--port", "5000"}, Dependencies{}, streams)
	if !errors.Is(err, errDifferentOptions) {
		t.Fatalf("a different port returned %v", err)
	}
	if kept, err := webui.ReadManifest(webui.ManifestPath()); err != nil || kept.PID != os.Getpid() || kept.Port != 4317 {
		t.Fatalf("web.json after the refusal: %+v, %v", kept, err)
	}
}

// A new link after an unclean exit restarts from web.json, but what the
// command selected must win over what the dead gateway recorded.
func TestRelaunchKeepsTheCommandsSelections(t *testing.T) {
	t.Setenv("ALBEDO_HOME", t.TempDir())
	keyless := true
	recorded := webui.Options{Port: 4317, Allow: []string{"0.0.0.0/0"}, BindURL: "http://0.0.0.0:4317", NoAuthOverride: &keyless}
	command := newWeb(Dependencies{})
	if err := command.ParseFlags([]string{"--new-link", "--no-auth=false", "--local", "--bind-url", "http://127.0.0.1:4317"}); err != nil {
		t.Fatal(err)
	}
	selection, err := webGatewaySelection(command, true)
	if err != nil {
		t.Fatal(err)
	}
	// The recorded gateway listened on every address without sign-in.
	wide := webui.Manifest{Options: recorded, Listen: "0.0.0.0"}
	got := relaunchOptions(command, wide, webui.Options{Port: 4317, Local: true}, selection)
	if !got.Local || len(got.Allow) != 0 || got.BindURL != "http://127.0.0.1:4317" || got.NoAuthOverride == nil || *got.NoAuthOverride {
		t.Fatalf("relaunch options %+v", got)
	}
	if err = selection.validateListener(got); err != nil {
		t.Fatal(err)
	}

	// Without explicit selections the recorded gateway comes back as it was.
	command = newWeb(Dependencies{})
	if err = command.ParseFlags([]string{"--new-link"}); err != nil {
		t.Fatal(err)
	}
	if selection, err = webGatewaySelection(command, true); err != nil {
		t.Fatal(err)
	}
	got = relaunchOptions(command, wide, webui.Options{Port: 4317}, selection)
	if !slices.Equal(serveArgs(listenerConfig{flags: got}), serveArgs(listenerConfig{flags: recorded})) {
		t.Fatalf("relaunch %q, recorded %q", serveArgs(listenerConfig{flags: got}), serveArgs(listenerConfig{flags: recorded}))
	}
}

// A no-auth choice made for a loopback gateway must not follow it onto a wider
// listener: the install refresh, the --save path and --new-link all start from
// the previous options and apply what the command changed.
func TestAnInheritedNoAuthStaysOnLoopback(t *testing.T) {
	keyless := true
	loopback := webui.Options{Port: 4317, BindURL: "http://127.0.0.1:4317", NoAuthOverride: &keyless}
	local := webui.Options{Port: 4317, Local: true, NoAuthOverride: &keyless}
	installed := webui.Options{Port: 4317, NoAuthOverride: &keyless}
	wide := webui.Options{Port: 4317, BindURL: "http://0.0.0.0:4317", Allow: []string{"10.0.0.0/8"}, NoAuthOverride: &keyless}
	widen := func(previous webui.Options, change func(*webui.Options)) webui.Options {
		next := previous
		change(&next)
		return next
	}
	given := webSelection{NoAuth: &keyless}
	for _, test := range []struct {
		selection          webSelection
		name               string
		previous, options  webui.Options
		keepsTheNoAuthMode bool
	}{
		{name: "refresh onto every address", previous: loopback, options: widen(loopback, func(o *webui.Options) { o.BindURL = "http://0.0.0.0:4317" })},
		{name: "save with networks", previous: installed, options: widen(installed, func(o *webui.Options) { o.Allow = []string{"10.0.0.0/8"} })},
		{name: "local gateway shared", previous: local, options: widen(local, func(o *webui.Options) { o.Local, o.Allow = false, []string{"10.0.0.0/8"} })},
		{name: "local gateway published", previous: local, options: widen(local, func(o *webui.Options) { o.Local, o.TailnetHTTPS = false, true })},
		{name: "explicit no-auth onto every address", previous: loopback, options: widen(loopback, func(o *webui.Options) { o.BindURL = "http://0.0.0.0:4317" }), selection: given, keepsTheNoAuthMode: true},
		{name: "loopback on another port", previous: loopback, options: widen(loopback, func(o *webui.Options) { o.Port, o.BindURL = 5000, "http://127.0.0.1:5000" }), keepsTheNoAuthMode: true},
		{name: "wide gateway unchanged", previous: wide, options: wide, keepsTheNoAuthMode: true},
		{name: "installed gateway on another port", previous: installed, options: widen(installed, func(o *webui.Options) { o.Port = 5000 }), keepsTheNoAuthMode: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			got := test.options
			limitInheritedNoAuth(test.previous, &got, test.selection)
			if explicitlyKeyless(got) != test.keepsTheNoAuthMode {
				t.Fatalf("no-auth override %v, want kept %v", got.NoAuthOverride, test.keepsTheNoAuthMode)
			}
		})
	}

	// --new-link after an unclean exit applies the same rule to the recorded
	// gateway.
	t.Setenv("ALBEDO_HOME", t.TempDir())
	for _, test := range []struct {
		args []string
		kept bool
	}{
		{[]string{"--new-link", "--bind-url", "http://0.0.0.0:4317"}, false},
		{[]string{"--new-link", "--allow", "10.0.0.0/8"}, false},
		{[]string{"--new-link", "--no-auth", "--bind-url", "http://0.0.0.0:4317"}, true},
		{[]string{"--new-link"}, true},
	} {
		command := newWeb(Dependencies{})
		if err := command.ParseFlags(test.args); err != nil {
			t.Fatal(err)
		}
		selection, err := webGatewaySelection(command, true)
		if err != nil {
			t.Fatal(err)
		}
		requested := webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8"}}
		selection.apply(&requested)
		got := relaunchOptions(command, webui.Manifest{Options: local, Listen: "127.0.0.1"}, requested, selection)
		if explicitlyKeyless(got) != test.kept {
			t.Errorf("%q relaunched with no-auth override %v, want kept %v", test.args, got.NoAuthOverride, test.kept)
		}
	}
}

// A tailnet-https gateway that died without cleaning up leaves its handler on
// the recorded port. A relaunch that stops publishing on the tailnet must
// release it and drop the https origin that came from it.
func TestARelaunchOffTheTailnetReleasesItsHandler(t *testing.T) {
	t.Setenv("ALBEDO_HOME", t.TempDir())
	recorded := webui.Options{Port: 4317, TailnetHTTPS: true, Public: "https://albedo.example.ts.net"}
	for _, test := range []struct {
		public        string
		args          []string
		tailnet, stay bool
	}{
		{args: []string{"--new-link", "--local"}},
		{args: []string{"--new-link", "--tailnet-https=false"}},
		{args: []string{"--new-link", "--public-url", "https://albedo.example"}, public: "https://albedo.example"},
		{args: []string{"--new-link", "--port", "5000"}, public: recorded.Public, tailnet: true},
		{args: []string{"--new-link"}, public: recorded.Public, tailnet: true, stay: true},
	} {
		command := newWeb(Dependencies{})
		if err := command.ParseFlags(test.args); err != nil {
			t.Fatal(err)
		}
		selection, err := webGatewaySelection(command, true)
		if err != nil {
			t.Fatal(err)
		}
		requested := webui.Options{Port: 4317}
		requested.Local, _ = command.Flags().GetBool("local")
		requested.Port, _ = command.Flags().GetInt("port")
		if public, _ := command.Flags().GetString("public-url"); public != "" {
			requested.Public = public
		}
		got := relaunchOptions(command, webui.Manifest{Options: recorded, Listen: "127.0.0.1"}, requested, selection)
		if got.Public != test.public || got.TailnetHTTPS != test.tailnet {
			t.Errorf("%q relaunched with public %q tailnet %v, want %q %v", test.args, got.Public, got.TailnetHTTPS, test.public, test.tailnet)
		}
		if staleTailnet(recorded, got) == test.stay {
			t.Errorf("%q: releases the recorded handler %v, want %v", test.args, !test.stay, test.stay)
		}
	}
}

// --new-link revokes the stored key even while a keyless gateway serves, and
// leaves that gateway running. Only a gateway that proves it wrote web.json
// can say it holds no key: on an unproven record's word, the key stays.
func TestNewLinkRevokesTheKeyBehindAKeylessGateway(t *testing.T) {
	for _, proven := range []bool{true, false} {
		t.Run(strconv.FormatBool(proven), func(t *testing.T) {
			upgradeHome(t)
			gateway := startFakeGateway(t)
			manifest := gateway.record(webui.Options{Port: 4317}, thisBuild, "127.0.0.1")
			manifest.NoAuth = true
			if !proven {
				manifest.Secret = webui.NewGatewaySecret()
			}
			writeGateway(t, webui.ManifestPath(), manifest)
			streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
			err := ExecuteComponent(t.Context(), WebRoot, []string{"--new-link", "--no-open"}, Dependencies{}, streams)
			_, statErr := os.Stat(webui.KeyPath())
			switch {
			case proven && (err != nil || !errors.Is(statErr, os.ErrNotExist)):
				t.Fatalf("a proven keyless gateway: %v, key %v", err, statErr)
			case !proven && (!errors.Is(err, errUnprovenGateway) || statErr != nil):
				t.Fatalf("an unproven keyless record: %v, key %v", err, statErr)
			}
			if !running(gateway.exited) {
				t.Fatal("the keyless gateway was stopped")
			}
			if _, err := fs.Stat(os.DirFS(config.HomeDir()), "web.log"); !errors.Is(err, fs.ErrNotExist) {
				t.Fatalf("expected no replacement gateway log: %v", err)
			}
		})
	}
}

// recordedWeb writes a live-looking web.json and key, so the real web command
// takes the attach path instead of spawning a child.
func recordedWeb(t *testing.T, options webui.Options) string {
	t.Helper()
	t.Setenv("ALBEDO_HOME", t.TempDir())
	secret := webui.NewGatewaySecret()
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == webui.IdentityPath {
			(&webui.Identity{Secret: secret, PID: os.Getpid()}).ServeHTTP(w, r)
		}
	}))
	t.Cleanup(backend.Close)
	manifest := webui.Manifest{Options: options, PID: os.Getpid(), URL: backend.URL, Secret: secret}
	if err := webui.WriteManifest(webui.ManifestPath(), manifest); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(webui.KeyPath(), []byte(strings.Repeat("ab", 24)), 0o600); err != nil {
		t.Fatal(err)
	}
	return backend.URL
}

// TestPrintWebLinks pins the links a published server prints: a tailnet https
// origin must not be followed by the direct http tailnet links, which lose the
// secure context, while a proxy on another host keeps them.
func TestPrintWebLinks(t *testing.T) {
	for _, test := range []struct {
		name, public string
		want, absent []string
	}{
		{
			name:   "tailnet https",
			public: "https://albedo.example.ts.net",
			want:   []string{"serving at https://albedo.example.ts.net/?key=key", "on the network: http://10.0.0.5:4317/?key=key"},
			absent: []string{"http://albedo.example.ts.net", "http://100.104.2.22"},
		},
		{
			name:   "another proxy",
			public: "https://public.example",
			want:   []string{"serving at https://public.example/?key=key", "on your tailnet: http://albedo.example.ts.net:4317/?key=key"},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			command := &cobra.Command{}
			var out bytes.Buffer
			command.SetOut(&out)
			previous := proveDestination
			proveDestination = func(webui.Manifest, *url.URL) bool { return true }
			t.Cleanup(func() { proveDestination = previous })
			manifest := webui.Manifest{
				Port:      4317,
				Public:    test.public,
				URL:       "http://127.0.0.1:4317",
				Names:     []string{"albedo.example.ts.net", "albedo"},
				Addresses: []string{"100.104.2.22", "10.0.0.5"},
			}
			if err := printWebLinks(command, Dependencies{}, "key", manifest, true); err != nil {
				t.Fatal(err)
			}
			for _, want := range test.want {
				if !strings.Contains(out.String(), want) {
					t.Errorf("missing %q in %q", want, out.String())
				}
			}
			for _, absent := range test.absent {
				if strings.Contains(out.String(), absent) {
					t.Errorf("printed %q in %q", absent, out.String())
				}
			}
		})
	}
}

// Every link that carries the key goes to an address that proved it reaches
// this gateway: the printed links, the link the browser opens, and the QR
// code. Every address is still printed, and when one goes without the key the
// signed direct link is printed beside it.
func TestOnlyAProvenAddressGetsTheKey(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		manifest := webui.Manifest{
			URL:       "http://127.0.0.1:4317",
			Port:      4317,
			Public:    rapid.SampledFrom([]string{"", "https://public.example", "https://albedo.example.ts.net"}).Draw(t, "public"),
			Names:     rapid.SliceOfNDistinct(rapid.SampledFrom([]string{"albedo.example.ts.net", "albedo"}), 0, 2, rapid.ID).Draw(t, "names"),
			Addresses: rapid.SliceOfNDistinct(rapid.SampledFrom([]string{"100.104.2.22", "10.0.0.5", "192.168.1.9"}), 0, 3, rapid.ID).Draw(t, "addresses"),
		}
		key := rapid.SampledFrom([]string{"", "secretkey"}).Draw(t, "key")
		listener, destinations, err := webDestinations(manifest)
		if err != nil {
			t.Fatal(err)
		}
		proven := map[string]bool{}
		for _, origin := range append([]*url.URL{listener}, originsOf(destinations)...) {
			proven[origin.String()] = rapid.Bool().Draw(t, "proven "+origin.String())
		}
		plan, err := planWebLinks(key, listener, destinations, func(origin *url.URL) bool { return proven[origin.String()] })
		if key != "" && !proven[listener.String()] {
			if !errors.Is(err, errUnprovenListener) {
				t.Fatalf("an unproven listener returned %v", err)
			}
			return
		}
		if err != nil {
			t.Fatal(err)
		}
		if len(plan.lines) != len(destinations) {
			t.Fatalf("printed %d links for %d addresses", len(plan.lines), len(destinations))
		}
		links := []string{plan.direct, plan.open, plan.qr}
		unproven := false
		for i, line := range plan.lines {
			links = append(links, line.link)
			if !proven[destinations[i].origin.String()] {
				unproven = true
			}
		}
		for _, link := range links {
			parsed, err := url.Parse(link)
			if link == "" || err != nil || key == "" || parsed.Query().Get("key") == "" {
				continue
			}
			origin := &url.URL{Scheme: parsed.Scheme, Host: parsed.Host}
			if !proven[origin.String()] {
				t.Fatalf("%s carries the key to an unproven address", link)
			}
		}
		if key != "" && unproven != (plan.direct != "") {
			t.Fatalf("unproven addresses %v, direct link %q", unproven, plan.direct)
		}
		if plan.open == "" {
			t.Fatal("no link to open")
		}
		if key != "" && plan.qr != "" && !strings.Contains(plan.qr, "key=") {
			t.Fatalf("the QR code shows %q without the key", plan.qr)
		}
	})
}

func TestTheManifestRecordsTheLinkOrigin(t *testing.T) {
	manifest := buildWebManifest(webui.Options{Port: 4317}, []string{"albedo.example.ts.net"}, []string{"100.64.0.8"}, "0.0.0.0", false, "", true, false, "dist")
	if manifest.Origin != "http://albedo.example.ts.net:4317" {
		t.Errorf("manifest.Origin = %q, want http://albedo.example.ts.net:4317", manifest.Origin)
	}
}

func originsOf(destinations []webDestination) []*url.URL {
	var origins []*url.URL
	for _, destination := range destinations {
		origins = append(origins, destination.origin)
	}
	return origins
}
