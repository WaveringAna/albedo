#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
gleam-openapi generate extensions/macos_messages/bridge.openapi.yaml \
  --package albedo_ext_macos_messages_wire --out "$scratch" \
  --mode both --codecs-only --omit-checked-encoders --sources-only --no-format

# Use the shared wire runtime. Keep the bridge's field checks, ignoring
# unmodeled keys and accepting only JSON integers where it reads an Int.
output="extensions/macos_messages/src/albedo_ext_macos_messages/generated"
mkdir "$scratch/modules"
for source in "$scratch"/src/albedo_ext_macos_messages_wire/*.gleam; do
  name="${source##*/}"
  sed -E \
    -e 's|^import albedo_ext_macos_messages_wire as wire$|import albedo_wire as wire|' \
    -e 's|^import albedo_ext_macos_messages_wire/|import albedo_ext_macos_messages/generated/|' \
    -e 's/^use extra_properties <- decode\.then\(wire\.extras\(.*$/let extra_properties = dict.new()/' \
    -e 's/wire\.whole_number\(\)/decode.int/g' \
    -e 's/^wire\.validated\("[^"]+", \{ (.+) \}\)$/\1/' \
    -e 's/^wire\.validated\("[^"]+", \{ //' \
    -e 's/^(\}\)?) \}\)$/\1/' \
    "$source" >"$scratch/modules/$name"
  if grep -Eq 'wire\.(checked|validated|extras)\(' "$scratch/modules/$name"; then
    printf 'Unexpected validation or extras in %s\n' "$name" >&2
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
