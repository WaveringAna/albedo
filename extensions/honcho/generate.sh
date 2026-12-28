#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
gleam-openapi generate extensions/honcho/honcho.openapi.yaml \
  --package albedo_ext_honcho_wire --out "$scratch" \
  --mode client --codecs-only --omit-checked-encoders --sources-only --no-format

# Keep the typed codecs and use albedo_wire's shared JSON helpers. Honcho
# responses use only the field checks in the typed codecs.
output="extensions/honcho/src/albedo_ext_honcho/generated/v3"
mkdir "$scratch/modules"
for source in "$scratch"/src/albedo_ext_honcho_wire/*.gleam; do
  name="${source##*/}"
  sed -E \
    -e 's|^import albedo_ext_honcho_wire as wire$|import albedo_wire as wire|' \
    -e 's|^import albedo_ext_honcho_wire/|import albedo_ext_honcho/generated/v3/|' \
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
