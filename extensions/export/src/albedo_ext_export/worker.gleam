//// The redaction worker's side of the export, over the framed protocol
//// agreed with the worker (README.md, "Worker protocol"). One
//// worker process serves one export and dies with it. Every reply is
//// checked before it is used: a reply that names other keys, spans out of
//// order or out of range, a category the worker did not announce, a
//// changed known-secret marker, or a marker of the wrong shape fails the
//// export. Nothing the worker sends, and none of its stderr, is logged.

import albedo_clock
import albedo_env
import albedo_ext_export/ledger
import albedo_ext_export/model
import albedo_ext_export/secrets
import albedo_ext_export/stop.{type Stop, Cancelled, Failed}
import albedo_ports
import albedo_sdk/helper
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub type Worker {
  Worker(port: Port, rules_version: String, categories: List(String))
}

pub type Item {
  Item(key: String, text: String, keeps: List(secrets.Keep))
}

pub type Source {
  Model
  Rule
  Keep
}

pub fn source_name(source: Source) -> String {
  case source {
    Model -> "model"
    Rule -> "rule"
    Keep -> "keep"
  }
}

pub type Span {
  Span(start: Int, end: Int, category: String, source: Source)
}

pub type Reply {
  Reply(key: String, text: String, spans: List(Span))
}

/// The categories a worker may announce: the tagger's, never
/// `known_secret`, which only the known-secret pass marks.
const categories = [
  "person", "address", "gov_id", "email", "financial", "phone", "sensitive",
  "date_of_birth", "ip_address", "secret_token", "secret_password",
  "secret_connection", "secret_private_key", "opaque_blob",
]

/// How long the worker may take to load its model and answer hello.
const hello_ms = 120_000

/// How long the worker may stay silent during a batch; it sends progress
/// at least every few seconds while it works.
const idle_ms = 120_000

/// CPU threads the worker's inference may use.
const threads = "2"

type Hello {
  Hello(protocol: Int, rules_version: String, categories: List(String))
  Fatal(code: String)
}

/// Starts a worker that runs the model in `files` and waits for its hello.
pub fn start(files: model.Files, cancel: Subject(Nil)) -> Result(Worker, Stop) {
  use runner <- result.try(
    model.runner() |> result.replace_error(Failed(ledger.RunnerMissing)),
  )
  use port <- result.try(
    helper.open(
      script: "runtime/services/albedo_redact.py",
      label: "redact",
      environment: environment(runner, files),
      settings: [albedo_ports.Packet(4)],
    )
    |> result.replace_error(Failed(ledger.WorkerFailed)),
  )
  let answer = {
    use frame <- result.try(next(port, cancel, hello_ms))
    greeted(port, frame)
  }
  case answer {
    Ok(_) -> Nil
    Error(_) -> albedo_ports.kill(port)
  }
  answer
}

fn environment(runner: String, files: model.Files) -> List(#(String, String)) {
  let library = case albedo_env.lookup("ALBEDO_ONNXRUNTIME_LIB") {
    Some(path) -> [#("ALBEDO_ONNXRUNTIME_LIB", path)]
    None -> []
  }
  [
    #("ALBEDO_REDACT_PROTOCOL", "1"),
    #("ALBEDO_MODEL_RUNNER", runner),
    #("ALBEDO_REDACT_ONNX", files.tagger),
    #("ALBEDO_REDACT_TOKENIZER", files.tokenizer),
    #("ALBEDO_REDACT_THREADS", threads),
    ..library
  ]
}

fn hello_decoder() -> decode.Decoder(Hello) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "hello" -> {
      use protocol <- decode.field("protocol", decode.int)
      use rules_version <- decode.field("rules_version", decode.string)
      use categories <- decode.field("categories", decode.list(decode.string))
      decode.success(Hello(protocol:, rules_version:, categories:))
    }
    "fatal" ->
      decode.field("code", decode.string, fn(code) {
        decode.success(Fatal(code))
      })
    _ -> decode.failure(Fatal(""), "hello")
  }
}

fn greeted(port: Port, frame: BitArray) -> Result(Worker, Stop) {
  case json.parse_bits(frame, hello_decoder()) {
    Ok(Hello(1, rules_version, announced)) ->
      case
        announced != []
        && list.all(announced, list.contains(categories, _))
        && list.unique(announced) == announced
      {
        True -> Ok(Worker(port, rules_version, announced))
        False -> Error(Failed(ledger.WorkerInvalidReply))
      }
    Ok(Fatal("runtime_missing")) -> Error(Failed(ledger.RunnerMissing))
    Ok(Fatal("model_missing")) | Ok(Fatal("model_invalid")) ->
      Error(Failed(ledger.ModelUnusable))
    Ok(Fatal(_)) -> Error(Failed(ledger.WorkerFailed))
    Ok(Hello(..)) | Error(_) -> Error(Failed(ledger.WorkerInvalidReply))
  }
}

