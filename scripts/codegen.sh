#!/usr/bin/env bash
# Generate untracked OpenAPI wire code (Gleam, Go, and Web) on demand.
# Outputs are hash-stamped under build/.codegen-stamps/ so unchanged specs
# finish in milliseconds.
#
# Usage:
#   scripts/codegen.sh [--all | --gleam | --go | --web] [--force]
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

want_gleam=false
want_go=false
want_web=false
force=false
explicit_target=false

for arg in "$@"; do
  case "$arg" in
  --all)
    want_gleam=true
    want_go=true
    want_web=true
    explicit_target=true
    ;;
  --gleam)
    want_gleam=true
    explicit_target=true
    ;;
  --go)
    want_go=true
    explicit_target=true
    ;;
  --web)
    want_web=true
    explicit_target=true
    ;;
  --force) force=true ;;
  *)
    echo "usage: $0 [--all | --gleam | --go | --web] [--force]" >&2
    exit 2
    ;;
  esac
done

if ! $explicit_target; then
  want_gleam=true
  want_go=true
  if [[ -d web/node_modules ]]; then
    want_web=true
  fi
fi

stamp_dir="$root/build/.codegen-stamps"
mkdir -p "$stamp_dir"

# Serialize across concurrent builds / shell hooks using flock when available.
if [[ -z ${ALBEDO_CODEGEN_LOCKED:-} ]] && command -v flock >/dev/null 2>&1; then
  export ALBEDO_CODEGEN_LOCKED=1
  exec flock "$root/build/.codegen.lock" "$0" "$@"
fi

hash_files() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$@" | sha256sum | awk '{print $1}'
  else
    shasum -a 256 "$@" | shasum -a 256 | awk '{print $1}'
  fi
}

hash_string() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  else
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  fi
}

tool_identity() {
  local bin="$1"
  local resolved
  resolved="$(command -v "$bin" 2>/dev/null || true)"
  if [[ -n $resolved && -f $resolved ]]; then
    printf '%s:%s' "$resolved" "$(hash_files "$resolved")"
  else
    printf '%s:missing' "$bin"
  fi
}

need_regen() {
  local name="$1"
  local key="$2"
  shift 2
  if $force; then
    return 0
  fi
  local sentinel
  for sentinel in "$@"; do
    [[ -f $sentinel ]] || return 0
  done
  local stamp="$stamp_dir/$name.sha256"
  [[ -f $stamp ]] || return 0
  [[ "$(cat "$stamp")" == "$key" ]] && return 1
  return 0
}

write_stamp() {
  local name="$1"
  local key="$2"
  printf '%s\n' "$key" >"$stamp_dir/$name.sha256"
}

# shellcheck disable=SC2329 # invoked indirectly through launch
run_apigen() {
  if [[ -n ${ALBEDO_APIGEN_BIN:-} ]]; then
    "$ALBEDO_APIGEN_BIN" -root "$root" "$@"
  elif command -v go >/dev/null 2>&1; then
    go -C cli/tools/apigen run . -root "$root" "$@"
  elif command -v albedo-apigen >/dev/null 2>&1; then
    albedo-apigen -root "$root" "$@"
  else
    echo "neither ALBEDO_APIGEN_BIN, go, nor albedo-apigen is available" >&2
    return 1
  fi
}

pids=()
names=()
stamps=()

launch() {
  local name="$1"
  local key="$2"
  shift 2
  "$@" &
  pids+=("$!")
  names+=("$name")
  stamps+=("$key")
}

