#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
package=albedo_openai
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
# Catalog rows and replay parts are decoded independently of their envelopes.
sed -nE '/^pub type /,/^$/p; /^pub fn .*_decoder\(/,/^$/p' \
  "$scratch/src/provider_wire/unreferenced.gleam" >>"$scratch/codecs"

# Adapters extend *Fields before serialization. Reducers dispatch projections
# themselves, ignoring extra properties without copying them. Require
# integer tokens as before (JSON Schema would also accept 1.0).
# Compose the shared model decoders and the reducer's semantic checks at
# their original nesting depth. Running them after decode.run would lose
# error paths and suppress other errors in the same frame. ItemDone reads
# both the raw item for replay and its identity for placement.
sed -E \
  -e '/^import provider_wire/i import albedo_model\nimport albedo_model/reasoning' \
  -e 's/usage: option.Option\(dynamic.Dynamic\)/usage: option.Option(albedo_model.Usage)/' \
  -e 's/use usage <- wire\.optional_field\("usage", decode\.dynamic\)/use usage <- decode.optional_field("usage", option.None, decode.optional(usage_decoder))/' \
  -e 's/^pub fn chat_chunk_decoder\(\)/pub fn chat_chunk_decoder(usage_decoder: decode.Decoder(albedo_model.Usage), choice: decode.Decoder(Choice))/' \
  -e '/^use choices <-/s/choice_decoder\(\)/choice/' \
  -e 's/^pub fn choice_decoder\(\)/pub fn choice_decoder(delta_decoder: decode.Decoder(ChatDelta))/' \
  -e '/^use delta <-/s/chat_delta_decoder\(\)/delta_decoder/' \
  -e 's/^pub fn chat_delta_decoder\(\)/pub fn chat_delta_decoder(tool: decode.Decoder(ToolFragment), check: fn(ChatDelta) -> decode.Decoder(ChatDelta))/' \
  -e '/^  ChatDelta\(/s/extra_properties: wire.Extras/reasoning: reasoning.Delta/' \
  -e '/^use tool_calls <-/s/tool_fragment_decoder\(\)/tool/' \
  -e '/^use tool_calls <-/i use reasoning <- decode.then(reasoning.decoder())' \
  -e '/^decode.success\(ChatDelta\(/s/extra_properties: extra_properties/reasoning: reasoning/' \
  -e 's/^pub fn tool_fragment_decoder\(\)/pub fn tool_fragment_decoder(check: fn(ToolFragment) -> decode.Decoder(ToolFragment))/' \
  -e 's/^pub fn terminal_decoder\(\)/pub fn terminal_decoder(response: decode.Decoder(Response))/' \
  -e '/^use response <-/s/response_decoder\(\)/response/' \
  -e 's/^pub fn response_decoder\(\)/pub fn response_decoder(usage_decoder: decode.Decoder(albedo_model.Usage), check: fn(Response) -> decode.Decoder(Response))/' \
  -e 's/^decode.success\((ChatDelta|ToolFragment|Response)\(/check(\1(/' \
  -e "s|^import provider_wire as wire$|import $package/generated/wire|" \
  -e '/^pub fn encode_.*_fields\(/,/^}$/ {s/ -> json.Json/ -> List(#(String, json.Json))/; s/^wire.object\(/option.values(/;}' \
  -e '/^wire\.validated\("[^"]+", \{ \{$/d' \
  -e '/^\} \}\)$/d' \
  -e 's/wire\.whole_number\(\)/decode.int/g' \
  -e '/^  ItemDone\(/s/extra_properties: wire\.Extras/raw_item: dynamic.Dynamic/' \
  -e '/^use item_ <- .*identity_decoder\(\)/ {h; s/item_ <- (.*)identity_decoder\(\)/raw_item <- \1decode.dynamic/; p; x;}' \
  -e '/^decode.success\(ItemDone\(/s/extra_properties: extra_properties/raw_item: raw_item/' \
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
