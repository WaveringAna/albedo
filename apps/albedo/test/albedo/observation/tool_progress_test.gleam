//// The live preview of a streaming Python call (`observation/tool_progress`).
////
//// The scanner reads JSON arguments one provider fragment at a time and keeps
//// only a bounded window of the decoded `code` string. Its defects are
//// splitting bugs (an escape, a surrogate pair, or a key cut across two
//// fragments), offset arithmetic (`offset_scalars` counts decoded scalars,
//// not JSON bytes), title extraction, and the per-attempt bookkeeping of
//// calls. All of them are visible in the pure projection, so these checks
//// replace the end-to-end cases that streamed the same arguments through a
//// fake provider. The oracle decodes the whole argument document with
//// `gleam/json` and reads the contract in docs/http-streams.md: the preview is
//// the last 512 decoded scalars, its offset counts the scalars before it, and
//// excess generating calls disable previews for the attempt.

import albedo/kernel/commands/tool_progress.{
  type Projection, type Snapshot, Generating, Running, Snapshot,
}
import albedo/kernel/execution/tool as cell_tool
import albedo_property
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

const window = 512

const max_calls = 32

// Generated argument documents.

type Style {
  Raw
  Short
  Unicode
}

type Piece {
  Piece(codepoint: Int, style: Style)
}

