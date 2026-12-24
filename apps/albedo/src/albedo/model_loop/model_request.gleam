//// Request building, prompt rendering, entry matching, sizing, and outcome
//// formatting helpers for `albedo/model_loop/loop`.

import albedo/context/provider_request.{type Prompt, Prompt}
import albedo/kernel/result_view as python_view
import albedo/kernel/tool as cell_tool
import albedo/model_loop/repetition
import albedo/runtime
import albedo/session/turn
import albedo/storage/requests
import albedo_bytes/scalars
import albedo_model as types
import albedo_model/refusal
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import albedo_sdk/message_content
import albedo_sdk/note
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// What the model is told when its turn ended with only reasoning, or
/// nothing at all: gemini-cli nudges the same way.
pub const speechless_nudge =
  "[albedo: your previous response ended with no reply and no tool call, so the user saw nothing. Give your answer now, or call a tool.]"

pub const speechless_retry = "model ended its turn without a reply"

/// Opens a summarizer request whose history starts partway through a turn.
const summary_open =
  "The history to summarize begins here, partway through a conversation."

const summary_close =
  "<newly-evicted-history>\nEverything above, after any previous summary, is newly evicted history. Write the summary of it now as your instructions describe. Do not call tools.\n</newly-evicted-history>"

/// Why a turn ended without finishing, with what it said first. A turn
/// names no output limit of its own, so a `LengthLimit` says which one
/// `ceiling` gave `request` and where it came from.
pub fn stopped_message(
  finish: types.Finish,
  output: List(types.ReplayItem),
  ceiling: extension.OutputCeiling,
  request: types.Request,
  endpoint: String,
) -> String {
  let failure = case finish {
    types.ContentFiltered(category, explanation) ->
      refusal.filtered(category, explanation)
    types.OtherFinish(reason) -> "model stopped: " <> reason
    types.LengthLimit | types.Complete | types.ToolCalls -> "model stopped"
  }
  let failure = case finish, ceiling {
    types.LengthLimit, extension.ModelCeiling(tokens, window, source) ->
      failure
      <> limit_sent(
        tokens,
        window,
        request,
        endpoint,
        "the model's ceiling is " <> int.to_string(tokens) <> " from " <> source,
      )
    types.LengthLimit, extension.FallbackCeiling(window) ->
      failure
      <> limit_sent(
        extension.output_fallback,
        window,
        request,
        endpoint,
        "no output limit in the model list; albedo's fallback of "
          <> int.to_string(extension.output_fallback),
      )
    types.LengthLimit, extension.NoCeiling ->
      failure <> " at the provider's own output limit; albedo sent none"
    types.LengthLimit, extension.ProviderCeiling ->
      failure
      <> " at the provider's own output limit; albedo sends this provider none"
    _, _ -> failure
  }
  let response =
    output
    |> list.map(message_content.output_text)
    |> list.filter(fn(text) { text != "" })
    |> string.join("\n\n")
  case response {
    "" -> failure
    response -> failure <> "\n\n" <> response
  }
}

/// The limit a `LengthLimit` stopped at: `tokens` clamped to the window, then
/// `origin`, where `tokens` came from.
fn limit_sent(
  tokens: Int,
  window: Option(Int),
  request: types.Request,
  endpoint: String,
  origin: String,
) -> String {
  case extension.output_limit(tokens, window, request, endpoint) {
    extension.OutputLimit(sent, False) ->
      " at the "
      <> int.to_string(sent)
      <> "-token output limit albedo sent; "
      <> origin
    extension.OutputLimit(sent, True) ->
      " at the "
      <> int.to_string(sent)
      <> "-token output limit albedo sent, clamped to fit the window: the prompt leaves no more of its "
      <> int.to_string(option.unwrap(window, 0))
      <> " tokens; "
      <> origin
  }
}

pub fn describe(
  upstream: extension.Upstream,
  model: String,
  error: types.Error,
) -> String {
  case error {
    types.Timeout(phase, waited_ms) -> timeout_message(model, phase, waited_ms)
    _ ->
      upstream.explain(error)
      |> option.lazy_unwrap(fn() { refusal.describe(error) })
  }
}

