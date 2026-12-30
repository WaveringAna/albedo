#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# The gate before a commit (robot-docs/testing.md#the-gate).
#
#   ./test.sh                   static checks, every unit suite, and the e2e
#                               tests the change touches
#   ./test.sh --full            static checks and every suite and e2e test
#   ./test.sh contracts go-e2e  only the named suites, without static checks
#   ./test.sh units | e2e       one group of suites (CI's tests.yml and e2e.yml;
#                               web-tests.yml names web and web-check)
#   ./test.sh --no-static       the default suites without static checks
#   ./test.sh --list            each suite, what it needs, and its command
#
# The default runs Go e2e only for a cli/ change, the web check only for a web/
# change, and the Python e2e scenarios e2e/e2e_select.py picks; --full runs them
# all. test/quick.sh runs the static checks first. Then the gate prepares only
# what the chosen suites need: the pairing helper, the renderer, the CLI, the web
# client's dependencies, and one daemon snapshot. The e2e suites boot their
# daemons from that snapshot (ALBEDO_TEST_DAEMON) instead of through gleam, so
# none of them waits on the build lock `gleam test` holds for its whole run. Each
# suite writes its own log, printed only if that suite fails. test/manual is
# opt-in and not run here; those harnesses need a provider, a PTY, or artifacts
# from an earlier benchmark run.
set -euo pipefail
cd "$(dirname "$0")"

# Each suite: name, what it needs prepared, and its command. A suite that boots
# without a prepared need builds it itself; preparing it once keeps suites from
# racing to build it.
units=(rust gleam packages lint-rules harness go apigen contracts photon)
client=(web web-check)
e2e=(go-e2e python-e2e)
suite_names=("${units[@]}" "${client[@]}" "${e2e[@]}")
declare -A needs=(
  ["gleam"]="render"
  ["harness"]="iroh render cli snapshot"
  ["contracts"]="iroh snapshot web-deps"
  ["web"]="web-deps"
  ["web-check"]="web-deps"
  ["go-e2e"]="iroh render snapshot"
  ["python-e2e"]="iroh render cli snapshot"
)
# Suites that run one at a time after the others under --full: the hosted VM
# cannot hold the unit suites, TypeScript compiler, and both end-to-end harnesses
# at once. Each harness still uses its lane plan.
exclusive=(web-check go-e2e python-e2e)
suite_command() {
  case "$1" in
  rust)
    cargo test --quiet --release --locked --manifest-path native/render/Cargo.toml &
    local render_pid=$!
    # The incremental cache costs about 300 MB per checkout to save seconds on one crate.
    CARGO_INCREMENTAL=0 cargo test --quiet --locked --manifest-path native/iroh/Cargo.toml &
    local iroh_pid=$!
    cargo test --quiet --release --locked --manifest-path native/model/Cargo.toml &
    local model_pid=$!
    local rust_status=0
    wait "$render_pid" || rust_status=1
    wait "$iroh_pid" || rust_status=1
    wait "$model_pid" || rust_status=1
    return "$rust_status"
    ;;
  gleam)
    if command -v flock >/dev/null 2>&1; then
      mkdir -p build
      flock build/.hex-download.lock sh -c 'cd apps/albedo && gleam deps download'
    fi
    (cd apps/albedo && gleam test)
    ;;
  packages) test/packages.sh test ;;
  lint-rules) tools/lint/test.sh ;;
  harness) python3 -m pytest -q -n "$ALBEDO_TEST_HARNESS_JOBS" test/harness perf/contract_test.py ;;
  go) CGO_ENABLED=1 go -C cli test -race ./internal/... ./cmd/... ;;
  apigen) go -C cli/tools/apigen test . ;;
  # Each wire format two languages share, both directions, batched through one
  # peer process per side (test/contract/run.py). It loads the snapshot's beams.
  contracts) python3 test/contract/run.py ;;
  photon) "${ALBEDO_PHOTON_TEST_PYTHON:-python3}" -m pytest -q test/photon ;;
  web) node --test "web/scripts/**/*.test.mjs" ;;
  web-check) npm --prefix web run check ;;
  # The Go e2e suite builds its own CLI and boots a hermetic daemon, so it must
  # never reuse a cached run. Bound parallel scenarios while the other suites run.
  go-e2e) go -C cli test -count=1 -parallel="$ALBEDO_TEST_GO_JOBS" ./test/e2e ;;
  python-e2e)
    if $full; then
      e2e/run.sh
    else
      local selected
      mapfile -t selected < <(python3 e2e/e2e_select.py --print-reasons)
      e2e/run.sh "${selected[@]}"
    fi
    ;;
  esac
}

