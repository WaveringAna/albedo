#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
gleam-openapi generate extensions/discord/discord.openapi.yaml \
  --package albedo_ext_discord_wire --out "$scratch" \
  --mode client --codecs-only --omit-checked-encoders --sources-only --no-format

# Keep the typed codecs and use albedo_wire's shared JSON helpers. The checked
# wrappers need a separate schema evaluator. The bot process's lines use only
# the field checks in the codecs, as before generation.
#
# The helper port puts its own `id` in front of a request's fields, so each
# `encode_*_request` becomes a `*_request_fields` that returns them unwrapped.
output="extensions/discord/src/albedo_ext_discord/generated/discord_api"
mkdir "$scratch/modules"
for source in "$scratch"/src/albedo_ext_discord_wire/*.gleam; do
  name="${source##*/}"
  sed -E \
    -e 's|^import albedo_ext_discord_wire as wire$|import albedo_wire as wire|' \
    -e 's|^import albedo_ext_discord_wire/|import albedo_ext_discord/generated/discord_api/|' \
    -e 's/^wire\.validated\("[^"]+", \{ (.+) \}\)$/\1/' \
    -e 's/^wire\.validated\("[^"]+", \{ \{$/{/' \
    -e 's/^wire\.validated\("[^"]+", \{ (use .+)$/\1/' \
    -e 's/^\} \}\)$/}/' \
    -e '/^pub fn encode_[a-z_]+_request\(/,/^\}$/{
      s/^pub fn encode_([a-z_]+_request)(\(.+\)) -> json\.Json \{$/pub fn \1_fields\2 -> List(#(String, json.Json)) {/
      s/^wire\.object\(/option.values(/
    }' \
    "$source" >"$scratch/modules/$name"
  if grep -Eq 'wire\.(checked|validated)\(' "$scratch/modules/$name"; then
    printf 'Unexpected validation wrapper in %s\n' "$name" >&2
    exit 1
  fi
  if grep -Eq '^pub fn encode_[a-z_]+_request\(' "$scratch/modules/$name"; then
    printf 'Unexpected request encoder in %s\n' "$name" >&2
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
