#!/usr/bin/env bash
# Keep spindle from uploading a CI cache again when nothing that shapes it changed.
#
#   test/ci-skip-unchanged-cache.sh CACHED_PATH... -- INPUT...
#
# Spindle saves every `cache:` entry after each run, and has no policy for an
# unchanged one. It saves nothing for an entry whose paths are all missing, and
# keeps the stored copy. So the first path carries a stamp of the inputs' git
# objects: when the restored stamp matches, this moves the paths aside. Run it as
# the last step, after the builds that fill the cache.
set -euo pipefail

paths=()
while (($#)) && [[ $1 != -- ]]; do
  paths+=("$1")
  shift
done
if (($# < 2 || ${#paths[@]} == 0)); then
  echo "usage: $0 CACHED_PATH... -- INPUT..." >&2
  exit 2
fi
shift

inputs=""
for input in "$@"; do
  inputs+="$input $(git rev-parse --verify "HEAD:$input")"$'\n'
done

stamp="${paths[0]}/.ci-inputs"
if [[ -f $stamp && "$(<"$stamp")"$'\n' == "$inputs" ]]; then
  for path in "${paths[@]}"; do
    [[ ! -e $path ]] || mv "$path" "$path.unchanged"
  done
  echo "unchanged, not saving: ${paths[*]}"
else
  mkdir -p "${paths[0]}"
  printf '%s' "$inputs" >"$stamp"
  echo "changed, saving: ${paths[*]}"
fi
