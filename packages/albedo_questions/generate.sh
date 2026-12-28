#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
gleam-openapi generate packages/albedo_questions/compat.openapi.yaml \
  --package albedo_questions_compat --out "$scratch" \
  --mode both --codecs-only --omit-checked-encoders --sources-only --no-format

# Retain the field-only decoders used for compatibility, including strict
# integer types and ignoring unmodeled keys.
output="packages/albedo_questions/src/albedo_questions/generated/compat.gleam"
generated="$scratch/compat.gleam"
sed -E \
  -e 's|^import albedo_questions_compat as wire$|import albedo_wire as wire|' \
  -e 's/^use extra_properties <- decode\.then\(wire\.extras\(.*$/let extra_properties = dict.new()/' \
  -e 's/wire\.whole_number\(\)/decode.int/g' \
  -e 's/^wire\.validated\("[^"]+", \{ (.+) \}\)$/\1/' \
  -e 's/^wire\.validated\("[^"]+", \{ //' \
  -e 's/^(\}\)?) \}\)$/\1/' \
  "$scratch/src/albedo_questions_compat/unreferenced.gleam" >"$generated"
if grep -Eq 'wire\.(checked|validated|extras)\(' "$generated"; then
  printf 'Unexpected validation or extras in generated codecs\n' >&2
  exit 1
fi
gleam format "$generated"

case "${1:-}" in
--check) diff -u "$output" "$generated" ;;
"")
  mkdir -p "${output%/*}"
  cp "$generated" "$output"
  ;;
*)
  printf 'Usage: %s [--check]\n' "$0" >&2
  exit 2
  ;;
esac
