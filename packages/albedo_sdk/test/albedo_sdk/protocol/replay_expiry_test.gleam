//// Old transcript rows lose their encrypted reasoning in place. The defects:
//// a stripped row that no longer decodes, a summary or id lost with the
//// content, a saved compaction that stops matching the history it covers, a
//// row rewritten on every sweep, and any other row changed.

import albedo_json/fields
import albedo_model as types
import albedo_sdk/compaction
import albedo_sdk/message_content
import albedo_sdk/projection
import albedo_sdk/replay_expiry
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn a_reasoning_row_loses_only_its_encrypted_content_test() -> Nil {
  let packed = pack(reasoning())
  // The frame form is what the daemon saves; the blob is long enough for one.
  let stored = transcript_codec.store(packed)
  assert stored.raw_bytes != None
  use payload <- list.each([packed, stored.payload])
  let assert Some(stripped) = replay_expiry.strip(payload)
  assert bit_array.byte_size(stripped) < bit_array.byte_size(packed) / 4
  assert transcript_codec.stored_row(stripped) == Ok(stripped)
  assert transcript_codec.classify(stripped) == Ok("other")
  assert replay_expiry.strip(stripped) == None

  let assert Ok(types.Replay(item) as input) = unpack(stripped)
  assert transcript_codec.pack(input) == stripped
  let value = types.replay_value(item)
  assert fields.absent(value, "encrypted_content")
  assert fields.string(value, "id") == Ok("rs_1")
  assert fields.string(value, "status") == Ok("completed")
  assert message_content.thinking_text(item) == "weighing it"
  assert compaction.coverage([input])
    == compaction.coverage([types.Replay(reasoning())])
}

/// Another profile reads a stripped row as it read the whole one.
pub fn a_stripped_row_moves_to_another_profile_unchanged_test() -> Nil {
  let assert Some(stripped) = replay_expiry.strip(pack(reasoning()))
  let assert Ok(after) = unpack(stripped)
  use protocol <- list.each([types.Responses, types.ChatCompletions])
  let read = fn(input) {
    let entry =
      transcript.Entry(input, None, Some("first"), None, None, None, False)
    let assert Ok(inputs) =
      projection.for_model([entry], "second", protocol, fn(item) { item })
    inputs
  }
  assert read(after) == read(types.Replay(reasoning()))
}

pub fn other_rows_are_left_alone_test() -> Nil {
  let quoted = "{\"encrypted_content\":\"" <> blob() <> "\"}"
  let signed =
    item(
      types.ChatCompletions,
      "{\"role\":\"assistant\",\"content\":\"hi\",\"reasoning_details\":[{\"type\":\"claude.blocks\",\"model\":\"m\",\"blocks\":[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\""
        <> blob()
        <> "\"},{\"type\":\"text\",\"text\":\"hi\"}]}]}",
    )
  let rows = [
    transcript_codec.pack(types.User(quoted)),
    transcript_codec.pack(types.ToolOutput("call_1", quoted, [])),
    pack(signed),
    <<>>,
    <<0>>,
    <<"not a row":utf8>>,
    // A frame cut short.
    <<0xFD2FB528:32-little, 1, 2, 3>>,
  ]
  use row <- list.each(rows)
  assert replay_expiry.strip(row) == None
}

fn blob() -> String {
  "gAAAAAB" <> string.repeat("Zm9v", 500)
}

fn reasoning() -> types.ReplayItem {
  item(
    types.Responses,
    "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"status\":\"completed\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"weighing it\"}],\"encrypted_content\":\""
      <> blob()
      <> "\"}",
  )
}

fn item(protocol: types.Protocol, raw: String) -> types.ReplayItem {
  let assert Ok(item) = json.parse(raw, types.replay_decoder(protocol))
  item
}

fn pack(item: types.ReplayItem) -> BitArray {
  transcript_codec.pack(types.Replay(item))
}

fn unpack(row: BitArray) -> Result(types.Input, Nil) {
  transcript_codec.unpack(row, fn(_) { Error(Nil) })
}
