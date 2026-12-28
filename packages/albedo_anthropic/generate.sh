#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
package=albedo_anthropic
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

gleam-openapi generate "${package#albedo_}.openapi.yaml" \
  --package provider_wire --out "$scratch" --mode client --codecs-only \
  --omit-checked-encoders --sources-only --no-format

# Take only the ordered property builders. The full validation runtime would
# add schema, bigint and regexp dependencies to every provider consumer.
mkdir "$scratch/modules"
sed -n '
  1,/^\/\/ SOFTWARE\.$/p
  /^import gleam\/dynamic\/decode/p
  /^import gleam\/json/p
  /^import gleam\/option/p
  /^\/\/\/ One property/,/^}$/p
  /^\/\/\/ A property that is always/,/^}$/p
  /^\/\/\/ A property that is present/,/^}$/p
  /^\/\/\/ Omitted fields become None\./,/^}$/p
' "$scratch/src/provider_wire.gleam" >"$scratch/modules/wire.gleam"

# Only the nested projections are useful to the reducers. Dispatch by the
# event tag instead of trying the generated anyOf decoder on every frame.
sed '/^\/\/\/ The .*Response200.* schema\./,$d' \
  "$scratch/src/provider_wire/protocol.gleam" >"$scratch/codecs"
# Local transcript envelopes and fallback tool schemas are write-only.
# Read usage and recorded blocks independently of the frame.
sed -nE '
  /^pub type /,/^$/p
  /^pub fn encode_(native_detail|empty_schema)\(/,/^$/p
  /^pub fn (native_detail|empty_schema)_decoder\(/,/^$/d
  /^pub fn .*_decoder\(/,/^$/p
' "$scratch/src/provider_wire/unreferenced.gleam" >>"$scratch/codecs"

# Adapters extend *Fields before serialization. Reducers dispatch projections
# themselves, ignoring extra properties without copying them. Require
# integer tokens as before (JSON Schema would also accept 1.0).
sed -E \
  -e "s|^import provider_wire as wire$|import $package/generated/wire|" \
  -e '/^pub fn encode_.*_fields\(/,/^}$/ {s/ -> json.Json/ -> List(#(String, json.Json))/; s/^wire.object\(/option.values(/;}' \
  -e '/^wire\.validated\("[^"]+", \{ \{$/d' \
  -e '/^\} \}\)$/d' \
  -e 's/wire\.whole_number\(\)/decode.int/g' \
  -e 's/, extra_properties: wire\.Extras//g' \
  -e '/^use extra_properties <-/d' \
  -e 's/, extra_properties: extra_properties//g' \
  "$scratch/codecs" >"$scratch/modules/protocol.gleam"
if grep -Eq 'wire\.(checked|validated|extras|closed)\(' "$scratch/modules/protocol.gleam"; then
  echo 'Unexpected schema runtime dependency in generated codecs' >&2
  exit 1
fi
gleam format "$scratch/modules"

output="src/$package/generated"
case "${1:-}" in
--check) diff -ru "$output" "$scratch/modules" ;;
"")
  mkdir -p "$output"
  cp "$scratch/modules/"*.gleam "$output/"
  ;;
*)
  printf 'Usage: %s [--check]\n' "$0" >&2
  exit 2
  ;;
esac
