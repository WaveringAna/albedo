#!/usr/bin/env bash
# Each project needs its own import resolution. Report every failing project
# in one run, keeping the scanner's diagnostics relative to the named root.
set -euo pipefail
cd "$(dirname "$0")/../.."
export RAYON_NUM_THREADS="${RAYON_NUM_THREADS:-${ALBEDO_TEST_BUILD_JOBS:-4}}"
failed=0
scan() {
  local root=$1
  shift
  echo "deslop-please $* in $root"
  (cd "$root" && deslop-please "$@") || failed=1
}

# The repository pass sees tests and tooling. The kernel pass resolves imports
# relative to python/. Go similarly stops at nested module boundaries.
scan . --lang gleam --allow test/checks/deslop-gleam.allow
scan . --lang py
scan python --lang py
scan cli --lang go
scan cli/tools/apigen --lang go
scan native/render --lang rust
scan native/iroh --lang rust
scan native/iroh --lang rust --target wasm32-unknown-unknown

# Standalone scripts need a JS manifest for discovery. Preserve their relative
# paths (including test/) without adding a package to the repository root.
extra="$(mktemp -d)"
trap 'rm -rf "$extra"' EXIT
printf '%s\n' '{"name":"extras","private":true}' >"$extra/package.json"
exclude=(-g '!cli/third_party/**')
for project in web desktop site e2e/fixtures/photon; do
  scan "$project" --lang ts
  exclude+=(-g "!$project/**")
done
rg --no-config --files --null --no-require-git -g '*.{js,jsx,mjs,cjs,ts,tsx,mts,cts}' "${exclude[@]}" |
  while IFS= read -r -d '' file; do
    mkdir -p "$extra/$(dirname "$file")"
    cp "$file" "$extra/$file"
  done
scan "$extra" --lang ts
exit "$failed"