type Value {
  Str(List(Piece))
  Num(Int)
  Obj(List(#(String, Value)))
  Arr(List(Value))
}

type Document {
  Document(members: List(#(String, Value)), spacing: Int)
}

// Scalars the code string draws from: ASCII, whitespace, the characters
// JSON must escape, two- three- and four-byte UTF-8, and a control character.
const alphabet = [
  97, 98, 32, 32, 10, 10, 35, 9, 34, 92, 47, 233, 26_085, 128_512, 1, 13, 8,
]

fn piece() -> Generator(Piece) {
  use codepoint, style <- qcheck.map2(
    qcheck.from_generators(qcheck.return(97), list.map(alphabet, qcheck.return)),
    qcheck.from_generators(qcheck.return(Raw), [
      qcheck.return(Short),
      qcheck.return(Unicode),
    ]),
  )
  Piece(codepoint, style)
}

/// Code text: short runs of mixed scalars, sometimes a run long enough to push
/// the start out of the 512-scalar window.
fn code() -> Generator(List(Piece)) {
  let run = {
    use length <- qcheck.map(qcheck.bounded_int(400, 700))
    list.repeat(Piece(97, Raw), length)
  }
  let segment =
    qcheck.from_weighted_generators(#(6, qcheck.list_from(piece())), [
      #(1, run),
    ])
  qcheck.generic_list(segment, qcheck.bounded_int(0, 4))
  |> qcheck.map(list.flatten)
}

fn key() -> Generator(String) {
  qcheck.from_generators(qcheck.return("x"), [
    qcheck.return("cod"),
    qcheck.return("codes"),
    qcheck.return("name"),
    qcheck.return("ode"),
  ])
}

/// A value that is not the projected code. Nested objects may contain their
/// own `code` keys, which the projection must ignore.
fn other(depth: Int) -> Generator(Value) {
  let leaves = [
    qcheck.map(code(), Str),
    qcheck.map(qcheck.bounded_int(0, 99), Num),
  ]
  case depth {
    0 -> qcheck.from_generators(qcheck.map(code(), Str), leaves)
    _ ->
      qcheck.from_generators(qcheck.map(code(), Str), [
        qcheck.map(qcheck.bounded_int(0, 99), Num),
        qcheck.map(
          qcheck.generic_list(
            qcheck.tuple2(
              qcheck.from_generators(key(), [qcheck.return("code")]),
              other(depth - 1),
            ),
            qcheck.bounded_int(0, 2),
          ),
          Obj,
        ),
        qcheck.map(
          qcheck.generic_list(other(depth - 1), qcheck.bounded_int(0, 2)),
          Arr,
        ),
      ])
  }
}

fn member() -> Generator(#(String, Value)) {
  qcheck.tuple2(key(), other(2))
}

/// An argument object with at most one top-level `code` member, whose value
/// is usually a string.
fn document() -> Generator(Document) {
  use before, code_member, after, spacing <- qcheck.map4(
    qcheck.generic_list(member(), qcheck.bounded_int(0, 2)),
    qcheck.from_weighted_generators(#(8, qcheck.map(code(), Str)), [
      #(1, other(1)),
    ])
      |> qcheck.option_from,
    qcheck.generic_list(member(), qcheck.bounded_int(0, 2)),
    qcheck.bounded_int(0, 2),
  )
  let code_members = case code_member {
    Some(value) -> [#("code", value)]
    None -> []
  }
  Document(list.flatten([before, code_members, after]), spacing)
}

// Serializing, with a chosen escape for each scalar.

fn serialize(document: Document) -> String {
  serialize_object(document.members, space(document.spacing))
}

fn space(spacing: Int) -> String {
  case spacing {
    0 -> ""
    1 -> " "
    _ -> "\n  "
  }
}

fn serialize_object(members: List(#(String, Value)), gap: String) -> String {
  let body =
    members
    |> list.map(fn(member) {
      gap
      <> "\""
      <> member.0
      <> "\""
      <> gap
      <> ":"
      <> gap
      <> serialize_value(member.1, gap)
    })
    |> string.join(",")
  "{" <> body <> gap <> "}"
}

fn serialize_value(value: Value, gap: String) -> String {
  case value {
    Str(pieces) -> "\"" <> string.concat(list.map(pieces, escape)) <> "\""
    Num(number) -> int.to_string(number)
    Obj(members) -> serialize_object(members, gap)
    Arr(values) ->
      "["
      <> string.join(list.map(values, serialize_value(_, gap)), "," <> gap)
      <> "]"
  }
}

fn escape(piece: Piece) -> String {
  let Piece(codepoint, style) = piece
  let short = case codepoint {
    34 -> Some("\\\"")
    92 -> Some("\\\\")
    47 -> Some("\\/")
    10 -> Some("\\n")
    13 -> Some("\\r")
    9 -> Some("\\t")
    8 -> Some("\\b")
    _ -> None
  }
  let must_escape = codepoint < 32 || codepoint == 34 || codepoint == 92
  case style, short {
    Short, Some(text) -> text
    Raw, _ if !must_escape -> scalar(codepoint)
    Raw, Some(text) -> text
    _, _ -> unicode_escape(codepoint)
  }
}

fn unicode_escape(codepoint: Int) -> String {
  case codepoint > 65_535 {
    False -> "\\u" <> hex4(codepoint)
    True -> {
      let offset = codepoint - 65_536
      "\\u"
      <> hex4(55_296 + offset / 1024)
      <> "\\u"
      <> string.lowercase(hex4(56_320 + offset % 1024))
    }
  }
}

fn hex4(value: Int) -> String {
  string.pad_start(int.to_base16(value), 4, "0")
}

fn scalar(codepoint: Int) -> String {
  let assert Ok(cp) = string.utf_codepoint(codepoint)
  string.from_utf_codepoints([cp])
}

/// Cut `text` into fragments at the given scalar offsets.
fn fragments(text: String, cuts: List(Int)) -> List(String) {
  let codepoints = string.to_utf_codepoints(text)
  let length = list.length(codepoints)
  let cuts =
    cuts
    |> list.map(fn(cut) { cut % { length + 1 } })
    |> list.unique
    |> list.sort(int.compare)
  cut_loop(codepoints, cuts, 0, [])
}

fn cut_loop(
  codepoints: List(UtfCodepoint),
  cuts: List(Int),
  at: Int,
  acc: List(String),
) -> List(String) {
  case cuts {
    [] -> list.reverse([string.from_utf_codepoints(codepoints), ..acc])
    [cut, ..rest] -> {
      let #(head, tail) = list.split(codepoints, cut - at)
      cut_loop(tail, rest, cut, [string.from_utf_codepoints(head), ..acc])
    }
  }
}

fn cuts() -> Generator(List(Int)) {
  qcheck.generic_list(qcheck.bounded_int(0, 5000), qcheck.bounded_int(0, 12))
}

// The oracle.

/// The decoded top-level `code` string, read by a real JSON parser.
fn decoded_code(arguments: String) -> Option(String) {
  case json.parse(arguments, decode.at(["code"], decode.string)) {
    Ok(code) -> Some(code)
    Error(_) -> None
  }
}

/// The preview the contract asks for: the last 512 decoded scalars and the
/// number before them, or nothing when there is no code yet.
fn expected_code(code: Option(String)) -> Option(#(Int, String)) {
  case code {
    None | Some("") -> None
    Some(code) -> {
      let scalars = string.to_utf_codepoints(code)
      let before = int.max(0, list.length(scalars) - window)
      Some(#(before, string.from_utf_codepoints(list.drop(scalars, before))))
    }
  }
}

/// The first non-blank line, without leading `#` marks, cut to 160 scalars.
fn expected_title(code: Option(String)) -> Option(String) {
  let line =
    code
    |> option.unwrap("")
    |> string.split("\n")
    |> list.find(fn(line) { string.trim(line) != "" })
  case line {
    Error(_) -> None
    Ok(line) ->
      case strip_marks(string.trim(line)) |> string.trim {
        "" -> None
        title ->
          Some(
            string.to_utf_codepoints(title)
            |> list.take(160)
            |> string.from_utf_codepoints,
          )
      }
  }
}

fn strip_marks(text: String) -> String {
  case string.pop_grapheme(text) {
    Ok(#("#", rest)) -> strip_marks(rest)
    _ -> text
  }
}

// Driving the projection.

fn feed(
  projection: Projection,
  attempt: Int,
  index: Int,
  name: String,
  fragment: String,
) -> tool_progress.Update {
  tool_progress.update(
    projection,
    generation: "g",
    run_id: "r",
    step: 1,
    attempt:,
    output_index: index,
    incoming_name: name,
    fragment:,
  )
}

/// Feed one call's fragments, naming it on the first, and return the final
/// projection with every snapshot it published along the way.
fn stream_call(
  projection: Projection,
  index: Int,
  parts: List(String),
) -> #(Projection, List(Snapshot)) {
  let #(projection, published, _) =
    list.fold(parts, #(projection, [], True), fn(acc, part) {
      let #(projection, published, first) = acc
      let name = case first {
        True -> "python"
        False -> ""
      }
      let update = feed(projection, 1, index, name, part)
      let published = case update.snapshot {
        Some(snapshot) -> [snapshot, ..published]
        None -> published
      }
      #(update.projection, published, False)
    })
  #(projection, list.reverse(published))
}

pub fn preview_matches_decoded_arguments_however_they_are_split_test() -> Nil {
  let generator = qcheck.tuple2(document(), cuts())
  use #(document, cuts) <- albedo_property.run(300, generator)
  let arguments = serialize(document)
  let code = decoded_code(arguments)
  let #(projection, published) =
    stream_call(tool_progress.new(), 0, fragments(arguments, cuts))
  let #(_, flushed) = tool_progress.flush_dirty(projection)
  let assert [snapshot] = tool_progress.snapshots(projection)
  assert #(snapshot.code, snapshot.title)
    == #(expected_code(code), expected_title(code))
  assert snapshot.phase == Generating
  // A subscriber holds the last published snapshot, so it must be current.
  assert list.last(list.append(published, flushed)) == Ok(snapshot)
}

/// Every watcher of a session reads the one projection the actor keeps, so
/// its memory must stay bounded however long the arguments grow.
pub fn projection_memory_is_bounded_by_the_window_test() -> Nil {
  let line = "# " <> string.repeat("x", 1000) <> "\\n"
  let projection_after = fn(lines) {
    let arguments =
      "{\"code\":\"" <> string.repeat(line, lines) <> "print(1)\"}"
    let parts =
      list.repeat(8192, string.length(arguments) / 8192)
      |> list.index_map(fn(size, n) { size * { n + 1 } })
    stream_call(tool_progress.new(), 0, fragments(arguments, parts)).0
  }
  let small = flat_size(projection_after(4))
  let large = flat_size(projection_after(128))
  assert large <= 8192
  assert large <= small + 64
}

@external(erlang, "erts_debug", "flat_size")
fn flat_size(term: a) -> Int

pub fn escaped_keys_and_deep_nesting_disable_the_preview_test() -> Nil {
  // An escaped key, or nesting deeper than 64 levels counting the argument
  // object itself, is outside the scanner's subset. Up to 64 levels, the
  // preview must survive.
  let breakage =
    qcheck.from_weighted_generators(#(1, qcheck.return(None)), [
      #(4, qcheck.map(qcheck.bounded_int(1, 70), Some)),
    ])
  let generator = qcheck.tuple3(code(), breakage, cuts())
  use #(pieces, breakage, cuts) <- albedo_property.run(200, generator)
  let code_text = serialize_value(Str(pieces), "")
  let #(arguments, disabled) = case breakage {
    None -> #("{\"co\\u0064e\":\"x\",\"code\":" <> code_text <> "}", True)
    Some(depth) -> #(
      "{\"x\":"
        <> string.repeat("[", depth)
        <> string.repeat("]", depth)
        <> ",\"code\":"
        <> code_text
        <> "}",
      depth + 1 > 64,
    )
  }
  let #(projection, _) =
    stream_call(tool_progress.new(), 0, fragments(arguments, cuts))
  let assert [snapshot] = tool_progress.snapshots(projection)
  let expected = case disabled {
    True -> None
    False -> expected_code(decoded_code(arguments))
  }
  assert snapshot.code == expected
}

// Interleaved calls in one attempt, against a model of the projection.

type Op {
  /// The next fragment of call `index`'s document.
  Fragment(index: Int)
  /// Execution of call `index` began.
  Run(index: Int)
  /// Call `index` produced its result.
  Finish(index: Int)
  /// The provider retried: a new attempt begins.
  Retry
}

type ModelCall {
  ModelCall(sent: Int, phase: tool_progress.Phase, tool_call_id: String)
}

type Model {
  Model(
    attempt: Int,
    enabled: Bool,
    calls: Dict(Int, ModelCall),
    /// Each tracked call's expected snapshot, kept beside `calls` so each
    /// step decodes only the call it changed.
    expected: Dict(Int, Snapshot),
  )
}

fn track(model: Model, index: Int, call: ModelCall) -> Model {
  // A call is hidden until its tool name arrives.
  let named = call.phase == Running || call.sent > name_at(index)
  Model(
    ..model,
    calls: dict.insert(model.calls, index, call),
    expected: case named {
      True ->
        dict.insert(
          model.expected,
          index,
          expected_snapshot(index, call, model.attempt),
        )
      False -> model.expected
    },
  )
}

/// The fragment that carries call `index`'s tool name.
fn name_at(index: Int) -> Int {
  index % 3
}

/// Call `index`'s provider identity; every fifth is past the 200-byte bound,
/// so progress must omit it rather than truncate it.
fn native_id(index: Int) -> String {
  case index % 5 {
    4 -> string.repeat("😀", 51)
    _ -> "call-" <> int.to_string(index)
  }
}

fn op(calls: Int) -> Generator(Op) {
  let index = qcheck.bounded_int(0, calls - 1)
  qcheck.from_weighted_generators(#(30, qcheck.map(index, Fragment)), [
    #(4, qcheck.map(index, Run)),
    #(2, qcheck.map(index, Finish)),
    #(1, qcheck.return(Retry)),
  ])
}

