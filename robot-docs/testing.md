# Test execution

Run repository scripts from the root inside
[`nix develop`](../nix/devShells.nix). Use [the gate](#the-gate) before
committing. Keep the default selection locally unless you need the full CI run.

The [default development shell](../nix/devShells.nix) looks for `mbx` on `PATH`.
If its installation includes the executable `libexec/mbx/cargo` shim, the shell
runs the pinned Cargo through it so worktrees can reuse compiled dependencies.
Otherwise the shell uses Cargo directly. CI shells skip this hook.
[Albedo jobs](../extensions/mbx/README.md) keep their own Cargo wrapper and
`ALBEDO_NO_MBX` opt-out.

## Choose checks

Run the affected suites and the checks below. Passing named suites to
`./test.sh` skips static checks, so run `test/quick.sh` separately when
selecting suites directly. Use `nix fmt` to apply the
[formatters](../nix/treefmt.nix) if `format` fails.

- For Gleam, run `(cd apps/albedo && gleam check)` and
  `test/quick.sh format gleam-lint packages marmot`. Select suites such as
  `./test.sh gleam packages` (and `lint-rules` when changing `tools/lint`).
- For Python, run
  `test/quick.sh format python-types python-type-lint python-complexity python-dead-code python-layers`,
  plus `uv-lock` when changing Python manifests or locks.
- For Go and OpenAPI codegen, keep Go and gopls from the same development shell.
  Run `test/quick.sh go-lint go-deadcode`, `./test.sh go` and
  [`python3 test/checks/gopls_all.py`](../test/checks/gopls_all.py), plus
  `gomod2nix-lock` when changing Go modules and `api-generated` with
  `./test.sh apigen` when changing the OpenAPI specification or generator.
- For the web client, run `test/quick.sh format web-generated` and
  `./test.sh web web-check`.
- For the renderer and iroh helper, run `./test.sh rust`.
- When adding or editing property tests in any language, run
  `test/quick.sh property-wrappers`.
- For prose alone, run `test/quick.sh format docs-links` and `git diff --check`.

For changes to Nix files, dependency manifests or locks, shipments or packaged
assets, also run the [Nix workflow](../.tangled/workflows/nix.yml) checks before
committing. Run
`nix flake check --all-systems --no-build --option allow-import-from-derivation false`,
[`python3 test/checks/ci/nix_cross_tools.py`](../test/checks/ci/nix_cross_tools.py),
`nix-instantiate default.nix -A default --option allow-import-from-derivation false`,
`nix flake check -L` and `nix build` for the affected packages.

The cross-tools check fails when a package or development shell of any supported
system needs a compiler built for another platform, such as the GCC in
`pkgsCross` and `pkgsStatic`. Public caches lack those for some systems, so an
install there would compile them. The check reads the build graph without
building it, so a warm local store or cache cannot hide the problem. It does not
detect other expensive builds, such as a native compiler with an override. CI
runs it on every push. The other Nix checks run only when the last commit of a
push changes a Nix input, because Tangled does not give a workflow the commit
the branch was on before.

### Model tool reference

When adding, removing or renaming a shipped extension or changing a tool schema,
Python binding instruction, model-callable command or bundled skill,
[regenerate the reference](../docs/model-tools.md). Run
`test/quick.sh model-tools` and compare the changed sections with what the
session receives. The check compares generated sections, so it cannot detect a
contribution missing from the
[generator](../apps/albedo/test/albedo/manual/model_tools.gleam) itself. Include
contributions added during startup or session preparation. For workspace or MCP
tools, document how the model discovers names and schemas at runtime.

## Test tiers

The [test policy](writing-tests.md) puts each check in the cheapest tier that
can observe its defect, and
[limits tier 4](writing-tests.md#write-an-end-to-end-scenario-only-as-a-last-resort)
to a short list of integration points. This table maps each tier to where it
runs:

| Tier                           | What it checks                                   | Where it lives                                                                            | Gate suite                                                                                                           |
| ------------------------------ | ------------------------------------------------ | ----------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------- |
| 1. Pure logic                  | One function, by example or property             | `apps/albedo/test`, each package's `test/`, Go `_test.go`, `native/render`, `native/iroh` | `gleam`, `packages`, `go`, `rust` (runs `native/render` and `native/iroh` Cargo suites concurrently as a unit suite) |
| 2. State machines in process   | Operation sequences against a model              | the same places                                                                           | the same suites                                                                                                      |
| 3. Contracts across a boundary | One language's encoder against another's decoder | [test/contract](../test/contract)                                                         | `contracts`                                                                                                          |
| 4. The real daemon             | Wiring only the assembled system has             | [e2e](../e2e/README.md), `extensions/<name>/e2e`, `cli/test/e2e`                          | `python e2e`, `go e2e`                                                                                               |

## Fake daemons in Go

[`testwire.NewDaemon`](../cli/internal/testutil/testwire/exchange.go) starts the
fake daemon for a Go unit test and checks every exchange against
[`docs/openapi.yaml`](../docs/openapi.yaml). That validation checks the route,
query and required header parameters, request body, status, and JSON, problem,
or streamed response. Any drift fails the test at cleanup, so a client request
the daemon would refuse fails in the unit test and fixtures cannot drift from
what the daemon sends.

A fake that serves live streams uses
[`testwire.NewDaemonWithEvents`](../cli/internal/testutil/testwire/exchange.go)
with a [`FollowHandler`](../cli/internal/testutil/testwire/events.go). Each
follow receives a [`FollowCommand`](../cli/internal/testutil/testwire/events.go)
and writes WebSocket batches directly through
[`FollowStream`](../cli/internal/testutil/testwire/events.go), while
[`Checker.Events`](../cli/internal/testutil/testwire/events.go) validates every
written batch against `SessionBatch` or `CollectionBatch`. Use
[`testwire.Events`](../cli/internal/testutil/testwire/events.go) on a plain
`httptest` fake when a test needs to skip schema checks, and call
`FollowStream.Abort` to drop the socket abruptly.

Return refusals with `testwire.WriteProblem`. The Go end-to-end suite checks its
requests to the real daemon with the same validator through `Checker.Transport`.

Use a plain `httptest` server only for a fake that deliberately returns
responses no daemon would send, such as a malformed batch, an older protocol, or
an extension route left to its declaration. Explain that reason in a comment.

## Seeds and budgets

Every property library runs under one seed and budget convention, implemented
through its language wrapper:

- `ALBEDO_PROPERTY_SEED` controls the RNG seed. When unset, the wrapper runs the
  gate's fixed seed so the gate tries the same cases on every run. Set it to
  `random` to draw a fresh seed, or to an integer to run that seed.
- `ALBEDO_PROPERTY_CASES` sets the cases per property. When unset, each property
  runs its own small gate budget.
- Every wrapper prints the seed with the shrunk counterexample on failure so the
  log alone reproduces it.
- Checks that confirm a model's generator reached the target interactions are
  tuned to the gate's seed and budget. Enforce those counts only there, because
  another seed that misses an event has found no defect. In Go,
  [`property.AtGate`](../cli/internal/testutil/property/property.go) reports
  that run.

Use only the project-approved property libraries, and call them only through
their wrappers.
[test/checks/property_wrappers.py](../test/checks/property_wrappers.py), run by
[test/quick.sh](../test/quick.sh), rejects direct library calls and unapproved
libraries. The [test policy](writing-tests.md#use-the-property-frameworks)
states when a test must be a property:

- **Gleam.**
  [`albedo_property.run`](../packages/albedo_property/src/albedo_property.gleam)
  wraps `qcheck.run` and takes the property's gate budget. Add `albedo_property`
  and `qcheck` under a package's `[dev_dependencies]`, then run
  `test/packages.sh sync <name>` to lock them. A failure message starts with
  `property failed with ALBEDO_PROPERTY_SEED=<n> ALBEDO_PROPERTY_CASES=<n>`. For
  a property or model that outlasts eunit's default limit, return
  `albedo_property.within(seconds, body)` from a function named `..._test_`
  instead of building eunit's timeout tuple yourself. Draw operation histories
  for a model with `albedo_property.sequence(choices, min, max)`, not
  `qcheck.generic_list` over `qcheck.from_weighted_generators`, because qcheck
  chains each case's seed into the next and a gate budget then sees fewer
  histories and fewer operation values.
- **Python.** Import
  [test/hypothesis_profiles.py](../test/hypothesis_profiles.py) before using
  Hypothesis. That module loads either the `gate` profile, which is derandomized
  with no example database, or the `discovery` profile, which keeps its example
  database under `$ALBEDO_TEST_TMP/hypothesis` and never in the tree. Set a
  smaller gate budget with
  `@settings(max_examples=hypothesis_profiles.cases(n))`. Hypothesis is a
  test-only dependency group of the [kernel project](../python/pyproject.toml),
  so the development shell's `python3` has it while the shipped kernel
  environment does not ([python/package.nix](../python/package.nix)).
- **Go.** Call [`property.Check`](../cli/internal/testutil/property/property.go)
  in place of `rapid.Check`, and import it only from `_test.go` files. It maps
  the environment variables to rapid's `-rapid.seed` and `-rapid.checks`,
  letting explicit CLI flags win when given, and turns off rapid's fail files.
  rapid prints the seed and the shrunk value.
- **Web.** Call `check` from
  [web/scripts/property.mjs](../web/scripts/property.mjs) with a fast-check
  property and its gate budget in place of `fc.assert`. It maps the environment
  variables to fast-check's `seed` and `numRuns`. fast-check is a development
  dependency of [web/package.json](../web/package.json) and never reaches the
  build.
- **Rust.** Build a property's config with `crate::property::config(gate_cases)`
  from [native/render/src/property.rs](../native/render/src/property.rs) or
  [native/iroh/src/property.rs](../native/iroh/src/property.rs). Each wrapper
  sets proptest's `rng_seed` and `cases` and turns off `proptest-regressions`
  files. It also prints the seed, which `cargo test` shows only for a failing
  test.

### Counterexamples

Commit each shrunk counterexample as a named example test beside the property,
in the cheapest tier that fails on it. Do not commit a library's own failure
store, such as Hypothesis's database, rapid's `testdata/rapid` fail files, or
proptest's `proptest-regressions`. A later generator change may stop producing
the case, and the named test still checks it.

## Cross-language contracts

[test/contract/run.py](../test/contract/run.py) checks each wire format that two
languages share, running in the gate as the `contracts` suite. Run
`python3 test/contract/run.py [contract ...]` from the repository root inside
`nix develop`.

Each side runs one peer process for the whole run, and generated cases cross in
batches with one round trip per batch:

- The Gleam-driven properties run in one `erl` from
  [`albedo/contract/runner`](../apps/albedo/test/albedo/contract/runner.gleam)
  and start one Python peer, [test/contract/peer.py](../test/contract/peer.py).
- The Python-driven properties live in `test/contract/*_test.py` files, and each
  module starts one Gleam peer, `runner.serve`, through
  [test/contract/support.py](../test/contract/support.py).

The two peers frame each JSON message with a 4-byte length.
[support.py](../test/contract/support.py) describes the requests, and shrinking
also runs against the live peer. The runner loads beams from
[test/beams.py](../test/beams.py), which returns the gate's daemon snapshot when
`ALBEDO_TEST_DAEMON` names one or builds the checkout through `albedo-build`
first. Use `beams.py` in any test that runs its own `erl` so a test never loads
beams older than the source.

### `kernel_frames`

The `kernel_frames` contract checks the kernel link. The daemon's frames come
from `wire.encode` inside `wire.envelope`
([wire.gleam](../apps/albedo/src/albedo/kernel/protocol/wire.gleam)), and the
kernel reads them as its link session does with `albedo_link.read_frame` and
`albedo_protocol.parse_incoming`. The kernel's packets come from `albedo_link`
and are read by `wire.decode` and `frame.read`. The contract checks four rules:

- The kernel accepts every daemon frame and packet, and re-encoding reads back
  as the same value. Execute frames carry all settings, including explicit
  nulls. The optional `cell_metrics_v1` hint appears only on opt-in, as `true`.
- The daemon reads every kernel frame type with its sequence, ack, kind, and
  binary payload, and the frame's value survives the daemon's decode and encode.
- The kernel rejects any daemon frame that has a missing or mistyped required
  field, an unknown type, a cut, or an oversized length, without crashing.
- No malformed packet crashes the daemon's reader, including truncation, wrong
  binary sizes, NaN, lone surrogates, deep nesting, and trailing bytes.

### `similarity`

The `similarity` contract checks that
[`similarity.at_least`](../apps/albedo/src/albedo/agent/model_loop/similarity.gleam)
matches `difflib.SequenceMatcher(None, a, b).ratio() >= threshold`, autojunk
included, at and on either side of each pair's ratio. Repetition detection
depends on that ratio.

### `openapi_encodings`

The `openapi_encodings` contract checks the daemon's wire encoders against
[`docs/openapi.yaml`](../docs/openapi.yaml). Its Gleam side,
[`openapi_encodings.gleam`](../apps/albedo/test/albedo/contract/openapi_encodings.gleam),
generates session events across their variants, decodes and re-encodes them with
the [generated Gleam codecs](../packages/albedo_wire/README.md), and sends the
original encodings with the component schema they claim. The Python side hands
each batch to one Go process,
[`wirecheck`](../cli/internal/testutil/testwire/wirecheck/main.go), which
validates with the same
[`testwire.Contract`](../cli/internal/testutil/testwire/openapi.go) the Go
end-to-end suite uses for live responses. Extend the session event generators
when a variant or field changes.

### `skill_mentions`

The `skill_mentions` contract checks that the TUI and web composers offer skill
completion at the exact positions where the daemon reads a mention
([mentions.gleam](../packages/albedo_sdk/src/albedo_sdk/skills/mentions.gleam)).
Its Python side,
[skill_mentions_test.py](../test/contract/skill_mentions_test.py), generates
drafts containing fences, indented code, inline code, escapes, and astral text
that end in a typed mention.

The Gleam peer returns the completed names that the daemon reads. One Go process
([mentioncheck](../cli/internal/tui/chat/mentioncheck/main.go)) and one Node
process ([skill-mentions-check.mjs](../web/scripts/skill-mentions-check.mjs))
report where each composer offers completion, measured in runes and in UTF-16
units.

### `pairing_addresses`

The `pairing_addresses` contract checks the pairing addresses the daemon accepts
([pairing.gleam](../apps/albedo/src/albedo/http/iroh/pairing.gleam)) across
every component that parses them. Its Python side,
[pairing_addresses_test.py](../test/contract/pairing_addresses_test.py),
generates web addresses and relays. The daemon peer returns both its policy
result alone and the result with the pairing helper's check added. The helper
may refuse what the policy accepts only for a host with an `xn--` label.

One Go process ([pairlinkcheck](../cli/internal/cli/pairlinkcheck/main.go))
builds the invitation link from each accepted web address. One Node process
([pairing_browsers.mjs](../test/contract/pairing_browsers.mjs)) opens each link
in every browser engine that starts, checking that each reads the same page and
invitation. The pairing helper, `albedo-iroh relay`, reads each accepted relay
and must write it as the daemon does. The test uses `ALBEDO_IROH_BIN` when set,
and otherwise builds the helper with
[test/iroh-helper.sh](../test/iroh-helper.sh).

The browser run needs `PLAYWRIGHT_MODULE` from the development shell. Chromium
uses `CHROME` or `chrome-headless-shell` on `PATH`. Firefox and WebKit start
only when `PLAYWRIGHT_BROWSERS_PATH` names the Playwright browsers, such as the
path printed by
`nix build --inputs-from . --print-out-paths --no-link nixpkgs#playwright-driver.browsers`,
which matches the shell's `playwright-core`. The test prints the engines that
opened the links and why any others did not. Firefox is the engine that checks
`xn--` labels, so run with Firefox after changing an address rule.

### Add a contract

To add a cross-language contract, follow these steps:

1. Give it a Gleam module under `apps/albedo/test/albedo/contract/`, with its
   properties and its `ops`, and list both in `runner.gleam`.
2. Add a Python module `test/contract/<name>.py` with `PYTHON_OPS` and its
   strategies.
3. Add a `test/contract/<name>_test.py` file for the Python-driven direction.

Do not name a Gleam contract module `_test`, because `gleam test` would then
start the peers inside its build lock.

## Discovery runs

[test/discovery.sh](../test/discovery.sh) runs the property suites with fresh
seeds and a large budget until a time budget expires. Pass optional arguments as
`test/discovery.sh [seconds] [cases]`. The defaults are one hour and 2000 cases
per property.

The script runs `gleam test`, the workspace packages, the contracts, the
renderer, the iroh helper (`--skip=transport_test`), the web and Photon bridge
properties, the Linux HEIC converter, the harness, end-to-end, and perf suites
that import `hypothesis_profiles`, and the Go packages that import `property`.
Each round sets one integer `ALBEDO_PROPERTY_SEED` for every suite. Failing
suite logs stay under `/tmp/albedo-discovery/<start>/` with a `summary.txt` that
names the seed. The gate does not run discovery.

End-to-end properties run against a real daemon, so a case costs what its daemon
work costs. A
[crash-point case](../e2e/scenarios/storage/crash_durability_test.py) kills and
restarts the daemon and takes about a second, so pass a smaller case count when
a round must fit a short budget. An end-to-end property keeps one daemon for its
whole run, opened outside the `@given` function. When it needs settings the
daemon reads at boot, set them in `prepare`, as the
[event socket property](../e2e/scenarios/clients/events_test.py) does. Turn each
confirmed failure into a named regression test and a fix.

## Static checks

Run [`test/quick.sh --list`](../test/quick.sh) for current checks, groups and
commands. Run `test/quick.sh` for all checks, name a group (`hygiene` or
`compliance`), or select checks such as `test/quick.sh go-lint marmot`.
Formatting runs first because it can rewrite files. The other checks run
concurrently. See [Gleam lint](gleam-lint.md) for optional review profiles.

Run `test/quick.sh deslop` to check module boundaries and test timing. The
[hygiene group](../test/quick.sh) runs the same
[pinned deslop-please](../nix/packages/deslop-please.nix) locally and in
[CI](../.tangled/workflows/checks.yml). Scanner errors and findings outside the
[Gleam baseline](../test/checks/deslop-gleam.allow) fail the gate. Other
languages have no baseline.

The Gleam scan starts at the repository root so imports resolve across local
packages. Generated bindings are excluded. `deslop-please --lang gleam --json`
lists their paths under `ignored_generated`. Pass `--include-generated` to check
them too. Run `deslop-please --lang gleam` to include existing findings. After
fixing one, run
`deslop-please --lang gleam --update-allow test/checks/deslop-gleam.allow` and
check the diff. Remove resolved entries without admitting new findings.

Review each baseline entry against the behavior it protects:

- A clock can be the subject of a test. Keep deadline, pacing and negative
  assertions. Prefer a signal over a sleep when waiting for a positive result.
  See [test sleeps](gleam-lint.md#test-sleep-rule).
- A field update can be a provider override or a separate actor transition.
  Share transitions that must agree on ordering, not individual field setters.
- A cycle between directories is not a cycle between Gleam imports. Check the
  actual edges against the layer rules. Recursive syntax walks also show up as
  tangles.
- Size and export counts are review prompts. Preserve public SDK imports and the
  direct children of `extensions/` and `packages/` that
  [package discovery](../test/packages.py) expects.

The [runner](../test/checks/deslop.sh) checks the working tree. It scans Python
from both the repository and kernel roots, each Go module and JS package
separately, and both Rust crates. It also checks iroh for
`wasm32-unknown-unknown`. Standalone JavaScript and TypeScript files share a
temporary package that preserves their paths. When adding a project, include its
root in the runner so imports resolve against its manifest.

Run `python3 test/checks/generate.py` inside `nix develop` to update the
[shared contracts](../test/checks/generate.py). Pass `kernel`, `webhooks` or
`capabilities` to regenerate one. The `contracts-generated` compliance check
runs `python3 test/checks/generate.py --check` and reports drift without
rewriting tracked files. Edit the
[kernel frame types](../python/runtime/wire/albedo_protocol.py),
[webhook method signatures](../python/bindings/services/albedo_plugins/webhooks.py)
or [capability fields](../packages/albedo_sdk/src/albedo_sdk/capability.gleam),
then commit the regenerated outputs with their source. Keep the independent wire
and permission tests handwritten.

The [docs check](../test/checks/docs_drift.py) covers relative links in
contributor and bundled skills as well as the guides. It checks wiki heading
structure and [index](README.md) coverage. Generated model contributions have a
[separate check](#model-tool-reference).

The [Python dead-code check](../test/checks/dead_code.py) runs Vulture on
production modules. It counts literal dictionary keys in the declaring module as
uses of `TypedDict` fields. For fields consumed elsewhere, it also checks the
modules that read or write that schema. The
[whitelist](../test/checks/vulture_whitelist.py) names keys selected dynamically
or read by external callers. These uses apply only to the field declaration.

The [Go dead-code check](../test/checks/go_deadcode.py) runs `deadcode -test`
for Linux and macOS. It reports a function only when every platform that builds
its file finds it unreachable, so a helper called only from a `//go:build linux`
test passes on a Mac.

Each check runs the tools on `PATH`. Inside `nix develop` they are the pinned
versions from the [development shell](../nix/devShells.nix). Without Nix,
install the tools a check names and run that check by name. `format` needs Nix,
because treefmt reads the configuration Nix generates from
[nix/treefmt.nix](../nix/treefmt.nix); without it, run the formatters that file
configures. `gleam-lint` builds `albedo-lint` with Nix when it can and otherwise
uses `albedo-lint` from `PATH`. CI runs every check inside `nix develop`, so a
check you cannot run locally still runs before merge.

## The gate

[test.sh](../test.sh) runs the static checks, then named suites. Run
`./test.sh --list` for each suite, what it needs, and its command. Name suites
to run only those, without static checks, as in `./test.sh contracts go-e2e`.
`--no-static` keeps the default suites and skips the static checks. Static
failures stop the gate before the suites start.

The gate prepares only what the chosen suites need: the pairing helper, the
renderer, the CLI, the web client's dependencies, and one daemon snapshot. A
suite run outside the gate builds its own copy of a missing need, so preparing
each once keeps the suites from building them side by side. It then launches the
suites concurrently. The web check and Go end-to-end suite run by default only
for changes under `web/` and `cli/`, and the Python end-to-end suite runs the
scenarios [e2e/e2e_select.py](../e2e/e2e_select.py) picks. `--full` runs every
suite and scenario. Under `--full`, the web check and the two end-to-end suites
run one at a time after the others.

`./test.sh` also takes two groups of suites: `units`, every suite but the web
client's and the end-to-end ones, and `e2e`, the Go and Python end-to-end
suites. The web client's suites are `web` and `web-check`.

Use the gate's prebuilt daemon and CLI. Never start an end-to-end suite from
inside `gleam test`, which holds the build lock needed to create the snapshot.
Pass `-count=1` when running Go end-to-end tests directly to prevent cached
results. Keep live-provider, PTY and benchmark experiments in
[test/manual](../test/manual/README.md).

[The package runner](../test/packages.py) gives each package its own temporary
`ALBEDO_HOME`. Tests that read settings or take the settings lock leave the
caller's home alone. The runner removes each home when the package finishes.

CI splits this work across four workflows that run side by side on pushes and
pull requests. Spindle cannot order workflows or pass files between them, and
keeps each workflow file's caches apart, so each workflow runs its steps one
after the other on one VM and reuses its own compiled artefacts from earlier
runs:

- [checks.yml](../.tangled/workflows/checks.yml) checks commit messages against
  Conventional Commits, then runs `test/quick.sh hygiene`.
- [tests.yml](../.tangled/workflows/tests.yml) runs `test/quick.sh compliance`,
  then `./test.sh --full units`.
- [web-tests.yml](../.tangled/workflows/web-tests.yml) runs the
  `property-wrappers` and `web-generated` checks, then
  `./test.sh --full web web-check`.
- [e2e.yml](../.tangled/workflows/e2e.yml) runs `./test.sh --full e2e`.

All but `checks.yml` start only when a changed file matches their `paths`.
Spindle compares the whole push, or the pull request with its base, before it
starts a VM, and starts every workflow when it cannot tell what changed. A push
that changes only `web/`, `desktop/`, `site/` or this wiki therefore skips
`tests.yml`, `e2e.yml` and the [replay gate](../.tangled/workflows/perf.yml).

`paths` can only include, so `tests.yml` and `e2e.yml` list every other
top-level directory. The [`ci-paths` check](../test/checks/ci/path_filters.py)
fails when one is missing. When a unit or end-to-end test starts to read a file
under a skipped directory, add that file to the workflow's `paths`. When a web
test starts to read a file outside `web/`, add it to `web-tests.yml`. Prefer
`paths` to [test/ci-paths-changed.sh](../test/ci-paths-changed.sh), which runs
inside the VM and sees only the last commit of a push.

The workflows omit `runs_on` so Spindle can use any available executor that
supports the requested image. The end-to-end gate chooses its lane count from
the CPU and memory available inside the guest.

Spindle uploads every `cache:` entry after each run, changed or not. The last
step of `tests.yml` and `e2e.yml` runs
[test/ci-skip-unchanged-cache.sh](../test/ci-skip-unchanged-cache.sh), which
leaves an entry out when the files it is built from have not changed. When a
cache starts to depend on another file, add that file to the step's inputs.

Each Nix workflow sets `accept-flake-config = true` in its VM's `NIX_CONFIG`.
This accepts [flake.nix](../flake.nix) settings on pull requests as well as
pushes, without changing local Nix settings. The workflows give
`https://albedo.cachix.org` and `https://tg.cachix.org` priority for downloads.
Each workflow enters only the Nix shell it needs (`ci-checks`, `ci-tests`,
`ci-e2e`, `ci-perf`, `ci-web`, or targeted `nix shell` tools for `docs` and
commit checks) rather than the full developer shell. On pushes to `main`, the
[Nix workflow](../.tangled/workflows/nix.yml) uploads the package outputs,
`albedo-marmot`, `workspace-hex`, and the CI shell closures only to the `albedo`
cache. Set the Tangled pipeline secret `CACHIX_TOKEN` to a token with write
access to that cache.

The snapcompact tests in `gleam test` render frames through `albedo-render`. The
daemon looks for `albedo-render` in `apps/albedo/priv/bin`, then on `PATH`. The
gate installs it with [native/render/install.sh](../native/render/install.sh)
before its suites. When `gleam test` runs alone and finds no renderer, its entry
point,
[apps/albedo/test/albedo_test.gleam](../apps/albedo/test/albedo_test.gleam),
runs that script first. The script needs `cargo` from `nix develop`. Run the
install script again after changing `native/render`, because `gleam test` does
not rebuild a renderer that is already installed.

## Resource limits

[test/resources.py](../test/resources.py) calculates concurrency limits from CPU
and available memory. It reserves one quarter of memory and gives half of the
rest to end-to-end lanes. A lane is two Python scenarios, each on its own
daemon, and one Go scenario. `E2E_LANE_MEMORY` is what one lane adds to the
gate's peak, and the plan rejects a host where one lane does not fit. For each
cgroup with a memory limit, the gate counts inactive file pages as available
after subtracting dirty pages and pages in writeback. Missing or malformed
`memory.stat` data gives no credit.

End-to-end lanes follow the host's processor count because they mostly wait on
daemons. Gleam modules and builds follow the cgroup's CPU quota, because many
Gleam tests wait a fixed time for an event and miss it when far more modules run
than the quota can schedule. `ALBEDO_TEST_*_JOBS` variables can override the
calculated limits. These limits control concurrency, not process memory
allocations.

Measure the gate before changing a cost in the plan:

1. Set every `ALBEDO_TEST_*_JOBS` variable to the plan under test, such as CI's
   `test plan:` line with a different lane count.
2. Put `TMPDIR` and `ALBEDO_TEST_TMP` under `/dev/shm`, as CI does.
3. Run each suite of `./test.sh --full` in its own cgroup, for example through
   `systemd-run --user --scope`, and sample each cgroup's `memory.current`.
4. Compare the gate's peak at two or more lane counts.

A cgroup counts the detached daemons and the tmpfs scratch that a sum of the
suite's process tree misses. Gleam lint runs in
[test/quick.sh](../test/quick.sh) before the suites start, so its peak does not
add to theirs. See [Gleam lint memory](gleam-lint.md#memory).

The full gate runs unit suites together, then the web check, Go end-to-end
suite, and Python end-to-end suite one at a time. The selected local gate runs
its suites together. CI's [tests](../.tangled/workflows/tests.yml) and
[e2e](../.tangled/workflows/e2e.yml) workflows put `TMPDIR` and
`ALBEDO_TEST_TMP` under `/dev/shm`, so scratch files use the same memory. The
unit workflow sets `GOTMPDIR` to `/workspace` so Go builds use disk space while
daemon tests use the shared memory filesystem.

Do not let a test start background work that it does not check. For example,
[dev-proxy.test.mjs](../web/scripts/tests/tooling/dev-proxy.test.mjs) loads only
the server options from `vite.config.ts`. Loading the config's plugins makes
Vite pre-bundle the client's dependencies when its server starts, and CI's fresh
`node_modules` has no cache for that work. A test's Vite server also keeps its
cache in its own scratch directory (`cacheDir`): in the default
`web/node_modules/.vite` it deletes a running dev server's pre-bundled
dependencies, and that server's lazy imports then fail with 504.

A test may signal only processes it can identify as its own, such as a PID it
started or a command line that names its own scratch directory. Suites run side
by side, and other gates may share the machine, so a pattern such as
`pkill -f albedo_transfer_relay` ends other tests' work mid-call. The move
scenarios drop their relays with `drop_relays` in
[\_transfer_support.py](../e2e/scenario_support/_transfer_support.py), which
matches the loopback host's home.

## Stalls in daemon logs

A test that times out on a loaded machine needs evidence of where the time went.
Every daemon starts the stall monitor in
[stalls.gleam](../apps/albedo/src/albedo/observation/stalls.gleam), which logs
`stall:` lines beside the store's warnings for a slow commit
(`store: committing ... took N ms`) and a slow query
(`store: one query held the store N ms`):

- A long garbage collection or a long schedule names the process, by its label
  where it has one.
- A busy port or busy distribution port names the port.
- `the monitor woke N ms late` means nothing in the VM ran for that long,
  because the host did not schedule it (an oversubscribed runner, a suspended
  process, or swapping) or the VM's schedulers were all busy.

A slow store line next to a late wake waited on the host, while one without any
`stall:` line is the query or the disk. Each window logs at most ten lines and
then counts what it left out. Read the failing test's daemon log before changing
a deadline.

## The shared home in `gleam test`

[albedo_test_runner](../apps/albedo/test/albedo_test_runner.gleam) runs test
modules in parallel in one VM, and
[albedo_test_home](../apps/albedo/test/albedo_test_home.gleam) gives them all
one `ALBEDO_HOME`, with a `HOME` inside it. Every module reads that home's saved
settings. A composition preparation that keys a session's saved settings refuses
when they change under it, by design (see
[preparation and kernels](runtime.md#preparation-and-kernels)), and its waiters
get `"composition inputs changed"` with no kernel booted. A module that saved
settings in the shared home would fail other modules' preparations at random.

No module may write settings in the shared home. Instead, a module that saves
settings must give itself a private home. Pass a temporary directory as the
`home` argument, as
[configuration_test](../apps/albedo/test/albedo/session/settings/configuration_test.gleam)
and [turn_harness](../apps/albedo/test/albedo/support/turn_harness.gleam) do, or
run in a disposable VM for code that reads the environment. Start the child
entry point with `use home <- fresh_vm.with_home()`, as
[agent_turn_test](../apps/albedo/test/albedo/session/agents/agent_turn_test.gleam)
does. [The helper](../apps/albedo/test/albedo/support/fresh_vm.gleam) creates a
fresh directory for both `HOME` and `ALBEDO_HOME` and removes it on return or
exception. Write fixtures inside that callback so direct calls also leave
inherited settings alone. Do not change either variable in the shared VM.

When the run ends, `albedo_test_home` looks for the settings documents
(`config.json`, `extensions.json`, `capabilities.json`, `creds.json`,
`settings-revisions.json`, `hooks.json`, and the `.settings-recovery` record) in
the shared home, and for `.albedo`, `.agents`, `AGENTS.md`, and `CLAUDE.md` in
its `HOME`. The run fails and names any file it finds, even when every test
passed, so a writer is caught on the first run rather than by a rare timing. Do
not retry a refused preparation to hide the race.

## Expected reports in `gleam test`

Some tests provoke failure paths on purpose, and the daemon code they drive logs
those failures. A passing run prints these lines, each from the named test:

- `listener was killed`, `listener did not start: port taken`, and
  `giving the listener up` come from
  `a_bounded_listener_stops_after_its_failed_restarts_test` in
  [listener_test](../apps/albedo/test/albedo/http/listener_test.gleam).
  `listener was killed` also comes from
  `a_killed_listener_comes_back_on_its_port_test_` there, with the crash reports
  of the mist tree it kills.
- `kernel_cleanup_failed` with `plugin cleanup did not finish within 1.5 s`
  comes from `hard_timeout_requires_explicit_reset_test` in
  [runtime_test](../apps/albedo/test/albedo/runtime/runtime_test.gleam). Its
  cell blocks the kernel's event loop on a 30-second wait, so plugin cleanup
  cannot start. If the test runner exits before forcing a stop, the wait ends on
  its own and the [detached kernel](../python/runtime/cells/albedo_cells.py) can
  expire.
- `owner_lost` with `kernel ownership cleanup was not confirmed` comes from
  tests that end a kernel's owner, including `owner_loss_*` in
  [owner_supervision_test](../apps/albedo/test/albedo/kernel/process/owner_supervision_test.gleam)
  and `runtime_killed_with_a_queued_reload_result_retires_the_kernel_test` in
  [runtime_ownership_test](../apps/albedo/test/albedo/runtime/runtime_ownership_test.gleam).
  Only the owner can forget the kernel's record. The last test also prints
  `reload for a stopped runtime:` with either that reason or
  `kernel lost before its processes could be supervised`, depending on whether
  the driver handles the stop or the owner's death first.
- `spare warmup outcome is unknown` comes from
  `an_unknown_spare_allocation_retains_budget_without_blocking_stop_test`, and
  `kernel cleanup late-cleanup: unconfirmed` comes from
  `late_cleanup_success_keeps_another_generations_failure_and_retry_test`, both
  in `runtime_ownership_test`.
- `kernel_unresponsive` and `kernel_wedged` for the kernel `model` come from the
  unresponsive-kernel scenarios in
  [driver_model_test](../apps/albedo/test/albedo/kernel/driver_model_test.gleam),
  which end a stand-in `sleep` process on purpose.
- `notes: scripted failure` comes from
  `notes_follow_what_each_compaction_evicted_test` in
  [notes_test](../apps/albedo/test/albedo/assembly/composition/history/notes_test.gleam),
  whose summarizer fails some rewrites on purpose.

The list above covers the expected listener, kernel lifecycle, and notes
reports. When one of them comes from a different test, or a new report appears,
find the test that printed it before treating it as expected.

## Fixture teardown

[e2e/harness.py](../e2e/harness.py) owns test daemons and fixtures. An `Albedo`
fixture discards its daemon and every daemon `app.peer(name)` started when its
`with` block ends. It releases each one even when another's release fails, and
attaches every daemon's log to a failing test. Use the shared harness for daemon
scenarios. See [storage migrations](migrations.md) for upgrade coverage.

A test daemon stops when the suite that started it exits, through
`ALBEDO_PARENT_PID`. A daemon that a scenario installs as a service drops that
variable, so the scenario's own cleanup must stop it.

When the gate ends, [test/reap-daemons.sh](../test/reap-daemons.sh) waits for
detached kernels to finish their grace period, then stops any process still
running from the gate's snapshot and fails the gate, naming each process's
`ALBEDO_HOME`. Fix the scenario that owns that home. Run the script on the
scratch root to clear processes left by an interrupted run, noting that it also
stops the daemons of a gate still running in another checkout.

## Mixed-version moves

[`move_versions_test.py`](../e2e/scenarios/storage/move_versions_test.py) runs
this checkout's daemon beside an older reference daemon. Both run as peer
daemons, using real moves over the loopback SSH that `move_test.py` uses. Each
source session has a transcript, kernel cells, a memory note, a work item, a
vent, a delivered webhook letter, a schedule, and a workspace link.

A move from the reference to this daemon is the supported path. The scenario
finishes the checklist, then verifies the carried data and runs a cell and a
turn on the target. A move to an older target across a schema change must be
refused; the target's column check is tested in process by
[move_preflight_test](../apps/albedo/test/albedo/records/transfer/move_preflight_test.gleam)
and `transfer_check_test`.

The rules these scenarios check are in
[moves between versions](workspaces.md#moves-between-versions).

[test/reference-daemon.sh](../test/reference-daemon.sh) pins the reference
commit in `REFERENCE`. Albedo has no release tags, so the pin is a commit on
`main`. The script extracts that commit with `git archive`, builds it with that
commit's own `test/snapshot-daemon.sh` and its CLI, and prints the directory,
fetching the commit first when a shallow clone lacks it.

Builds are cached under `ALBEDO_REFERENCE_CACHE`, which defaults to
`~/.cache/albedo-reference`, one directory per commit, so a cached run returns
immediately. CI keeps the directory in its `albedo-reference` cache, keyed by
the script, so `./test.sh --full` builds it once per pin.

Bump the pin when a commit that users run lands, such as one deployed to another
host, or when the reference falls back past a transfer protocol change:

1. Set `REFERENCE` to the full commit hash.
2. Run
   `nix develop -c e2e/run.sh e2e/scenarios/storage/move_versions_test.py e2e/scenarios/storage/downgrade_test.py`.
3. Report a failure of the supported move as an incompatibility between the two
   builds. Do not loosen an assertion to make it pass.

[`reference_support.py`](../e2e/scenario_support/reference_support.py) builds
the reference on first use. Its `run_reference` points a test daemon's next boot
at the reference daemon and CLI, and its kernels at the current
`ALBEDO_KERNEL_PYTHON`: a cached build names the interpreter it was built with,
which a change to the kernel's dependencies replaces.
[`downgrade_test.py`](../e2e/scenarios/storage/downgrade_test.py) uses it to
restart a home this checkout upgraded on the reference build, and checks that
the reference reads a session this checkout wrote. A rollback across a breaking
migration is not supported, so bump the pin past each new breaking migration.
See [downgrades](migrations.md#downgrades).

[`areas.toml`](../e2e/areas.toml) selects the file for changes to transfer code,
adapters, migrations, and the core tables in `conversation.gleam` and
`mail.gleam`. A schema change in another owner reaches it only through
`./test.sh --full`. Run `move_versions_test.py` directly after adding a column
or table that a transfer carries.

## Manual web review

Use the [UI review kit](../test/manual/ux/README.md) for seeded browser reviews,
scenario helpers, evidence capture, and private-resource cleanup. These manual
checks are separate from the automated gate.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Gleam lint](gleam-lint.md)
- [Storage migrations](migrations.md)
- [Test policy](writing-tests.md)
- [Workspaces and moves](workspaces.md)
- [Workspace packages](workspace-packages.md)