/// Asks the worker to stop and waits for it; kills it when it does not.
pub fn stop(worker: Worker) -> Nil {
  albedo_ports.command(worker.port, <<"{\"type\":\"close\"}":utf8>>)
  let deadline = albedo_clock.monotonic_ms() + 5000
  case await_exit(worker.port, deadline) {
    True -> Nil
    False -> albedo_ports.kill(worker.port)
  }
}

/// Kills the worker at once.
pub fn kill(worker: Worker) -> Nil {
  albedo_ports.kill(worker.port)
}

fn await_exit(port: Port, deadline: Int) -> Bool {
  case albedo_ports.next(port, albedo_ports.remaining(deadline)) {
    Ok(albedo_ports.Exited(_)) -> True
    Ok(_) -> await_exit(port, deadline)
    Error(Nil) -> False
  }
}

type Event {
  Frame(BitArray)
  Exit
  Cancel
  Silent
}

/// The next frame, waiting at most `wait` ms of silence.
fn next(port: Port, cancel: Subject(Nil), wait: Int) -> Result(BitArray, Stop) {
  let event =
    process.new_selector()
    |> albedo_ports.select(port, fn(event) {
      case event {
        albedo_ports.Data(bytes) -> Frame(bytes)
        albedo_ports.Exited(_) -> Exit
        _ -> Silent
      }
    })
    |> process.select_map(cancel, fn(_) { Cancel })
    |> process.selector_receive(wait)
  case event {
    Ok(Frame(bytes)) -> Ok(bytes)
    Ok(Exit) -> Error(Failed(ledger.WorkerFailed))
    Ok(Cancel) -> Error(Cancelled)
    Ok(Silent) -> next(port, cancel, wait)
    Error(Nil) -> Error(Failed(ledger.WorkerTimeout))
  }
}

/// Redacts one batch. `progress` hears how many scalars of the batch the
/// worker has finished.
pub fn redact(
  worker: Worker,
  batch: Int,
  items: List(Item),
  cancel: Subject(Nil),
  progress: fn(Int) -> Nil,
) -> Result(List(Reply), Stop) {
  let request =
    json.object([
      #("type", json.string("redact")),
      #("batch", json.int(batch)),
      #(
        "items",
        json.array(items, fn(item) {
          json.object([
            #("key", json.string(item.key)),
            #("text", json.string(item.text)),
            #(
              "keep",
              json.array(item.keeps, fn(keep) {
                json.object([
                  #("start", json.int(keep.start)),
                  #("end", json.int(keep.end)),
                  #("category", json.string(secrets.category)),
                ])
              }),
            ),
          ])
        }),
      ),
    ])
  use _ <- result.try(
    albedo_ports.send(
      worker.port,
      json.to_string_tree(request) |> bytes_tree.from_string_tree,
    )
    |> result.replace_error(Failed(ledger.WorkerFailed)),
  )
  await_result(worker, batch, items, cancel, progress)
}