/// A call that timed out on every attempt it was allowed.
fn timeout_message(
  model: String,
  phase: types.TimeoutPhase,
  waited_ms: Int,
) -> String {
  let seconds = int.to_string(waited_ms / 1000) <> " s"
  case phase {
    types.AwaitingFirstEvent ->
      model
      <> " produced no output for "
      <> seconds
      <> " after the provider accepted the request; it may be thinking past the timeout. Try a lower effort, or retry"
    types.Streaming ->
      model
      <> " stopped streaming for "
      <> seconds
      <> "; try a lower effort, or retry"
    types.Connecting | types.AwaitingHeaders ->
      "the provider request timed out "
      <> types.phase_name(phase)
      <> " ("
      <> seconds
      <> ") on every attempt"
  }
}

pub fn retryable(error: types.Error) -> Bool {
  case error {
    types.ConnectionError(_)
    | types.Timeout(..)
    | types.UnexpectedEnd
    | types.Looped
    | types.Refused(types.Unavailable, ..) -> True
    _ -> False
  }
}

pub fn accepted_timeout(error: types.Error) -> Bool {
  case error {
    types.Timeout(phase, _) -> types.accepted(phase)
    _ -> False
  }
}

/// Retry notices can become history notes. Never include provider payloads.
pub fn retry_reason(error: types.Error) -> String {
  case error {
    types.Timeout(phase, _) ->
      case types.accepted(phase) {
        True -> "provider went silent after accepting the request"
        False -> "provider request timed out " <> types.phase_name(phase)
      }
    types.ConnectionError(_) -> "provider connection error"
    types.Refused(types.Unavailable, Some(code), _) ->
      "provider unavailable: " <> int.to_string(code)
    types.Refused(types.Unavailable, None, _) -> "provider unavailable"
    types.UnexpectedEnd -> "unexpected end of provider stream"
    types.Looped -> "the model kept writing the same text"
    _ -> "transient provider request failure"
  }
}

/// What the model reads after the part of its reply that `error` cut off.
pub fn cut_off(error: types.Error) -> String {
  case error {
    types.Looped ->
      "Your response was cut off here because it kept writing the same text over and over. Do not continue that text: go on with what you meant to do next."
    _ ->
      "Your response was cut off here ("
      <> retry_reason(error)
      <> "). Continue from where it stopped."
  }
}

pub fn speechless_message(model: String) -> String {
  model
  <> " ended its turn without a reply or a tool call, even when asked again; send a message to continue"
}

/// Whether a completed turn said nothing the user can read and called no
/// tool: Gemini routes sometimes stop after thinking alone.
pub fn speechless(turn: types.Turn) -> Bool {
  turn.tool_calls == []
  && turn.finish == types.Complete
  && list.all(turn.output, fn(item) {
    case message_content.visible_assistant_text(types.Replay(item)) {
      Some(text) -> string.trim(text) == ""
      None -> True
    }
  })
}

/// What a reply shows a reader: its visible text, without reasoning.
pub fn visible_text(turn: types.Turn) -> String {
  turn.output
  |> list.filter_map(fn(item) {
    message_content.visible_assistant_text(types.Replay(item))
    |> option.to_result(Nil)
  })
  |> string.join("")
}

pub fn external_answer(
  is_external: Bool,
  is_quieted: Bool,
  output: List(types.ReplayItem),
) -> Option(String) {
  use <- bool.guard(when: !is_external || is_quieted, return: None)
  let text =
    output
    |> list.map(types.Replay)
    |> list.filter_map(fn(item) {
      case message_content.assistant_phase(item, Some("final")) {
        Some("final") ->
          message_content.visible_assistant_text(item)
          |> option.to_result(Nil)
        _ -> Error(Nil)
      }
    })
    |> string.join("\n\n")
  case string.trim(text) {
    "" -> None
    _ -> Some(text)
  }
}

