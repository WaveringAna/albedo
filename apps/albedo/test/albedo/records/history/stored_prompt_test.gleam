//// A saved prompt reads back as it was written, whichever columns hold it.
////
//// Defects: a value lost or changed by compression, a damaged frame read as
//// content, an unchanged prompt written again or a changed one missed, an
//// image a pinned context names hidden from cleanup and moves, and a prompt
//// an older daemon exported without the frame columns lost in a move.

import albedo/records/history/prompt_pins
import albedo/records/storage/stored_prompt.{StoredPrompt}
import albedo/records/transfer/transfer_pair as pair
import albedo/support/store_fixture
import albedo_property
import albedo_sdk/context_block.{ContextBlock}
import albedo_sdk/store
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck
import sqlight

const session = "s"

/// A value under and over the size that is compressed, with or without an
/// image hash in it.
fn value() -> qcheck.Generator(String) {
  use text, copies, named <- qcheck.map3(
    qcheck.generic_string(
      qcheck.codepoint_from_strings("a", ["f", "0", "é", "猫", "\"", "\n"]),
      qcheck.bounded_int(0, 30),
    ),
    qcheck.bounded_int(0, 80),
    qcheck.bool(),
  )
  string.repeat(text, copies)
  <> case named {
    True -> " " <> hash
    False -> ""
  }
}

const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

pub fn a_stored_prompt_reads_back_and_keeps_image_names_in_sight_test() -> Nil {
  use #(instructions, context) <- albedo_property.run(
    300,
    qcheck.tuple2(value(), value()),
  )
  let context = bit_array.from_string(context)
  list.each([stored_prompt.Known, stored_prompt.Pinned], fn(kind) {
    let stored = stored_prompt.pack(kind, instructions, context)
    assert stored_prompt.unpack(stored) == Ok(#(instructions, context))
    // Only one column of each pair holds a value.
    assert stored.instructions == "" || stored.instructions_packed == None
    assert stored.context == <<>> || stored.context_packed == None
  })
  let assert Ok(text) = bit_array.to_string(context)
  let pinned = stored_prompt.pack(stored_prompt.Pinned, "", context)
  assert !string.contains(text, hash) || pinned.context == context
}

pub fn a_damaged_or_doubled_value_is_an_error_test() -> Nil {
  let long = string.repeat("instructions ", 200)
  let context = bit_array.from_string(long)
  let stored = stored_prompt.pack(stored_prompt.Known, long, context)
  let assert StoredPrompt(
    instructions: "",
    instructions_packed: Some(_),
    context: <<>>,
    context_packed: Some(frame),
  ) = stored
  let assert Ok(cut) = bit_array.slice(frame, 0, bit_array.byte_size(frame) - 1)
  list.each(
    [
      StoredPrompt(..stored, context_packed: Some(cut)),
      StoredPrompt(..stored, instructions_packed: Some(cut)),
      StoredPrompt(..stored, context:),
      StoredPrompt(..stored, instructions: long),
    ],
    fn(damaged) {
      let assert Error(_) = stored_prompt.unpack(damaged)
      Nil
    },
  )
}

fn prompt(word: String) -> prompt_pins.PinnedPrompt {
  prompt_pins.PinnedPrompt(string.repeat(word <> " base ", 200), [
    ContextBlock("skills", string.repeat(word <> " skill ", 200)),
  ])
}

/// The table counts its writes, so a write that changes nothing would show.
pub fn only_a_changed_known_prompt_is_written_test() -> Nil {
  let daemon = pair.start()
  pair.session(daemon, session, "/w", [])
  let ledger = daemon.ledger
  let save = fn(prompt, tools) {
    let assert Ok(Nil) =
      prompt_pins.remember_prompt(ledger, session, prompt, tools)
    assert prompt_pins.known_prompt(ledger, session)
      == Ok(Some(#(prompt, tools)))
  }
  save(prompt("one"), "tools")
  let assert Ok(_) =
    store_fixture.write(ledger, "CREATE TABLE writes(kind TEXT)", [])
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER count_writes AFTER UPDATE ON session_prompts BEGIN INSERT INTO writes VALUES(NEW.kind); END",
      [],
    )
  let writes = fn() {
    let assert Ok([count]) =
      store_fixture.read(
        ledger,
        "SELECT count(*) FROM writes",
        [],
        decode.field(0, decode.int, decode.success),
      )
    count
  }
  save(prompt("one"), "tools")
  assert writes() == 0
  save(prompt("two"), "tools")
  // The same instructions with other blocks, and the same prompt with other
  // tools, are changes too.
  let moved = prompt_pins.PinnedPrompt(..prompt("two"), context: [])
  save(moved, "tools")
  save(moved, "other tools")
  assert writes() == 3
  pair.stop(daemon)
}

/// A move from this build carries the frames, and one from a build without
/// the columns carries plain values. Both arrive as the same prompts, with
/// the image the pinned context names.
pub fn prompts_and_the_images_they_name_move_with_their_session_test() -> Nil {
  let known = prompt("known")
  let pinned =
    prompt_pins.PinnedPrompt(..prompt("pinned"), context: [
      ContextBlock("memory", string.repeat("a picture, ", 200) <> hash),
    ])
  let check = fn(prepare) {
    let source = pair.start()
    let target = pair.start()
    pair.session(source, session, "/w", [])
    let assert Ok(_) =
      store_fixture.write(
        source.ledger,
        "INSERT INTO images(hash,data) VALUES(?,x'00')",
        [sqlight.text(hash)],
      )
    prepare(source)
    let _ = pair.activated(source, target, session)
    assert prompt_pins.known_prompt(target.ledger, session)
      == Ok(Some(#(known, "tools")))
    assert prompt_pins.prompt_pin(target.ledger, session)
      == Ok(Some(#(pinned, 3)))
    let assert Ok([_]) =
      store_fixture.read(
        target.ledger,
        "SELECT hash FROM images WHERE hash=?",
        [sqlight.text(hash)],
        decode.field(0, decode.string, decode.success),
      )
    pair.stop(source)
    pair.stop(target)
  }
  check(fn(source: pair.Daemon) {
    let assert Ok(Nil) =
      store.query(source.ledger, fn(db) {
        let assert Ok(Nil) =
          prompt_pins.remember_prompt_in(db, session, known, "tools")
        prompt_pins.pin_prompt_in(db, session, pinned, 3)
      })
    Nil
  })
  check(fn(source: pair.Daemon) {
    list.each(["instructions_packed", "context_packed"], fn(column) {
      let assert Ok(_) =
        store_fixture.write(
          source.ledger,
          "ALTER TABLE session_prompts DROP COLUMN " <> column,
          [],
        )
    })
    let insert = fn(kind, prompt: prompt_pins.PinnedPrompt, tools, head) {
      let assert Ok(_) =
        store_fixture.write(
          source.ledger,
          "INSERT INTO session_prompts(session,kind,instructions,context,tools,head) VALUES(?,?,?,?,?,?)",
          [
            sqlight.text(session),
            sqlight.text(kind),
            sqlight.text(prompt.instructions),
            sqlight.blob(context_block.pack(prompt.context)),
            sqlight.nullable(sqlight.text, tools),
            sqlight.nullable(sqlight.int, head),
          ],
        )
      Nil
    }
    insert("known", known, Some("tools"), None)
    insert("pinned", pinned, None, Some(3))
  })
}
