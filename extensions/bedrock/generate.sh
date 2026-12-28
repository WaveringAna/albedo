#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
gleam-openapi generate extensions/bedrock/bedrock_converse.openapi.yaml \
  --package albedo_ext_bedrock_wire --out "$scratch" \
  --mode client --codecs-only --omit-checked-encoders --sources-only --no-format

# Keep the typed codecs and use albedo_wire's shared JSON helpers. The checked
# wrappers need a separate schema evaluator. Bedrock responses use only the
# field checks in the codecs, as before generation.
output="extensions/bedrock/src/albedo_ext_bedrock/generated"
mkdir "$scratch/modules"
python3 - "$scratch/src/albedo_ext_bedrock_wire" "$scratch/modules" <<'PY'
import pathlib, re, sys

src_dir, out_dir = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
marker = re.compile(r'wire\.validated\("[^"]*", ')

def unwrap_validated(text: str) -> str:
    while True:
        match = marker.search(text)
        if not match:
            return text
        start = match.end()
        depth = 1
        i = start
        in_str = False
        esc = False
        while i < len(text) and depth > 0:
            ch = text[i]
            if in_str:
                if esc:
                    esc = False
                elif ch == '\\':
                    esc = True
                elif ch == '"':
                    in_str = False
            elif ch == '"':
                in_str = True
            elif ch == '(':
                depth += 1
            elif ch == ')':
                depth -= 1
            i += 1
        if depth != 0:
            raise SystemExit("Unbalanced wire.validated call")
        inner = text[start : i - 1].strip()
        if inner.startswith("{") and inner.endswith("}"):
            inner = inner[1:-1].strip()
        text = text[: match.start()] + inner + text[i:]

for source in sorted(src_dir.glob("*.gleam")):
    text = source.read_text()
    text = re.sub(r"^import albedo_ext_bedrock_wire as wire$", "import albedo_wire as wire", text, flags=re.M)
    text = re.sub(r"^import albedo_ext_bedrock_wire/", "import albedo_ext_bedrock/generated/", text, flags=re.M)
    text = unwrap_validated(text)
    if re.search(r"wire\.(checked|validated)\(", text):
        raise SystemExit(f"Unexpected validation wrapper in {source.name}")
    (out_dir / source.name).write_text(text)
PY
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
