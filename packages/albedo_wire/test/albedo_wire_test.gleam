//// Check the Albedo fields whose representation affects updates, prompt
//// limits, stored sessions and the inputs a client sees during a turn.

import albedo_property
import albedo_wire.{Clear, Keep, Set}
import albedo_wire/common
import albedo_wire/sessions
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit
import qcheck.{type Generator}

pub fn main() -> Nil {
  gleeunit.main()
}

fn unicode() -> Generator(String) {
  qcheck.generic_string(
    qcheck.codepoint_from_strings("a", ["é", "€", "𝄞"]),
    qcheck.bounded_int(1, 12),
  )
}

// These three requests leave a session in place, move it to the end, or
// move it before a particular session. A round trip alone could swap two.
pub fn pin_placement_distinguishes_missing_null_and_id_test() -> Nil {
  use target <- albedo_property.run(40, unicode())
  let decoder = sessions.preference_patch_decoder()
  list.each(
    [
      #([], Keep),
      #([#("pin_before", json.null())], Clear),
      #([#("pin_before", json.string(target))], Set(target)),
    ],
    fn(pair) {
      let #(fields, placement) = pair
      let body = json.to_string(json.object(fields))
      let patch = sessions.PreferencePatch(None, None, placement)
      assert json.parse(body, decoder) == Ok(patch)
      let assert Ok(encoded) = sessions.checked_encode_preference_patch(patch)
      assert json.to_string(encoded) == body
      let extra = json.object([#(target, json.bool(True)), ..fields])
      assert result.is_error(json.parse(json.to_string(extra), decoder))
    },
  )
}

pub fn prompt_source_limits_count_utf8_bytes_and_entries_test() -> Nil {
  use #(suffix, pad, count) <- albedo_property.run(
    80,
    qcheck.tuple3(
      unicode(),
      qcheck.bounded_int(92, 128),
      qcheck.bounded_int(30, 34),
    ),
  )
  let name = string.repeat("x", pad) <> suffix
  let source =
    common.PromptSource(name, "/prompt", None, Some(None), Some(Some(1)))
  let sources = list.repeat(source, count)
  let prompt = common.PromptSet(None, None, Some(sources))
  let text = json.to_string(common.encode_prompt_set(prompt))
  let decoded = json.parse(text, common.prompt_set_decoder())
  let fits = bit_array.byte_size(<<name:utf8>>) <= 128 && count <= 32
  assert { decoded == Ok(prompt) } == fits
  assert result.is_ok(decoded) == fits
}

pub fn pending_acp_prompts_require_pending_delivery_test() -> Nil {
  use #(display, order) <- albedo_property.run(
    60,
    qcheck.tuple2(unicode(), qcheck.bounded_int(-1, 4)),
  )
  let input =
    sessions.PendingInput(
      id: int.to_string(order),
      kind: sessions.PendingInputKindAcpPrompt,
      preview: sessions.Preview(display, 0, False),
      accepted_at: "2026-10-09T04:02:55Z",
      acceptance_order: order,
      blocking_reason: None,
    )
  let checked = sessions.checked_encode_pending_input(input)
  assert result.is_ok(checked) == { order >= 0 }
  case checked {
    Error(_) -> Nil
    Ok(encoded) -> {
      let text = json.to_string(encoded)
      let decoder = sessions.pending_input_decoder()
      assert json.parse(text, decoder) == Ok(input)
      assert json.parse(
          text,
          decode.field("kind", decode.string, decode.success),
        )
        == Ok("acp_prompt")
      let delivered = string.replace(text, "\"pending\"", "\"delivered\"")
      assert result.is_error(json.parse(delivered, decoder))
    }
  }
}

// A creation receipt is historical evidence. Tightening today's request
// must not make a session that already exists unreadable.
pub fn stored_child_intents_remain_readable_after_admission_changes_test() -> Nil {
  use #(suffix, padding) <- albedo_property.run(
    20,
    qcheck.tuple2(unicode(), qcheck.bounded_int(32_760, 32_768)),
  )
  let task = string.repeat("x", padding) <> suffix
  let fields = [
    #("kind", json.string("child")),
    #("parent_id", json.string("parent")),
    #("address", json.string("child")),
    #("initial_input_id", json.string("01912345-6789-7abc-8000-0123456789ab")),
    #("model", json.null()),
    #("effort", json.null()),
  ]
  let legacy = [#("persona", json.string("old-profile"))]
  use #(name, task, extra, allowed) <- list.each([
    #(suffix, task, [], padding + string.length(suffix) <= 32_768),
    #("", suffix, [], False),
    #(suffix, "", [], False),
    #(suffix, suffix, legacy, False),
  ])
  let text =
    json.to_string(
      json.object([
        #("name", json.string(name)),
        #("task", json.string(task)),
        ..list.append(fields, extra)
      ]),
    )
  let assert Ok(intent) = json.parse(text, common.creation_submitted_decoder())
  let saved = json.to_string(common.encode_creation_submitted(intent))
  assert json.parse(saved, decode.dynamic) == json.parse(text, decode.dynamic)
  assert result.is_ok(json.parse(
      text,
      sessions.session_creation_request_decoder(),
    ))
    == allowed
}
