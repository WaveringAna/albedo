#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR/..
# The static checks, in two groups (robot-docs/testing.md#static-checks):
#
#   hygiene     formatting, lint, dead code, lockfiles, and documentation links
#   compliance  types, import layers, generated code, package builds, and the
#               property-wrapper rule
#
#   test/quick.sh                   every check
#   test/quick.sh hygiene           one group (CI's checks.yml)
#   test/quick.sh go-lint marmot    named checks
#   test/quick.sh --list            each check, its group, and its command
#
# Each check runs the tools on PATH, so it works inside `nix develop` or with the
# tools installed another way. format runs first because it rewrites what it
# fixes; the rest run side by side, and every failing check prints its log.
# test.sh runs every check before its suites. jj never runs git hooks, so run
# this before a `jj commit`.
set -euo pipefail
cd "$(dirname "$0")/.."

hygiene=(format docs-links ci-paths deslop python-type-lint python-dead-code python-complexity uv-lock gomod2nix-lock gleam-lint go-lint go-deadcode)
compliance=(python-types python-layers property-wrappers marmot packages model-tools api-generated web-generated contracts-generated)

# One function per check, named check_<name with - as _>. `--list` prints the body.
check_format() {
  # treefmt runs every formatter and linter configured in nix/treefmt.nix.
  # CI shells pre-bind ALBEDO_TREEFMT to skip a nested flake evaluation.
  if [[ -n ${ALBEDO_TREEFMT:-} ]]; then
    "$ALBEDO_TREEFMT" --fail-on-change --no-cache
  else
    nix fmt -- --fail-on-change --no-cache
  fi
}
check_deslop() {
  test/checks/deslop.sh
}
check_docs_links() {
  python3 test/checks/docs_drift.py
}
check_ci_paths() {
  python3 test/checks/ci/path_filters.py
}
check_python_type_lint() {
  python3 test/checks/lint_types.py
}
check_python_dead_code() {
  python3 test/checks/dead_code.py
}
check_python_complexity() {
  complexipy --plain --cache-dir "$scratch/complexipy-cache"
}
check_uv_lock() {
  uv lock --check --offline --no-python-downloads --project python
}
check_gomod2nix_lock() {
  python3 test/checks/gomod2nix_lock.py cli
  python3 test/checks/gomod2nix_lock.py cli/tools/apigen
}
check_gleam_lint() {
  test/checks/gleam-lint.sh
}
check_go_lint() {
  CGO_ENABLED=0 go -C cli vet ./...
  python3 test/checks/go_gosec_codes.py cli
  python3 test/checks/go_reply_generations.py
  (cd cli && golangci-lint run ./internal/... ./cmd/... ./test/...)
  (cd cli/tools/apigen && golangci-lint run --config ../../.golangci.yml ./...)
}
check_go_deadcode() {
  # Every supported platform, so a function only another platform calls stays.
  python3 test/checks/go_deadcode.py cli
}
check_python_types() {
  # The dev shell names the interpreter that has every optional dependency.
  ty check ${ALBEDO_PHOTON_TEST_PYTHON:+--python "$ALBEDO_PHOTON_TEST_PYTHON"}
}
check_python_layers() {
  test/checks/python-layers.sh
}
check_property_wrappers() {
  test/checks/property_wrappers.py
}
check_marmot() {
  # Marmot checks its bindings against fresh production storage.
  python3 test/checks/marmot.py --check
}
check_packages() {
  test/packages.sh check
}
check_model_tools() {
  # A cold build prints dependency logs on stdout and Prettier rewraps
  # the introduction. Compare the tool sections byte for byte.
  if [ "$(head -n1 docs/model-tools.md)" != "# Model tools" ]; then
    echo "docs/model-tools.md must start with '# Model tools'" >&2
    return 1
  fi
  mkdir -p build
  (
    cd apps/albedo
    flock ../../build/.hex-download.lock gleam deps download
    gleam run -m albedo/manual/model_tools
  ) | sed -n '/^## /,$p' >"$scratch/model-tools.md"
  sed -n '/^## /,$p' docs/model-tools.md | diff -u - "$scratch/model-tools.md"
}
check_contracts_generated() {
  python3 test/checks/generate.py --check
}
check_api_generated() {
  if [[ -n ${ALBEDO_APIGEN_BIN:-} ]]; then
    "$ALBEDO_APIGEN_BIN" -root "$PWD" -only docs -check
  else
    go -C cli/tools/apigen run . -only docs -check
  fi
}
check_web_generated() {
  test -d web/node_modules || npm --prefix web ci --no-audit --no-fund
  scripts/codegen.sh --web
  npm --prefix web run generate:check
}

usage() {
  echo "usage: $0 [--list] [hygiene | compliance | CHECK ...]" >&2
  exit 2
}
group_of() {
  local name
  for name in "${hygiene[@]}"; do [[ $name == "$1" ]] && echo hygiene && return; done
  for name in "${compliance[@]}"; do [[ $name == "$1" ]] && echo compliance && return; done
  return 1
}

selected=()
for arg in "$@"; do
  case "$arg" in
  --list)
    for name in "${hygiene[@]}" "${compliance[@]}"; do
      printf '%s (%s)\n' "$name" "$(group_of "$name")"
      declare -f "check_${name//-/_}" | sed '1,2d;$d'
    done
    exit 0
    ;;
  hygiene) selected+=("${hygiene[@]}") ;;
  compliance) selected+=("${compliance[@]}") ;;
  -*) usage ;;
  *)
    group_of "$arg" >/dev/null || {
      echo "unknown check: $arg (test/quick.sh --list names them)" >&2
      exit 2
    }
    selected+=("$arg")
    ;;
  esac
done
((${#selected[@]})) || selected=("${hygiene[@]}" "${compliance[@]}")

source test/resources.sh
scripts/codegen.sh --gleam --go
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
failed=()
names=()
pids=()

finish() {
  local name="$1" status="$2"
  if ((status == 0)); then
    echo "ok      $name"
  else
    echo "FAILED  $name"
    cat "$scratch/$name.log"
    failed+=("$name")
  fi
}

for name in "${selected[@]}"; do
  if [[ $name == format ]]; then
    status=0
    check_format >"$scratch/$name.log" 2>&1 || status=$?
    finish format "$status"
  else
    ("check_${name//-/_}") >"$scratch/$name.log" 2>&1 &
    names+=("$name")
    pids+=("$!")
  fi
done
for i in "${!pids[@]}"; do
  status=0
  wait "${pids[$i]}" || status=$?
  finish "${names[$i]}" "$status"
done

if ((${#failed[@]})); then
  echo "static checks failed: ${failed[*]}" >&2
  exit 1
fi
