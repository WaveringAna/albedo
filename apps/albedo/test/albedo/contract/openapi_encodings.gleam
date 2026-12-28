//// OpenAPI encodings, the daemon's side of the contract.
////
//// docs/openapi.yaml is what clients are generated from, and the daemon's
//// encoders must produce what it describes for every variant, not only the
//// ones an end-to-end scenario happens to reach. The property generates
//// session events (`observation/events.encode`) across their variants and
//// their values' edges, sends each batch to `test/contract/openapi_encodings.py`
//// with the component schema it claims, and requires every one to validate.
//// The validation is the Go end-to-end contract's own
//// (`cli/internal/testutil/testwire`), run once per batch in one process.

import albedo/contract/peer.{type Peer}
import albedo/observation/events
import albedo/observation/session_activity
import albedo/records/commands/shell_commands
import albedo/records/history/projection as history_projection
import albedo/records/side_question
import albedo/records/storage/operations
import albedo/runtime/state as runtime_state
import albedo_model as types
import albedo_property
import albedo_wire/unreferenced as stream
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

pub const contract = "openapi_encodings"

/// Text with escapes, control characters and two- to four-byte scalars.
fn text() -> Generator(String) {
  qcheck.string_from(
    qcheck.from_generators(qcheck.codepoint_from_strings("a", [" "]), [
      qcheck.codepoint_from_strings("\"", ["\\", "\n", "\u{0001}"]),
      qcheck.codepoint_from_strings("é", ["€", "𝄞"]),
    ]),
  )
}

fn id() -> Generator(String) {
  qcheck.from_generators(qcheck.return("run-1"), [
    qcheck.return("01a0fcea-2b00-7000-8000-000000000001"),
    qcheck.map(qcheck.bounded_int(0, 999), fn(n) { "m" <> string.inspect(n) }),
  ])
}

fn count() -> Generator(Int) {
  qcheck.from_generators(qcheck.return(0), [
    qcheck.bounded_int(1, 100),
    qcheck.return(9_007_199_254_740_991),
  ])
}

fn option(generator: Generator(a)) -> Generator(Option(a)) {
  qcheck.option_from(generator)
}

fn pick(values: List(a)) -> Generator(a) {
  let assert [first, ..rest] = list.map(values, qcheck.return)
  qcheck.from_generators(first, rest)
}

fn money() -> Generator(Option(Float)) {
  option(pick([0.0, 0.0001, 12.5]))
}

fn event() -> Generator(events.Event) {
  qcheck.from_generators(
    qcheck.map4(
      pick([
        session_activity.Idle,
        session_activity.Preparing,
        session_activity.Interrupting,
        session_activity.Compacting,
        session_activity.Generating,
        session_activity.Running,
      ]),
      option(id()),
      qcheck.bool(),
      option(text()),
      fn(phase, run, interrupt, blocking) {
        events.Status(session_activity.Status(
          phase,
          run,
          interrupt,
          blocking,
          None,
        ))
      },
    ),
    [
      qcheck.map3(id(), id(), text(), events.Text),
      qcheck.map4(id(), id(), text(), option(count()), events.Thinking),
      // A retry counts from its first repeat.
      qcheck.map4(
        id(),
        qcheck.from_generators(qcheck.return(1), [qcheck.bounded_int(2, 100)]),
        text(),
        count(),
        events.Retry,
      ),
      qcheck.map2(pick(["agent", "hook", "kernel"]), text(), events.Note),
      qcheck.map3(money(), money(), money(), fn(charged, counted, listed) {
        events.Usage(None, case charged, counted, listed {
          None, None, None -> None
          _, _, _ -> Some(types.Cost(charged, counted, listed))
        })
      }),
      qcheck.map3(
        count(),
        qcheck.generic_list(id(), qcheck.bounded_int(0, 3)),
        qcheck.bool(),
        events.Committed,
      ),
      qcheck.map4(
        id(),
        pick([
          operations.Completed,
          operations.Interrupted,
          operations.Failed,
          operations.Abandoned,
        ]),
        qcheck.generic_list(id(), qcheck.bounded_int(0, 3)),
        option(
          qcheck.map2(qcheck.return("turn_failed"), text(), fn(a, b) { #(a, b) }),
        ),
        events.TurnCompleted,
      ),
      qcheck.map3(
        option(id()),
        pick([
          events.SessionError,
          events.TurnPersistenceFailed,
          events.TurnFailed,
          events.SalvageFailed,
          events.HistoryPublicationFailed,
          events.ToolPublicationFailed,
        ]),
        text(),
        events.Failure,
      ),
      qcheck.map(
        pick([
          events.stale_session("s"),
          events.stale_context("s"),
          events.stale_configuration("s"),
          events.stale_ui_settings(),
          events.stale_catalog("s"),
          events.stale_extension("/extensions/work/items"),
          events.stale_compaction("s", "c"),
        ]),
        events.Invalidate,
      ),
      qcheck.return(events.ToolProgress(None)),
      qcheck.return(events.Glances([])),
      qcheck.map2(count(), text(), fn(evicted, summary) {
        events.Compacted(None, evicted, summary)
      }),
      message(),
      tool_event(),
      shell_command(),
      side_question_event(),
      input_event(),
      qcheck.map(option(id()), fn(instance_id) {
        events.Kernel(events.KernelFacts(
          instance_id:,
          build: None,
          state: runtime_state.KernelAttached,
          stage: None,
          stale: None,
          live_job_count: Some(0),
          running_jobs: Some([]),
        ))
      }),
    ],
  )
}

fn side_question_event() -> Generator(events.Event) {
  qcheck.map3(text(), qcheck.bool(), count(), fn(answer, dismissed, asked_at) {
    events.SideQuestion(side_question.Exchange(
      id: "01a0fcea-2b00-7000-8000-000000000001",
      question: "why?",
      asked_at:,
      dismissed:,
      progress: side_question.Answered(answer, 1, side_question.NotContinued),
    ))
  })
}

fn input_event() -> Generator(events.Event) {
  qcheck.map3(
    id(),
    qcheck.bool(),
    option(text()),
    fn(target, accepted, blocked) {
      let #(status, http_status, delivery, blocking_reason, rejection) = case
        accepted
      {
        True -> #(
          operations.Accepted,
          202,
          Some(operations.Awaiting),
          blocked,
          None,
        )
        False -> #(
          operations.Rejected,
          409,
          None,
          None,
          Some(operations.Rejection(409, "session_busy", "busy")),
        )
      }
      let receipt =
        operations.Receipt(
          operation: operations.Request(
            id: "01a0fcea-2b00-7000-8000-000000000001",
            fingerprint: "",
            kind: operations.Message,
            target:,
            client_id: None,
          ),
          status:,
          http_status:,
          response: "",
          created_at: 0,
          delivery:,
          blocking_reason:,
          committed_seq: None,
          rejection:,
        )
      events.Input(operations.InputOutcome(receipt, 1, None), None)
    },
  )
}

