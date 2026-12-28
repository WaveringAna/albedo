#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../../../../.."

spec="apps/albedo/src/albedo/agent/acp_client/acp_client.openapi.yaml"
output="apps/albedo/src/albedo/agent/acp_client/generated/wire"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
gleam-openapi generate "$spec" \
  --package albedo_acp_wire --out "$scratch" \
  --mode client --codecs-only --omit-checked-encoders --sources-only --no-format

# Keep the typed codecs and use albedo_wire's shared JSON helpers. The checked
# wrappers need a separate schema evaluator. Integers stay `decode.int`, which
# refuses a number written with a fraction, as the client did before.
mkdir "$scratch/modules"
for source in "$scratch"/src/albedo_acp_wire/*.gleam; do
  name="${source##*/}"
  sed -E \
    -e 's|^import albedo_acp_wire as wire$|import albedo_wire as wire|' \
    -e 's|^import albedo_acp_wire/|import albedo/agent/acp_client/generated/wire/|' \
    -e 's/wire\.whole_number\(\)/decode.int/g' \
    -e 's/^wire\.validated\("[^"]+", \{ (.+) \}\)$/\1/' \
    -e 's/^wire\.validated\("[^"]+", \{ \{$/{/' \
    -e 's/^\} \}\)$/}/' \
    "$source" >"$scratch/modules/$name"
  if grep -Eq 'wire\.(checked|validated)\(' "$scratch/modules/$name"; then
    printf 'Unexpected validation wrapper in %s\n' "$name" >&2
    exit 1
  fi
done
gleam format "$scratch/modules"

case "${1:-}" in
--check) diff -ru "$output" "$scratch/modules" ;;
"")
  mkdir -p "$output"
  for source in "$output"/*.gleam; do
    if [[ -f "$source" && ! -f "$scratch/modules/${source##*/}" ]]; then
      rm -- "$source"
    fi
  done
  cp "$scratch/modules/"*.gleam "$output/"
  ;;
*)
  printf 'Usage: %s [--check]\n' "$0" >&2
  exit 2
  ;;
esac