/// Each call's argument document, cut into fragments.
fn call_parts(index: Int) -> List(String) {
  // JSON source; no cut falls inside an escape, so every prefix closed by
  // `code_closer` parses.
  let code = "# call " <> int.to_string(index) <> "\\nprint(\\\"é😀\\\")\\nx"
  fragments("{\"code\":\"" <> code <> "\"}", [3, 9, 14, 21, 28])
}

fn expected_snapshot(index: Int, call: ModelCall, attempt: Int) -> Snapshot {
  let all = call_parts(index)
  // A call that is running without having streamed `code` has no preview.
  let complete =
    string.concat(list.take(all, call.sent)) <> code_closer(all, call.sent)
  let code = case call.sent >= 2 {
    True -> decoded_code(complete)
    False -> None
  }
  Snapshot(
    call_id: tool_progress.progress_id(
      generation: "g",
      run_id: "r",
      step: 1,
      attempt:,
      output_index: index,
    ),
    tool_call_id: case
      call.phase,
      string.code_unit_size(call.tool_call_id) <= 200
    {
      Running, True -> Some(call.tool_call_id)
      _, _ -> None
    },
    name: "python",
    phase: call.phase,
    title: expected_title(code),
    code: expected_code(code),
  )
}

/// Close a prefix of a call's document so the JSON parser reads the code
/// streamed so far. The cut points in `call_parts` fall outside escapes.
fn code_closer(all: List(String), sent: Int) -> String {
  case sent >= list.length(all) {
    True -> ""
    False -> "\"}"
  }
}

