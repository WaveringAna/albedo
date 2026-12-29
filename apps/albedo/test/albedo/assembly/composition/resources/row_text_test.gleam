//// Provider output reaches the retrieval tools as the text a person reads. The
//// fake provider of the E2E suite never sends the signatures and repeated
//// copies real providers do, so those shapes are rendered here.

import albedo/kernel/execution/result_view as python_view
import albedo/records/history/conversation
import albedo/runtime
import albedo_clock
import albedo_model as types
import albedo_sdk/history
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/tool
import albedo_sdk/transcript
import gleam/json
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import gleeunit/should

fn replay(protocol: types.Protocol, raw: String) -> String {
  let assert Ok(item) = json.parse(raw, types.replay_decoder(protocol))
  tool.row_text(types.Replay(item))
}

pub fn a_signed_turn_shows_its_code_once_and_no_thinking_test() -> Nil {
  let text =
    replay(
      types.ChatCompletions,
      "{\"role\": \"assistant\", \"content\": \"\", \"reasoning_content\": \"check the flag\", \"reasoning_details\": [{\"blocks\": [{\"signature\": \"CAQSjwoKEAgSGAI4AUIIdGhpbmtpbmcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\", \"thinking\": \"check the flag\", \"type\": \"thinking\"}, {\"id\": \"t1\", \"input\": {\"code\": \"print(1)\\nprint(2)\"}, \"name\": \"python\", \"type\": \"tool_use\"}], \"type\": \"claude.blocks\"}], \"tool_calls\": [{\"id\": \"t1\", \"type\": \"function\", \"function\": {\"name\": \"python\", \"arguments\": \"{\\\"code\\\": \\\"print(1)\\\\nprint(2)\\\", \\\"timeout_ms\\\": 900000}\"}}]}",
    )
  text
  |> should.equal(
    "[assistant]\n[call python]\ncode:\nprint(1)\nprint(2)\ntimeout_ms: 900000",
  )
  string.contains(text, "CAQSjwoKEAgS") |> should.be_false
}

pub fn an_item_with_only_opaque_data_says_so_test() -> Nil {
  let text =
    replay(
      types.Responses,
      "{\"type\": \"reasoning\", \"id\": \"rs_1\", \"encrypted_content\": \"ENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOBENCRYPTEDBLOB\", \"summary\": []}",
    )
  string.starts_with(text, "[assistant]\n(provider data only, ")
  |> should.be_true
  string.contains(text, "ENCRYPTEDBLOB") |> should.be_false
}

pub fn arguments_that_are_not_an_object_stay_as_sent_test() -> Nil {
  replay(
    types.Responses,
    "{\"type\": \"function_call\", \"call_id\": \"c1\", \"name\": \"shell\", \"arguments\": \"ls -la\"}",
  )
  |> should.equal("[assistant]\n[call shell]\nls -la")
}

pub fn stamp_leads_user_and_tool_inputs_without_touching_assistant_test() -> Nil {
  // 2026-11-13T17:24:03Z = 1794590643s
  let at = Some(1_794_590_643_000)
  albedo_clock.utc_iso(1_794_590_643_000)
  |> should.equal("2026-11-13T17:24:03Z")
  let assert types.User(text) = transcript.stamp(types.User("hello"), at)
  assert string.starts_with(text, "[2026-11-13T17:24:03Z")
  assert string.ends_with(text, "]\nhello")
  transcript.stamp(types.Assistant("reply"), at)
  |> should.equal(types.Assistant("reply"))
  transcript.stamp(types.User("legacy"), None)
  |> should.equal(types.User("legacy"))
  let assert types.ToolOutput("c1", text, []) =
    transcript.stamp(types.ToolOutput("c1", "ok", []), at)
  assert string.starts_with(text, "[2026-11-13T17:24:03Z")
  assert string.ends_with(text, "]\nok")
  transcript.model_timestamp(transcript.Entry(
    types.User("pre-upgrade"),
    at,
    None,
    None,
    None,
    None,
    False,
  ))
  |> should.equal(None)
  transcript.model_timestamp(transcript.Entry(
    types.User("new-turn"),
    at,
    None,
    None,
    None,
    None,
    True,
  ))
  |> should.equal(at)
}

pub fn python_request_entry_embeds_at_in_json_header_test() -> Nil {
  let stored =
    json.object([
      #("cell_id", json.string("c1")),
      #("status", json.string("ok")),
      #("duration", json.float(0.25)),
      #("output", json.string("hi\n")),
      #("value", json.string("")),
      #("truncated", json.bool(False)),
    ])
    |> json.to_string
  let assert types.ToolOutput("t1", body, []) =
    python_view.request_entry(
      types.ToolOutput("t1", stored, []),
      Some(1_794_590_643_000),
      set.from_list(["t1"]),
    )
  let assert Ok(#(header, output)) = string.split_once(body, "\n")
  output |> should.equal("hi\n")
  string.contains(header, "\"at\":\"2026-11-13T17:24:03Z\"")
  |> should.be_true
}

pub fn a_cell_call_that_could_not_run_keeps_its_error_reply_test() -> Nil {
  let refused = "{\"error\":\"cancelled\"}"
  let assert types.ToolOutput("t1", text, []) =
    python_view.request_entry(
      types.ToolOutput("t1", refused, []),
      Some(1_794_590_643_000),
      set.from_list(["t1"]),
    )
  assert string.starts_with(text, "[2026-11-13T17:24:03Z")
  assert string.ends_with(text, "]\n" <> refused)
}

pub fn a_cell_whose_outcome_was_lost_reaches_the_model_as_saved_test() -> Nil {
  let lost = "{\"cell_id\":\"c1\",\"error\":\"interrupted; outcome unknown\"}"
  python_view.request_entry(
    types.ToolOutput("t1", lost, []),
    Some(1_794_590_643_000),
    set.from_list(["t1"]),
  )
  |> should.equal(types.ToolOutput("t1", lost, []))
}

pub fn source_page_includes_utc_timestamp_in_header_test() -> Nil {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        "s1",
        "title",
        "/tmp",
        "p",
        "m",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "s1",
      [types.User("earlier message")],
      session_info.Idle,
    )
  let assert Ok(snapshot) = history.snapshot(storage.host(ledger), "s1")
  let assert Ok(#(page, _, False)) =
    tool.source_page(storage.host(ledger), snapshot, 1, 1, "row", 0, 8000)
  string.starts_with(page, "[row #1 · ") |> should.be_true
  string.contains(page, "Z]\n[user]\nearlier message") |> should.be_true
  runtime.stop(host)
}
