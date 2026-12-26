# albedo-model

`albedo-model` runs local ONNX text classifiers on the CPU. One process serves
every model. It loads a model on first use, keeps it loaded between requests,
unloads it when idle, and stops when no model is left. It never downloads
anything: a request names files that are already on disk, and the caller checks
their hashes.

Nothing in the daemon starts it yet, so the daemon package and the release
packages do not include it. `nix build .#model` builds it.

## Models

A model needs an ONNX file and a Hugging Face `tokenizer.json`. Its inputs are
`input_ids` and, optionally, `attention_mask`. Its first output is one of:

- `[1, tokens, labels]` from a token classifier, such as a secrets tagger.
- `[1, labels]` from a text classifier.

## Protocol

Each frame on standard input and output is a four-byte big-endian length and one
JSON object. [`src/wire.rs`](src/wire.rs) defines the messages and the 32 MiB
limit on requests.

The runner first sends `{"event": "ready", "protocol": 1}`. Then send requests:

```json
{
  "op": "run",
  "id": 1,
  "model": {
    "onnx": "/path/tagger.int8.onnx",
    "tokenizer": "/path/tokenizer.json",
    "window": 512,
    "overlap": 128
  },
  "text": "Mary Smith"
}
```

The runner cuts the text into windows of `window` tokens, counting the tokens
the tokenizer adds, and repeats `overlap` tokens between neighbors. It answers
each window in order, then sends one last event:

```json
{ "event": "window", "id": 1, "start": 0, "end": 10, "tokens": [[0, 0, 4, 1], [1, 4, 10, 1]] }
{ "event": "done", "id": 1 }
```

- `start` and `end` give the range of the text that the window read. They count
  Unicode scalar values, as Python strings do. Use `end` for progress.
- `tokens` lists `[index, start, end, label]` for each token whose best label is
  not 0. Label 0 must mean "nothing found". The index counts the window's tokens
  that cover text, so a gap between two indexes means that label 0 came between
  them.
- `scores` replaces `tokens` for a text classifier and holds the raw output for
  each label.

`{"op": "cancel", "id": 1}` stops a request before its next window. The last
event is then `cancelled`, or `done` if the request finished first. The last
event frees the id for reuse.

A failed request ends with `{"event": "error", "id": 1, "code": …}`:

| Code              | Meaning                                             |
| ----------------- | --------------------------------------------------- |
| `invalid_request` | The id belongs to a request that is still running.  |
| `model_missing`   | The ONNX file or the tokenizer is absent.           |
| `model_invalid`   | The files do not load, or no window size fits them. |
| `run_failed`      | The model loaded but could not read this text.      |

`{"event": "fatal", "code": …}` ends the process. The code is `runtime_missing`
when ONNX Runtime does not load, and `invalid_request` for a frame that does not
follow the protocol.

Close standard input to stop the runner. It drops running requests without an
event and exits once each model finishes its current window. A model that is
still loading finishes loading first, which takes about 3 seconds for the 305 MB
secrets model. A caller in a hurry can kill it, because it writes nothing to
disk.

The runner also exits, with status 0, when its last model is unloaded. If it
ends with a request unanswered, start it again and send the request again.

An int8 model can label a few tokens differently on ARM and x86-64, because ONNX
Runtime rounds differently in each processor's code.

## Queues and memory

Each model runs on a thread of its own, so a request never queues behind another
model. Requests for one model take turns, one window each. A short check during
a long scan waits for a window or two of that scan, not for all of it.

`--threads N` sets the CPU threads each model uses. The default is the number of
cores, up to 4. `--idle-seconds N` sets how long an unused model stays loaded.
The default is 300. When the last model is unloaded, the runner exits, because
the memory allocator would otherwise keep about 280 MB of what the secrets model
used.

## Privacy

Input text can hold secrets. The runner never logs it or writes it to disk, and
names failures by code alone. A panic prints only its source location.

The official ONNX Runtime builds for Linux and macOS report usage to Microsoft
by default from version 1.29.
[`nix/packages/onnxruntime.nix`](../../nix/packages/onnxruntime.nix) pins the
last release line without that code and refuses a library that contains the
endpoint. A library named by `ALBEDO_ONNXRUNTIME_LIB` skips that check, so a
program that starts the runner must also set `ORT_DISABLE_TELEMETRY=1`.

## Build and test

The runner loads ONNX Runtime from `ALBEDO_ONNXRUNTIME_LIB`, or from
`../lib/onnxruntime` beside its executable. `nix develop` sets the variable for
the tests:

```sh
cargo test --release --locked --manifest-path native/model/Cargo.toml
```

The tests use tiny models that
[`tests/fixtures/make.py`](tests/fixtures/make.py) writes.