usage() {
  echo "usage: $0 [--full] [--no-static] [--list] [units | e2e | SUITE ...]" >&2
  exit 2
}
known() {
  local name
  for name in "${suite_names[@]}"; do [[ $name == "$1" ]] && return 0; done
  return 1
}
for name in "${!needs[@]}"; do
  known "$name" || {
    echo "unknown suite in needs: $name" >&2
    exit 2
  }
done
contains() {
  local item="$1" name
  shift
  for name in "$@"; do [[ $name == "$item" ]] && return 0; done
  return 1
}

full=false
static=true
chosen=()
for arg in "$@"; do
  case "$arg" in
  --full) full=true ;;
  --no-static) static=false ;;
  --list)
    for name in "${suite_names[@]}"; do
      printf '%s%s\n' "$name" "${needs[$name]:+ (needs ${needs[$name]})}"
      declare -f suite_command | awk -v name="$name" '
        $0 ~ "^ *" name "\\)" { on = 1; next }
        on && !/^ *;;$/ { sub(/^ */, "    "); print }
        on && /^ *;;$/ { exit }'
    done
    exit 0
    ;;
  -*) usage ;;
  units | e2e)
    if [[ $arg == units ]]; then group=("${units[@]}"); else group=("${e2e[@]}"); fi
    for name in "${group[@]}"; do
      contains "$name" "${chosen[@]}" || chosen+=("$name")
    done
    static=false
    ;;
  *)
    known "$arg" || {
      echo "unknown suite: $arg ($0 --list names them)" >&2
      exit 2
    }
    contains "$arg" "${chosen[@]}" || chosen+=("$arg")
    static=false
    ;;
  esac
done

# Whether the change touches a path under $1, against main, staged or not, or new.
changed() {
  if [[ -d .jj && ! -e .git ]]; then
    {
      jj --ignore-working-copy --no-pager --color=never diff --name-only --from "trunk()"
      jj --ignore-working-copy --no-pager --color=never diff --name-only -r @
    } | grep "^$1" >/dev/null
  else
    {
      git diff --name-only origin/main...HEAD
      git diff --name-only HEAD
      git ls-files --others --exclude-standard
    } | grep "^$1" >/dev/null
  fi
}

if ((${#chosen[@]} == 0)); then
  for name in "${suite_names[@]}"; do
    case "$name" in
    web-check) { $full || changed web/; } && chosen+=("$name") ;;
    go-e2e) { $full || changed cli/; } && chosen+=("$name") ;;
    *) chosen+=("$name") ;;
    esac
  done
fi

source test/resources.sh
export ALBEDO_NO_BROWSER=1
# gleam test walks test/ while the Python suites run; bytecode written into the
# tree can vanish mid-walk and fail it, so Python caches it outside.
export PYTHONPYCACHEPREFIX="${ALBEDO_TEST_TMP:-/tmp/albedo-tests}/pycache"
# a detached kernel a suite left behind ends soon after, not in an hour
export ALBEDO_KERNEL_GRACE_SECONDS=20

scratch="${ALBEDO_TEST_TMP:-/tmp/albedo-tests}/gate-$$"
mkdir -p "$scratch"
# An interrupted gate still stops what it started before removing the snapshot.
trap 'test/reap-daemons.sh "$scratch" || true; rm -rf "$scratch"' EXIT