fn apply(
  state: #(Projection, Model),
  op: Op,
) -> #(#(Projection, Model), Option(Snapshot)) {
  let #(projection, model) = state
  case op {
    Retry -> {
      let attempt = model.attempt + 1
      #(
        #(
          tool_progress.reset_attempt(attempt),
          Model(attempt, True, dict.new(), dict.new()),
        ),
        None,
      )
    }
    Fragment(index) -> {
      let call =
        dict.get(model.calls, index)
        |> result_or(ModelCall(0, Generating, ""))
      let parts = call_parts(index)
      case call.phase, call.sent < list.length(parts) {
        Generating, True -> {
          let assert Ok(part) = list.drop(parts, call.sent) |> list.first
          let name = case call.sent == name_at(index) {
            True -> "python"
            False -> ""
          }
          let update = feed(projection, model.attempt, index, name, part)
          let known = dict.has_key(model.calls, index)
          let model = case
            model.enabled,
            known || dict.size(model.calls) < max_calls
          {
            False, _ -> model
            True, True ->
              track(model, index, ModelCall(..call, sent: call.sent + 1))
            // Excess generating calls disable previews for the attempt.
            True, False ->
              Model(
                ..model,
                enabled: False,
                calls: dict.new(),
                expected: dict.new(),
              )
          }
          #(#(update.projection, model), update.snapshot)
        }
        _, _ -> #(state, None)
      }
    }
    Run(index) -> {
      let call =
        dict.get(model.calls, index)
        |> result_or(ModelCall(0, Generating, ""))
      let tool_call_id = native_id(index)
      let update =
        tool_progress.running(
          projection,
          generation: "g",
          run_id: "r",
          step: 1,
          attempt: model.attempt,
          output_index: index,
          tool_call_id:,
          name: "python",
        )
      let call = ModelCall(..call, phase: Running, tool_call_id:)
      let model = case
        dict.has_key(model.calls, index) || dict.size(model.calls) < max_calls
      {
        True -> track(model, index, call)
        // A call that starts running past the limit disables previews for
        // the attempt and is still tracked.
        False ->
          track(
            Model(
              ..model,
              enabled: False,
              calls: dict.new(),
              expected: dict.new(),
            ),
            index,
            call,
          )
      }
      #(#(update.projection, model), update.snapshot)
    }
    Finish(index) -> {
      let id =
        tool_progress.progress_id(
          generation: "g",
          run_id: "r",
          step: 1,
          attempt: model.attempt,
          output_index: index,
        )
      #(
        #(
          tool_progress.finish_call(projection, id),
          Model(
            ..model,
            calls: dict.delete(model.calls, index),
            expected: dict.delete(model.expected, index),
          ),
        ),
        None,
      )
    }
  }
}

