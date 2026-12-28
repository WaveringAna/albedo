#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
package=albedo_gemini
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

# The routes own path parameters. Check the error projection before the
# chunk instead of trying the anyOf decoder (an empty chunk is valid).
# Keep object checks even on all-optional projections and ignore extra keys.
# Preserve the raw argument map after checking its shape for replay. Token
# counts must be integers, not whole floats like 1.0.
sed -E \
  -e '/^\/\/\/ The .*ParameterModel` schema\./,$d' \
  -e "s|^import provider_wire as wire$|import $package/generated/wire|" \
  -e '/^pub fn encode_.*_fields\(/,/^}$/ {s/ -> json.Json/ -> List(#(String, json.Json))/; s/^wire.object\(/option.values(/;}' \
  -e '/^wire\.validated\("[^"]+", \{ \{$/d' \
  -e '/^\} \}\)$/d' \
  -e 's/wire\.whole_number\(\)/decode.int/g' \
  -e 's/, extra_properties: wire\.Extras//g' \
  -e 's/^use extra_properties <- .*/use _ <- decode.then(decode.dict(decode.string, decode.dynamic))/' \
  -e 's/, extra_properties: extra_properties//g' \
  -e '/^import gleam\/dict$/d' \
  -e 's/dict.Dict\(String, dynamic.Dynamic\)/dynamic.Dynamic/' \
  -e '/^use args <-/s/decode.dict\(decode.string, decode.dynamic\)/decode.then(&, fn(_) { decode.dynamic })/' \
  "$scratch/src/provider_wire/protocol.gleam" >"$scratch/modules/protocol.gleam"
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
