//// One bounded live tail per session actor, shared by every subscriber.

import albedo_sdk/session_info

import albedo_bytes/scalars

import albedo/records/storage/mail
import albedo/records/turn
import albedo_sdk/compaction
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// What the session is doing, as clients see it.
pub type Phase {
  Idle
  Preparing
  Interrupting
  Compacting
  Generating
  Running
}

pub fn phase_name(phase: Phase) -> String {
  case phase {
    Idle -> "idle"
    Preparing -> "preparing"
    Interrupting -> "interrupting"
    Compacting -> "compacting"
    Generating -> "generating"
    Running -> "running"
  }
}

pub type Status {
  Status(
    phase: Phase,
    run_id: Option(String),
    interrupt_requested: Bool,
    blocking_reason: Option(String),
    compaction: Option(compaction.Progress),
  )
}

/// What a line of the live tail shows.
pub type LineKind {
  AssistantLine
  ThinkingLine
  InputLine
  NoteLine
  ToolLine
  ErrorLine
}

pub fn line_kind_name(kind: LineKind) -> String {
  case kind {
    AssistantLine -> "assistant"
    ThinkingLine -> "thinking"
    InputLine -> "input"
    NoteLine -> "note"
    ToolLine -> "tool"
    ErrorLine -> "error"
  }
}

pub type Line {
  Line(kind: LineKind, text: String)
}

/// Who an input came from, as the live tail names it.
pub type InputSource {
  Chat
  Agent
  System
}

pub fn input_source_name(source: InputSource) -> String {
  case source {
    Chat -> "chat"
    Agent -> "agent"
    System -> "system"
  }
}

pub type Input {
  Input(id: String, source: InputSource, bytes: Int)
}

pub type Answer {
  Answer(id: String, bytes: Int)
}

pub type Projection {
  Projection(
    lines: List(Line),
    output_scalars: Int,
    output_utf8_bytes: Int,
    observed_at: Int,
    latest_input: Option(Input),
    latest_answer: Option(Answer),
    answer_current: Bool,
    streamed_answer: Bool,
    current_request: Option(mail.Request),
    latest_progress: Option(String),
  )
}

pub fn new(now: Int) -> Projection {
  Projection([], 0, 0, now, None, None, False, False, None, None)
}

pub fn status(
  activity: turn.Activity,
  preparing: Bool,
  blocking_reason: Option(String),
) -> Status {
  case turn.running(activity) {
    None ->
      Status(
        case preparing {
          True -> Preparing
          False -> Idle
        },
        None,
        False,
        blocking_reason,
        None,
      )
    Some(run) ->
      Status(
        case run.cancelled, run.compaction, run.work {
          True, _, _ -> Interrupting
          _, Some(_), _ -> Compacting
          _, _, turn.Compaction(..) -> Compacting
          _, _, turn.Background(_) | _, _, turn.Summary(..) -> Generating
          _, _, turn.Turn(Some(stage)) ->
            case stage {
              session_info.Tool -> Running
              _ -> Generating
            }
          _, _, turn.Turn(None) -> Preparing
        },
        Some(run.id),
        run.cancelled,
        blocking_reason,
        run.compaction,
      )
  }
}

pub fn output(
  projection: Projection,
  kind: LineKind,
  text: String,
) -> Projection {
  case text {
    "" -> projection
    _ ->
      Projection(
        ..append(projection, kind, text),
        output_scalars: projection.output_scalars + scalars.length(text),
        output_utf8_bytes: projection.output_utf8_bytes
          + string.code_unit_size(text),
        streamed_answer: projection.streamed_answer || kind == AssistantLine,
      )
  }
}

pub fn input(
  projection: Projection,
  id: String,
  source: InputSource,
  text: String,
) -> Projection {
  case projection.latest_input {
    Some(Input(previous, _, _)) if previous == id -> projection
    _ ->
      Projection(
        ..append(projection, InputLine, text),
        latest_input: Some(Input(id, source, string.code_unit_size(text))),
      )
  }
}

pub fn answer(projection: Projection, id: String, text: String) -> Projection {
  let completed = case projection.streamed_answer {
    True -> projection
    False -> output(projection, AssistantLine, text)
  }
  Projection(
    ..completed,
    latest_answer: Some(Answer(id, string.code_unit_size(text))),
    answer_current: True,
    streamed_answer: False,
  )
}

pub fn append(
  projection: Projection,
  kind: LineKind,
  text: String,
) -> Projection {
  // Keep the current partial line as the final element. A trailing newline
  // leaves an empty partial line, so a later delta cannot join a closed line.
  let parts = string.split(text, "\n")
  let lines = case list.reverse(projection.lines), parts {
    [Line(previous_kind, previous_text), ..rest], [first, ..remaining]
      if previous_kind == kind
      && { kind == AssistantLine || kind == ThinkingLine }
    ->
      list.reverse(rest)
      |> list.append([Line(kind, tail(previous_text <> first))])
      |> append_lines(kind, remaining)
    _, _ -> append_lines(projection.lines, kind, parts)
  }
  Projection(
    ..projection,
    lines: list.drop(lines, int.max(0, list.length(lines) - 12)),
    answer_current: projection.answer_current && kind != InputLine,
  )
}

fn append_lines(
  lines: List(Line),
  kind: LineKind,
  parts: List(String),
) -> List(Line) {
  list.fold(parts, lines, fn(lines, text) {
    let lines = list.append(lines, [Line(kind, tail(text))])
    list.drop(lines, int.max(0, list.length(lines) - 12))
  })
}

fn tail(text: String) -> String {
  scalars.tail(text, 256)
}

/// A new parent request invalidates progress belonging to the preceding work.
pub fn request(
  projection: Projection,
  request: Option(mail.Request),
) -> Projection {
  use <- bool.guard(
    when: request == projection.current_request,
    return: projection,
  )
  Projection(..projection, current_request: request, latest_progress: None)
}
