# Trace export (`albedo_ext_export`)

`"export"` ([`extension.gleam`](src/albedo_ext_export/extension.gleam), on by
default) makes a redacted copy of a session's history that a person checks and
saves. `/export` starts it in the [web client](../../robot-docs/web.md) and the
[TUI](../../robot-docs/tui.md). A small model finds secrets and personal details
on the daemon's machine. The session itself is only read.

- **Requires**: `[]`
- **Uses**: `capability.History`
- **Tables**: `export_jobs`, `export_findings`
- **Plugins**: `SettingsPlugin`, `CommandPlugin`, `ClientPlugin`,
  `StartupPlugin`

The HTTP contract is the `export` part of [OpenAPI](../../docs/openapi.yaml),
under `/extensions/export/`.

## One export

[`coordinator.gleam`](src/albedo_ext_export/coordinator.gleam) is the one actor
that admits exports, one at a time per daemon.
[`job.gleam`](src/albedo_ext_export/job.gleam) runs each on a process of its
own, in these phases:

1. `checking` and `downloading`: find the model, or download what is missing.
2. `collecting`: copy the chosen history into a private staging file.
3. `scanning`: redact it in batches.
4. `packaging`: write the report, the manifest and the zip, then publish the job
   for review.

The create request picks the job's id, so a client that lost the answer can ask
again without starting a second export. An export goes on when the client
closes. A cancel stops the worker before it answers. If a job crashes, the
coordinator logs its ID and exception class, discards the partial export and
reports an internal failure. The exception reason can contain private text.

Files are private to the user, under `$ALBEDO_HOME/export/jobs/<id>/`. At
startup the daemon fails exports an earlier one left running (`interrupted`) and
deletes every directory without a copy to review or save. Deleting a session
deletes its exports.

## The model

[`model.gleam`](src/albedo_ext_export/model.gleam) pins a Hugging Face
repository, a revision, and each file's size and SHA-256.
[`albedo_local_models`](../../packages/albedo_local_models/README.md) uses a
copy from the user's Hugging Face cache when one matches, and otherwise
downloads the files into `$ALBEDO_HOME/models` through the `export`
[network route](../../robot-docs/network.md). Only creating an export downloads
anything. A stopped download keeps what arrived for the next export. The setting
`export.huggingFaceCache` names another cache folder.

[`albedo-model`](../../native/model/README.md) runs the model on the CPU. The
Nix package and the Linux releases ship it. In a checkout, build it and name it:

```sh
cargo build --release --manifest-path native/model/Cargo.toml
export ALBEDO_MODEL_RUNNER=$PWD/native/model/target/release/albedo-model
```

The dev shells set `ALBEDO_ONNXRUNTIME_LIB`. Without a runner, creating an
export is refused with `runner_missing`. `ALBEDO_EXPORT_MODEL` names a JSON file
that replaces the pin, for tests and for trying a new model.

The runner starts with an export and exits with it, so the model takes no memory
in between.

## What a trace holds

A create records the session's last position and last provider request, and
[`trace_source`](../../packages/albedo_sdk/src/albedo_sdk/trace_source.gleam)
reads up to there in one snapshot. The scope is the whole history, or the rows
from the newest user row on.

[`events.gleam`](src/albedo_ext_export/events.gleam) turns rows into typed
events and marks which strings are free text. The trace's own structure, such as
event types, positions, times and token counts, is kept as it is. A provider's
raw items, account names and error texts are never copied.

What is left out is listed on its event and counted on the job:
`encrypted_reasoning`, `provider_opaque`, `image`, `attachment`,
`tool_output_truncated`, `oversized_text` (over 8 MiB) and `undecodable_row`.

## Redaction

First [`secrets.gleam`](src/albedo_ext_export/secrets.gleam) replaces every
credential in the daemon's own files, also when it is JSON-escaped, base64 or
percent-encoded. A credential file that exists but cannot be read fails the
export. Values shorter than eight bytes are not matched. These values never
leave the daemon's process. They are looked for again in everything written, and
one that is still there fails the export with `known_secret_survived`.

Then the [worker](../../python/runtime/services/albedo_redact.py) combines the
model with rules for the rest. A redacted number becomes a string. Two keys of
one object that become the same fail the export.

A marker is `[REDACTED:<category>#<n>]`, with one number per value in an export.
Findings give the row, a JSON Pointer, and Unicode scalar offsets into the
redacted string, never the original text.

## Worker protocol

[`worker.gleam`](src/albedo_ext_export/worker.gleam) starts one Python worker
per export, and the worker starts the runner. Frames are a 4-byte big-endian
length and one JSON object, at most 32 MiB.

- The worker first sends `hello` with its protocol, rules version and
  categories, or `fatal` with a code.
- `redact` carries at most 64 items and 4 MiB of text, or one larger item.
- The worker answers with `progress` frames and then one `result` or `error`.
- `close` ends it.

A reply with other keys, spans that do not fit, an unknown category or a changed
marker fails the export. So does a worker that is silent for 120 seconds. There
is no retry, and nothing the worker sends is logged.

## Review

The preview pages through the exact bytes of `trace.jsonl`. Approving needs the
job's current `ETag`, and only an approved job serves its zip, which holds
`trace.jsonl`, `redaction-report.json` and `manifest.json`.