fn result_or(result: Result(a, e), default: a) -> a {
  case result {
    Ok(value) -> value
    Error(_) -> default
  }
}

fn model_snapshots(model: Model) -> List(Snapshot) {
  model.expected
  |> dict.to_list
  |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
  |> list.map(fn(entry) { entry.1 })
}

pub fn interleaved_calls_keep_their_identity_and_previews_test() -> Nil {
  // Up to 40 call indexes and rare retries, so many histories pass the
  // 32-call limit.
  let generator =
    qcheck.bind(qcheck.bounded_int(1, 40), fn(calls) {
      qcheck.generic_list(op(calls), qcheck.bounded_int(0, 200))
    })
  use ops <- albedo_property.run(300, generator)
  let start = #(tool_progress.new(), Model(0, True, dict.new(), dict.new()))
  let _ =
    list.fold(ops, start, fn(state, op) {
      let #(state, snapshot) = apply(state, op)
      let #(projection, model) = state
      assert tool_progress.enabled(projection) == model.enabled
      assert tool_progress.snapshots(projection) == model_snapshots(model)
      // The first appearance and the start of execution publish at once.
      case op, snapshot {
        Run(index), Some(published) -> {
          let assert Ok(call) = dict.get(model.calls, index)
          assert published == expected_snapshot(index, call, model.attempt)
        }
        Run(_), None -> panic as "running published nothing"
        _, _ -> Nil
      }
      state
    })
  Nil
}

