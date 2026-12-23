package webui

import (
	"encoding/json"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"pgregory.net/rapid"

	"albedo/cli/internal/testutil/property"
)

// TestManifestKeepsTheFlatWebJSONShape pins the on-disk contract: the TUI and a
// later albedo read web.json written by an earlier one, and embedding the
// options must not nest them under a key or lose a renamed field, or pid and
// url would read as zero and --stop would leave a server and its tailscale
// handler behind when web.json was written by an older albedo.
func TestManifestKeepsTheFlatWebJSONShape(t *testing.T) {
	const earlier = `{"allow":["10.0.0.0/8"],"local":true,"public":"https://albedo.example.ts.net","tailnet_https":true,"names":["albedo.example.ts.net"],"pid":42,"port":4317,"url":"http://127.0.0.1:4317"}`
	var manifest Manifest
	if err := json.Unmarshal([]byte(earlier), &manifest); err != nil {
		t.Fatal(err)
	}
	if manifest.PID != 42 || manifest.Port != 4317 || !manifest.Local || !manifest.TailnetHTTPS ||
		manifest.Public != "https://albedo.example.ts.net" ||
		manifest.URL != "http://127.0.0.1:4317" ||
		!slices.Equal(manifest.Allow, []string{"10.0.0.0/8"}) ||
		!slices.Equal(manifest.Names, []string{"albedo.example.ts.net"}) {
		t.Fatalf("read %+v", manifest)
	}
	if origin := manifest.PublicOrigin(); origin == nil || origin.String() != "https://albedo.example.ts.net" {
		t.Fatalf("public origin %v", origin)
	}

	dir := t.TempDir()
	if err := WriteManifest(filepath.Join(dir, "web.json"), Manifest{Port: 4317, Public: "https://albedo.example.ts.net", PID: 42, URL: "http://127.0.0.1:4317"}); err != nil {
		t.Fatal(err)
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = root.Close() }()
	encoded, err := root.ReadFile("web.json")
	if err != nil {
		t.Fatal(err)
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(encoded, &fields); err != nil {
		t.Fatal(err)
	}
	keys := make([]string, 0, len(fields))
	for key := range fields {
		keys = append(keys, key)
	}
	slices.Sort(keys)
	if want := []string{"pid", "port", "public", "url"}; !slices.Equal(keys, want) {
		t.Errorf("web.json keys = %q, want %q", keys, want)
	}
}

func TestLinkOriginPrefersTheReachableAddress(t *testing.T) {
	for _, test := range []struct {
		name     string
		want     string
		manifest Manifest
	}{
		{
			name:     "public origin",
			manifest: Manifest{Port: 4317, Public: "https://public.example", Names: []string{"albedo.example.ts.net"}, Addresses: []string{"100.64.0.8", "10.0.0.5"}, URL: "http://127.0.0.1:4317"},
			want:     "https://public.example",
		},
		{
			name:     "public origin on the tailnet name",
			manifest: Manifest{Port: 4317, Public: "https://albedo.example.ts.net", Names: []string{"albedo.example.ts.net"}, Addresses: []string{"100.64.0.8", "10.0.0.5"}, URL: "http://127.0.0.1:4317"},
			want:     "https://albedo.example.ts.net",
		},
		{
			name:     "tailnet name",
			manifest: Manifest{Port: 4317, Names: []string{"albedo.example.ts.net", "albedo"}, Addresses: []string{"100.64.0.8", "10.0.0.5"}, URL: "http://127.0.0.1:4317"},
			want:     "http://albedo.example.ts.net:4317",
		},
		{
			name:     "tailscale address before another shared address",
			manifest: Manifest{Port: 4317, Addresses: []string{"10.0.0.5", "100.64.0.8"}, URL: "http://127.0.0.1:4317"},
			want:     "http://100.64.0.8:4317",
		},
		{
			name:     "lan address only",
			manifest: Manifest{Port: 4317, Addresses: []string{"10.0.0.5"}, URL: "http://127.0.0.1:4317"},
			want:     "http://10.0.0.5:4317",
		},
		{
			name:     "ipv6 address",
			manifest: Manifest{Port: 4317, Addresses: []string{"fd00::5"}, URL: "http://127.0.0.1:4317"},
			want:     "http://[fd00::5]:4317",
		},
		{
			name:     "listener url",
			manifest: Manifest{Port: 4317, URL: "http://127.0.0.1:4317"},
			want:     "http://127.0.0.1:4317",
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			if origin := test.manifest.LinkOrigin(); origin != test.want {
				t.Errorf("LinkOrigin() = %s, want %s", origin, test.want)
			}
		})
	}
}

// Networks by identity, each with spellings that name it: CIDR, the
// trailing-zeros shorthand, and a host address inside the CIDR prefix.
var allowNetworks = [][]string{
	{"10.0.0.0/8", "10.0.0.0", "10.1.2.3/8"},
	{"100.64.0.0/10", "100.64.0.0/10", "100.100.1.1/10"},
	{"192.168.1.0/24", "192.168.1.0", "192.168.1.7/24"},
	{"10.0.0.174/32", "10.0.0.174"},
	{"0.0.0.0/0"},
}

func drawAllow(t *rapid.T, label string) (map[int]bool, []string) {
	chosen := rapid.SliceOfDistinct(rapid.IntRange(0, len(allowNetworks)-1), rapid.ID[int]).Draw(t, label+" networks")
	identities := map[int]bool{}
	var written []string
	for _, index := range chosen {
		identities[index] = true
		for range rapid.IntRange(1, 3).Draw(t, label+" repeats") {
			written = append(written, rapid.SampledFrom(allowNetworks[index]).Draw(t, label+" spelling"))
		}
	}
	permutation := rapid.Permutation(written).Draw(t, label+" order")
	return identities, permutation
}

// TestSameAllowComparesNetworksAsASet generates two --allow lists from a few
// networks, each written in any order, repeated, and in any spelling of the
// network. A second albedo web may attach to the first exactly when both name
// the same set of networks.
func TestSameAllowComparesNetworksAsASet(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		left, leftWritten := drawAllow(t, "left")
		right, rightWritten := drawAllow(t, "right")
		want := maps.Equal(left, right)
		if got := (Options{Allow: leftWritten}).SameAllow(Options{Allow: rightWritten}); got != want {
			t.Fatalf("SameAllow(%q, %q) = %v, want %v", leftWritten, rightWritten, got, want)
		}
	})
}