pub fn forward_stream_event(
  gate: Option(turn.Request),
  event: types.Event,
  on_event: fn(types.Event) -> types.Control,
  progress_event: fn(Int, types.Event) -> types.Control,
  attempt: Int,
) -> types.Control {
  case allow_stream_event(gate, event) {
    False -> types.Stop
    True ->
      case on_event(event) {
        types.Continue -> progress_event(attempt, event)
        types.Stop -> types.Stop
      }
  }
}

pub fn claim_stream_result(
  gate: Option(turn.Request),
  streamed: Result(types.Turn, types.Error),
) -> Result(types.Turn, types.Error) {
  case gate {
    Some(gate) ->
      case turn.claim_request(gate, fn() { has_output(streamed) }) {
        True -> streamed
        False -> Error(types.Cancelled)
      }
    None -> streamed
  }
}

fn allow_stream_event(gate: Option(turn.Request), event: types.Event) -> Bool {
  case gate, event {
    Some(gate), types.TextDelta(_, _, text)
    | Some(gate), types.ThinkingDelta(text)
    -> text == "" || turn.claim_request(gate, fn() { True })
    Some(gate), types.ArgumentsDelta(..) ->
      turn.claim_request(gate, fn() { True })
    _, _ -> True
  }
}

pub fn has_output(outcome: Result(types.Turn, types.Error)) -> Bool {
  case outcome {
    Ok(turn) ->
      turn.tool_calls != []
      || list.any(turn.output, fn(item) {
        message_content.output_text(item) != ""
        || message_content.thinking_text(item) != ""
      })
    Error(_) -> False
  }
}

/// The cell a python call ran, for the repetition watch: its code and the
/// bindings its saved trace says it called.
pub fn ran_cell(
  call: types.ToolCall,
  saved: Option(Dynamic),
) -> Result(repetition.Cell, Nil) {
  case call.name {
    name if name == cell_tool.name -> {
      use code <- result.map(
        json.parse(
          call.arguments,
          decode.field("code", decode.string, decode.success),
        )
        |> result.replace_error(Nil),
      )
      let calls = case saved {
        Some(trace) ->
          decode.run(trace, decode.at(["calls"], decode.list(decode.string)))
          |> result.unwrap([])
        None -> []
      }
      repetition.Cell(code, calls)
    }
    _ -> Error(Nil)
  }
}

/// The note that tells the model, and the user who sees it in the
/// transcript, that the turn's steps keep repeating.
pub fn repeating(
  repeated: Option(repetition.Repeated),
) -> List(#(types.Input, transcript.Kind)) {
  case repeated {
    None -> []
    Some(repeated) -> [
      transcript.note_row("repetition", repetition.note(repeated)),
    ]
  }
}