fn message() -> Generator(events.Event) {
  qcheck.map4(
    id(),
    qcheck.bounded_int(1, 1000),
    pick([
      "user",
      "assistant",
      "thinking",
      "tool",
      "note",
      "compaction",
      "continuation",
      "image_fit",
      "shell_command",
    ]),
    qcheck.generic_list(id(), qcheck.bounded_int(0, 3)),
    fn(entry_id, position, kind, replaces) {
      events.Message(
        history_projection.Entry(
          id: entry_id,
          position:,
          kind:,
          turn_id: None,
          input_id: None,
          timestamp: None,
          parts: [],
          checkpoint: None,
          tool: None,
          progress_call_id: None,
          tool_title: None,
          tool_status: history_projection.ToolCompleted,
          tool_started_at: None,
          thinking_ms: None,
          turn_type: "user",
          letter: None,
          phase: None,
          files: [],
        ),
        replaces,
      )
    },
  )
}

fn tool_event() -> Generator(events.Event) {
  qcheck.map4(
    id(),
    id(),
    qcheck.bounded_int(1, 1000),
    qcheck.bool(),
    fn(call_id, progress_id, position, failed) {
      events.Tool(
        types.ToolCall(call_id, "python", "{}"),
        "ok",
        progress_id,
        position,
        failed,
      )
    },
  )
}

/// A command whose stored preview can pass the 4 KiB the envelope carries,
/// with multi-byte characters across that edge.
fn shell_command() -> Generator(events.Event) {
  let output =
    qcheck.map2(text(), pick([0, 1, 1500, 3000]), fn(text, times) {
      string.repeat(text <> "é€", times)
    })
  qcheck.map4(
    output,
    pick([
      shell_commands.Running,
      shell_commands.Completed,
      shell_commands.Cancelled,
      shell_commands.Failed,
      shell_commands.Interrupted,
    ]),
    pick([
      shell_commands.Pending,
      shell_commands.Delivered,
      shell_commands.Detached,
      shell_commands.Unknown,
    ]),
    option(count()),
    fn(output, status, delivery, exit_code) {
      events.ShellCommand(shell_commands.Command(
        id: "01a0fcea-2b00-7000-8000-000000000001",
        command: "ls",
        status:,
        exit_code:,
        output:,
        output_bytes: bit_array.byte_size(<<output:utf8>>),
        truncated: False,
        error: None,
        history_seq: None,
        delivery:,
        model_text_bytes: 0,
      ))
    },
  )
}

pub fn session_events_match_their_schema(peer: Peer) -> Nil {
  use batch <- albedo_property.run(
    40,
    qcheck.generic_list(
      qcheck.tuple2(event(), qcheck.bounded_int(1, 1_000_000)),
      qcheck.bounded_int(1, 30),
    ),
  )
  let encoded =
    list.map(batch, fn(item) {
      let #(event, sequence) = item
      let value = events.encode(sequence, event)
      let text = json.to_string(value)
      let assert Ok(decoded) = json.parse(text, stream.session_event_decoder())
      assert json.to_string(stream.encode_session_event(decoded)) == text
      value
    })
  let results =
    peer.call(
      peer,
      contract,
      "validate",
      list.map(encoded, fn(value) {
        json.object([
          #("schema", json.string("SessionEvent")),
          #("value", value),
        ])
      }),
    )
  list.zip(encoded, results)
  |> list.each(fn(pair) {
    let #(value, result) = pair
    let assert Ok(error) = decode.run(result, decode.string)
    assert error == ""
      as { json.to_string(value) <> " does not match SessionEvent: " <> error }
  })
}