if $want_gleam; then
  gleam_openapi_id="$(tool_identity gleam-openapi)"
  gleam_targets=(
    "albedo_wire|docs/openapi.yaml|packages/albedo_wire/generate.sh|packages/albedo_wire/src/albedo_wire.gleam"
    "ext_bedrock|extensions/bedrock/bedrock_converse.openapi.yaml|extensions/bedrock/generate.sh|extensions/bedrock/src/albedo_ext_bedrock/generated/converse.gleam"
    "ext_discord|extensions/discord/discord.openapi.yaml|extensions/discord/generate.sh|extensions/discord/src/albedo_ext_discord/generated/discord_api/bot.gleam"
    "ext_honcho|extensions/honcho/honcho.openapi.yaml|extensions/honcho/generate.sh|extensions/honcho/src/albedo_ext_honcho/generated/v3/v3.gleam"
    "ext_macos_messages|extensions/macos_messages/bridge.openapi.yaml|extensions/macos_messages/generate.sh|extensions/macos_messages/src/albedo_ext_macos_messages/generated/unreferenced.gleam"
    "ext_mcp|extensions/mcp/mcp_client.openapi.yaml|extensions/mcp/generate.sh|extensions/mcp/src/albedo_ext_mcp/generated/protocol/protocol.gleam"
    "ext_mistral|extensions/mistral/mistral.openapi.yaml|extensions/mistral/generate.sh|extensions/mistral/src/albedo_ext_mistral/generated/chat.gleam"
    "pkg_anthropic|packages/albedo_anthropic/anthropic.openapi.yaml|packages/albedo_anthropic/generate.sh|packages/albedo_anthropic/src/albedo_anthropic/generated/protocol.gleam"
    "pkg_gemini|packages/albedo_gemini/gemini.openapi.yaml|packages/albedo_gemini/generate.sh|packages/albedo_gemini/src/albedo_gemini/generated/protocol.gleam"
    "pkg_openai|packages/albedo_openai/openai.openapi.yaml|packages/albedo_openai/generate.sh|packages/albedo_openai/src/albedo_openai/generated/protocol.gleam"
    "pkg_questions|packages/albedo_questions/compat.openapi.yaml|packages/albedo_questions/generate.sh|packages/albedo_questions/src/albedo_questions/generated/compat.gleam"
    "app_acp_client|apps/albedo/src/albedo/agent/acp_client/acp_client.openapi.yaml|apps/albedo/src/albedo/agent/acp_client/generate.sh|apps/albedo/src/albedo/agent/acp_client/generated/wire/acp.gleam"
  )

  for entry in "${gleam_targets[@]}"; do
    IFS='|' read -r name spec script sentinel <<<"$entry"
    key="$(hash_string "$(hash_files "$spec" "$script"):$gleam_openapi_id")"
    if need_regen "$name" "$key" "$sentinel"; then
      launch "$name" "$key" bash "$script"
    fi
  done

  apigen_id="$(tool_identity albedo-apigen)"
  digest_key="$(hash_string "$(hash_files docs/openapi.yaml):$apigen_id")"
  if need_regen "gleam_digest" "$digest_key" "apps/albedo/src/albedo/http/api_digest.gleam"; then
    launch "gleam_digest" "$digest_key" run_apigen -only gleam-digest
  fi
fi

if $want_go; then
  apigen_id="$(tool_identity albedo-apigen)"
  go_inputs=(docs/openapi.yaml cli/tools/apigen/*.go cli/tools/apigen/*.tmpl)
  go_key="$(hash_string "$(hash_files "${go_inputs[@]}"):$apigen_id")"
  if need_regen "go_protocol" "$go_key" \
    "cli/internal/daemon/protocol/api.gen.go" \
    "cli/internal/daemon/protocol/digest.gen.go" \
    "cli/internal/daemon/protocol/patches.gen.go" \
    "cli/internal/daemon/protocol/recovery.gen.go"; then
    launch "go_protocol" "$go_key" run_apigen -only go
  fi
fi

if $want_web; then
  apigen_id="$(tool_identity albedo-apigen)"
  web_digest_key="$(hash_string "$(hash_files docs/openapi.yaml):$apigen_id")"
  if need_regen "web_digest" "$web_digest_key" "web/src/lib/api-digest.gen.ts"; then
    launch "web_digest" "$web_digest_key" run_apigen -only web-digest
  fi

  if [[ -d web/node_modules ]]; then
    web_key="$(hash_files docs/openapi.yaml web/scripts/apigen.mjs web/package-lock.json)"
    if need_regen "web_api" "$web_key" "web/src/lib/api.gen.d.ts"; then
      launch "web_api" "$web_key" node web/scripts/apigen.mjs
    fi
  fi
fi

failed=0
for i in "${!pids[@]}"; do
  if wait "${pids[$i]}"; then
    write_stamp "${names[$i]}" "${stamps[$i]}"
  else
    echo "codegen failed: ${names[$i]}" >&2
    failed=1
  fi
done

exit "$failed"