/// A call that did not run, answered in the JSON shape tools report errors in.
pub fn refused(call: types.ToolCall, message: String) -> types.Input {
  types.ToolOutput(
    call.id,
    json.to_string(json.object([#("error", json.string(message))])),
    [],
  )
}

/// Newest-first `inputs` with each newest-first batch unshifted ahead of it,
/// earliest batch last.
pub fn unshift(inputs: List(a), batches: List(List(a))) -> List(a) {
  list.fold(batches, inputs, fn(accumulated, batch) {
    list.append(list.reverse(batch), accumulated)
  })
}

pub fn display_text(items: List(types.Input)) -> String {
  items
  |> list.map(fn(input) {
    case input {
      types.User(text) -> text
      types.UserImage(text, _) -> text <> "\n[image omitted from this view]"
      types.ToolOutput(id, _, _) -> "[tool output " <> id <> " omitted]"
      input ->
        option.unwrap(
          message_content.visible_assistant_text(input),
          "[assistant tool call omitted]",
        )
    }
  })
  |> string.join("\n\n")
  |> bounded(20_000, "\n[remainder omitted]")
}

/// Truncated views of oversized text: `limit` scalars, then why it ends.
fn bounded(text: String, limit: Int, note: String) -> String {
  use <- bool.guard(when: scalars.length(text) <= limit, return: text)
  scalars.take(text, limit) <> note
}

/// Each of `inputs` as reported usage priced the row it came from, else
/// estimated.
pub fn row_sizes(
  ledger: store.Store,
  session: String,
  route: size.Route,
  rows: List(compaction.Row),
) -> List(size.Size) {
  let source_seq = fn(item: compaction.Row) {
    case row.entry(item).source {
      Some(transcript.SourceRef(origin, seq)) if origin == session -> Ok(seq)
      _ -> Error(Nil)
    }
  }
  let asked = list.filter_map(rows, source_seq)
  let counts =
    list.fold(asked, dict.new(), fn(counts, seq) {
      dict.upsert(counts, seq, fn(count) { option.unwrap(count, 0) + 1 })
    })
  let costs = case asked {
    [] -> dict.new()
    _ -> requests.row_costs(ledger, session, asked) |> result.unwrap(dict.new())
  }
  list.map(rows, fn(item) {
    case source_seq(item) {
      Ok(seq) ->
        case dict.get(counts, seq), dict.get(costs, seq) {
          Ok(1), Ok(tokens) -> size.Measured(tokens, size.ReportedUsage)
          _, _ -> size.estimate(route, [row.input(item)])
        }
      Error(Nil) -> size.estimate(route, [row.input(item)])
    }
  })
}

/// The request a turn would send now, under its own prompt, tools, tool
/// choice and cache marks, with the summary or a hook's question asked for
/// in a note from `origin` at its end.
pub fn replayed_summary(
  model: String,
  effort: Option(types.Effort),
  prepared: runtime.Prepared,
  images: types.ImageLimits,
  prompt: Prompt,
  rendered: python_view.Rendered,
  current: List(transcript.Entry),
  origin: String,
  instructions: String,
) -> types.Request {
  provider_request.request_for(
    model,
    effort,
    prepared,
    images,
    prompt,
    rendered,
    list.append(
      current,
      provider_request.stamped_entries(
        [types.User(note.wrap(origin, instructions))],
        None,
      ),
    ),
  )
}

/// A summarizer request of its own.
pub fn separate_summary(
  model: String,
  prepared: runtime.Prepared,
  images: types.ImageLimits,
  rendered: python_view.Rendered,
  previous: Option(String),
  evicted: List(transcript.Entry),
  instructions: String,
  task: Option(String),
) -> types.Request {
  let opening = case previous {
    Some(previous) ->
      provider_request.stamped_entries(
        [
          types.User(
            "<previous-summary>\n" <> previous <> "\n</previous-summary>",
          ),
        ],
        None,
      )
    None -> []
  }
  let kept_evicted =
    list.filter(evicted, fn(entry) { !compaction.superseded_note(entry.input) })
  let history =
    list.flatten([
      opening,
      kept_evicted,
      case task {
        Some(task) ->
          provider_request.stamped_entries(
            [types.User(note.wrap("compaction", task))],
            None,
          )
        None -> []
      },
      provider_request.stamped_entries([types.User(summary_close)], None),
    ])
  let base =
    provider_request.request_for(
      model,
      Some(types.Medium),
      prepared,
      images,
      Prompt(instructions, 0, []),
      rendered,
      history,
    )
  types.Request(
    ..base,
    input: summary_inputs(base.input),
    options: types.Options(
      ..base.options,
      tool_choice: Some(types.NoTool),
      cache: False,
    ),
  )
}

/// A summarizer request's paired inputs, opening with a user turn. Its rows
/// are a slice of the transcript that can start partway through a turn: on a
/// call, or on a result whose call an earlier slice holds, which pairing
/// drops. Providers refuse a conversation that opens on the model's turn;
/// Gemini wants a function call right after a user turn or a function
/// response.
pub fn summary_inputs(paired: List(types.Input)) -> List(types.Input) {
  case list.first(paired) |> result.map(compaction.is_user) {
    Ok(False) -> [types.User(note.wrap("compaction", summary_open)), ..paired]
    _ -> paired
  }
}