/// With 32 calls already generating, a further call that starts running was
/// published but not tracked, so a client attaching later never saw it while
/// live subscribers kept its row.
pub fn a_running_call_past_the_limit_stays_tracked_test() -> Nil {
  let projection =
    list.fold(list.repeat(Nil, 32), #(tool_progress.new(), 0), fn(acc, _) {
      let #(projection, index) = acc
      let update =
        tool_progress.update(
          projection,
          generation: "g",
          run_id: "r",
          step: 1,
          attempt: 1,
          output_index: index,
          incoming_name: "python",
          fragment: "{\"code\":\"print(" <> int.to_string(index) <> ")",
        )
      #(update.projection, index + 1)
    }).0
  let update =
    tool_progress.running(
      projection,
      generation: "g",
      run_id: "r",
      step: 1,
      attempt: 1,
      output_index: 32,
      tool_call_id: "call-32",
      name: "python",
    )
  let assert Some(published) = update.snapshot
  assert tool_progress.snapshots(update.projection) == [published]
  // The 32 generating previews it displaced are cleared, as on overflow.
  assert update.invalidates_progress
  assert !tool_progress.enabled(update.projection)
}

// A signed `\u` escape (`\u+041`) is not four hex digits, so it must stop
// the preview instead of showing a character the arguments will not contain.
fn escape_preview(fragment: String) -> Option(#(Int, String)) {
  let update =
    tool_progress.update(
      tool_progress.new(),
      generation: "g",
      run_id: "r",
      step: 0,
      attempt: 0,
      output_index: 0,
      incoming_name: cell_tool.name,
      fragment:,
    )
  let assert Some(snapshot) = update.snapshot
  snapshot.code
}

pub fn signed_unicode_escape_stops_the_preview_test() -> Nil {
  assert escape_preview("{\"code\":\"\\u0041") == Some(#(0, "A"))
  assert escape_preview("{\"code\":\"\\u+041") == None
}