type Answer {
  Progress(done: Int)
  Result(items: List(#(String, String, List(#(Int, Int, String, String)))))
  Refused(code: String)
}

fn await_result(
  worker: Worker,
  batch: Int,
  items: List(Item),
  cancel: Subject(Nil),
  progress: fn(Int) -> Nil,
) -> Result(List(Reply), Stop) {
  use frame <- result.try(next(worker.port, cancel, idle_ms))
  let answer = {
    use kind <- decode.field("type", decode.string)
    // A worker that fails outside any batch says `fatal`, with no batch,
    // and exits; every other frame names its batch.
    use number <- decode.then(case kind {
      "fatal" -> decode.success(batch)
      _ -> decode.at(["batch"], decode.int)
    })
    case kind, number == batch {
      "fatal", _ -> {
        use code <- decode.field("code", decode.string)
        decode.success(Refused(code))
      }
      "progress", True -> {
        use done <- decode.field("done", decode.int)
        decode.success(Progress(done))
      }
      "result", True -> {
        use replies <- decode.field("items", decode.list(item_decoder()))
        decode.success(Result(replies))
      }
      "error", True -> {
        use code <- decode.field("code", decode.string)
        decode.success(Refused(code))
      }
      _, _ -> decode.failure(Refused(""), "reply to this batch")
    }
  }
  case json.parse_bits(frame, answer) {
    Error(_) -> Error(Failed(ledger.WorkerInvalidReply))
    Ok(Progress(done)) -> {
      progress(done)
      await_result(worker, batch, items, cancel, progress)
    }
    Ok(Refused("too_large")) -> Error(Failed(ledger.TooLarge))
    Ok(Refused(_)) -> Error(Failed(ledger.WorkerFailed))
    Ok(Result(replies)) ->
      check(worker, items, replies)
      |> result.replace_error(Failed(ledger.WorkerInvalidReply))
  }
}

/// The replies, when they answer exactly `items` in order with valid spans.
fn check(
  worker: Worker,
  items: List(Item),
  replies: List(#(String, String, List(#(Int, Int, String, String)))),
) -> Result(List(Reply), Nil) {
  use pairs <- result.try(
    list.strict_zip(items, replies) |> result.replace_error(Nil),
  )
  list.try_map(pairs, fn(pair) {
    let #(item, #(key, text, raw)) = pair
    use <- bool.guard(key != item.key, Error(Nil))
    use spans <- result.try(list.try_map(raw, span(worker, _)))
    use pieces <- result.try(slices(<<text:utf8>>, 0, spans, []))
    use <- bool.guard(!ordered(spans, -1), Error(Nil))
    let kept =
      list.filter_map(list.zip(spans, pieces), fn(pair) {
        case { pair.0 }.source {
          Keep -> Ok(pair.1)
          _ -> Error(Nil)
        }
      })
    use <- bool.guard(
      kept != list.map(item.keeps, fn(keep) { keep.marker }),
      Error(Nil),
    )
    use <- bool.guard(
      !list.all(list.zip(spans, pieces), fn(pair) {
        case { pair.0 }.source {
          Keep -> True
          _ -> marker(pair.1, { pair.0 }.category)
        }
      }),
      Error(Nil),
    )
    Ok(Reply(key, text, spans))
  })
}

fn span(worker: Worker, raw: #(Int, Int, String, String)) -> Result(Span, Nil) {
  let #(start, end, category, source) = raw
  use source <- result.try(case source {
    "model" -> Ok(Model)
    "rule" -> Ok(Rule)
    "keep" -> Ok(Keep)
    _ -> Error(Nil)
  })
  let known = case source {
    Keep -> category == secrets.category
    _ -> list.contains(worker.categories, category)
  }
  case known && start >= 0 && end > start {
    True -> Ok(Span(start, end, category, source))
    False -> Error(Nil)
  }
}

fn ordered(spans: List(Span), after: Int) -> Bool {
  case spans {
    [] -> True
    [span, ..rest] -> span.start >= after && ordered(rest, span.end)
  }
}

/// The text of each span, walking the UTF-8 bytes once. Fails when a span
/// passes the end.
fn slices(
  bytes: BitArray,
  at: Int,
  spans: List(Span),
  acc: List(String),
) -> Result(List(String), Nil) {
  case spans {
    [] -> Ok(list.reverse(acc))
    [span, ..rest] -> {
      use start <- result.try(skip(bytes, span.start - at))
      use #(piece, after) <- result.try(
        take(start, span.end - span.start, <<>>),
      )
      use piece <- result.try(bit_string(piece))
      slices(after, span.end, rest, [piece, ..acc])
    }
  }
}

fn skip(bytes: BitArray, count: Int) -> Result(BitArray, Nil) {
  case count, bytes {
    0, _ -> Ok(bytes)
    _, _ if count < 0 -> Error(Nil)
    _, <<_:utf8_codepoint, rest:bytes>> -> skip(rest, count - 1)
    _, _ -> Error(Nil)
  }
}

fn take(
  bytes: BitArray,
  count: Int,
  acc: BitArray,
) -> Result(#(BitArray, BitArray), Nil) {
  case count, bytes {
    0, _ -> Ok(#(acc, bytes))
    _, <<scalar:utf8_codepoint, rest:bytes>> ->
      take(rest, count - 1, <<acc:bits, scalar:utf8_codepoint>>)
    _, _ -> Error(Nil)
  }
}

fn bit_string(bytes: BitArray) -> Result(String, Nil) {
  bit_array.to_string(bytes)
}

/// Whether `text` is exactly `[REDACTED:<category>#<n>]`.
fn marker(text: String, category: String) -> Bool {
  case string.split_once(text, "[REDACTED:" <> category <> "#") {
    Ok(#("", rest)) ->
      case string.split_once(rest, "]") {
        Ok(#(number, "")) ->
          case int.parse(number) {
            Ok(n) -> n >= 1 && int.to_string(n) == number
            Error(Nil) -> False
          }
        _ -> False
      }
    _ -> False
  }
}

/// One item of a result: its key, its text and the spans in it.
fn item_decoder() -> decode.Decoder(
  #(String, String, List(#(Int, Int, String, String))),
) {
  use key <- decode.field("key", decode.string)
  use text <- decode.field("text", decode.string)
  use spans <- decode.field(
    "spans",
    decode.list({
      use start <- decode.field("start", decode.int)
      use end <- decode.field("end", decode.int)
      use category <- decode.field("category", decode.string)
      use source <- decode.field("source", decode.string)
      decode.success(#(start, end, category, source))
    }),
  )
  decode.success(#(key, text, spans))
}
