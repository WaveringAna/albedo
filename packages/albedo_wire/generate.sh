#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."

# Wrapped reads stored responses. Socket events also need codecs even though
# no HTTP operation references their schemas. Individual schemas and relay
# operations opt into extra directions via x-gleam-* markers in openapi.yaml.
exec gleam-openapi generate docs/openapi.yaml \
  --package albedo_wire --out packages/albedo_wire \
  --mode server --omit-operation-helpers --omit-checked-encoders \
  --omit-response-catalog --slim-server-operations --omit-unused-runtime \
  --unreferenced-codec encode --omit-parameter-models \
  --sources-only "$@"