names=()
pids=()
failed=0
log() {
  echo "$scratch/$1.log"
}
start() {
  suite_command "$1" >"$(log "$1")" 2>&1 &
  names+=("$1")
  pids+=("$!")
}
# Names the suites still running every 30 s, so a long quiet stretch (CI's log
# shows nothing until a suite ends) reads as progress rather than a stall.
ticker() {
  local sleep_pid=""
  trap '[[ -n $sleep_pid ]] && kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT
  while true; do
    sleep 30 &
    sleep_pid=$!
    wait "$sleep_pid" || break
    local running=()
    for i in "${!pids[@]}"; do
      if kill -0 "${pids[$i]}" 2>/dev/null; then
        running+=("${names[$i]}")
      fi
    done
    echo "... ${SECONDS}s, still running: ${running[*]}"
  done
}
# Waits for every suite started so far, printing each one's log if it failed.
settle() {
  ((${#pids[@]})) || return 0
  ticker &
  local ticking=$!
  for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then
      echo "ok      ${names[$i]}"
    else
      failed=1
      echo "FAILED  ${names[$i]}"
      cat "$(log "${names[$i]}")"
    fi
  done
  kill "$ticking"
  wait "$ticking" 2>/dev/null || true
  names=()
  pids=()
}

# A static failure stops the gate before the suites spend their minutes.
if $static; then
  test/quick.sh
else
  scripts/codegen.sh --gleam --go
fi
wanted=" "
for name in "${chosen[@]}"; do wanted+="${needs[$name]:-} "; done
want() { [[ $wanted == *" $1 "* ]]; }

prep_names=()
prep_pids=()
prep_command() {
  case "$1" in
  web-deps)
    test -d web/node_modules || npm --prefix web ci --no-audit --no-fund
    scripts/codegen.sh --web
    ;;
  cli) go -C cli build -o bin/ ./cmd/albedo... ;;
  albedo-build) apps/albedo/priv/bin/albedo-build ;;
  iroh) test/iroh-helper.sh >"$scratch/iroh-bin" ;;
  render) native/render/install.sh ;;
  esac
}
start_prep() {
  prep_command "$1" >"$scratch/prep-$1.log" 2>&1 &
  prep_names+=("$1")
  prep_pids+=("$!")
}
settle_prep() {
  ((${#prep_pids[@]})) || return 0
  local prep_failed=0
  for i in "${!prep_pids[@]}"; do
    if ! wait "${prep_pids[$i]}"; then
      prep_failed=1
      echo "FAILED  prepare:${prep_names[$i]}"
      cat "$scratch/prep-${prep_names[$i]}.log"
    fi
  done
  prep_names=()
  prep_pids=()
  ((prep_failed == 0)) || exit 1
}

# Prepare independent prerequisites in parallel. When the Rust test suite runs,
# run it in wave 1 before iroh/render builds reuse its compiled dependencies;
# otherwise run iroh/render in wave 1 beside cli, web-deps, and albedo-build.
if want web-deps; then
  start_prep web-deps
fi
if want cli; then
  # the Python e2e suite drives the CLI through this binary
  start_prep cli
fi
if want snapshot; then
  # Compile Gleam in parallel with native/Go builds; snapshot-daemon.sh seals
  # the output once iroh and render are ready.
  start_prep albedo-build
fi
if contains rust "${chosen[@]}"; then
  start rust
  settle
  settle_prep
  ((failed == 0)) || exit "$failed"
  if want iroh; then
    start_prep iroh
  fi
  if want render; then
    start_prep render
  fi
  settle_prep
else
  if want iroh; then
    start_prep iroh
  fi
  if want render; then
    start_prep render
  fi
  settle_prep
fi
if want iroh; then
  # the daemon asks the pairing helper about a relay before it saves one; the
  # snapshot launcher, the e2e daemons, and the contracts all run this build
  ALBEDO_IROH_BIN="$(cat "$scratch/iroh-bin")"
  export ALBEDO_IROH_BIN
fi
if want snapshot; then
  ALBEDO_TEST_DAEMON="$(test/snapshot-daemon.sh "$scratch/daemon")"
  export ALBEDO_TEST_DAEMON
fi

for name in "${chosen[@]}"; do
  [[ $name == rust ]] && continue
  if $full && contains "$name" "${exclusive[@]}"; then
    continue
  fi
  start "$name"
done
settle
if $full; then
  for name in "${exclusive[@]}"; do
    if contains "$name" "${chosen[@]}"; then
      start "$name"
      settle
    fi
  done
fi

# Kernels a suite detached get their grace period to leave; anything from this
# gate's snapshot still running after that was leaked by a scenario.
if ! test/reap-daemons.sh "$scratch" "$((ALBEDO_KERNEL_GRACE_SECONDS + 10))"; then
  failed=1
  echo "FAILED  leaked test processes"
fi
exit "$failed"
