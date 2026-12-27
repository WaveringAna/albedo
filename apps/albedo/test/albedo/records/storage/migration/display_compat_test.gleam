//// Old stored displays and queued submissions keep their optional metadata
//// when the daemon loads them into current typed records.

import albedo/records/storage/operations
import albedo/records/storage/submission
import gleam/erlang/atom
import gleam/option.{None, Some}
import gleeunit/should

pub fn displays_saved_before_file_metadata_read_without_files_test() -> Nil {
  let tag = atom.create("display")
  let image = operations.ImageMetadata("image/png", 2, 3, 70)
  let expected =
    operations.Display(
      "hi",
      operations.DisplayChat,
      "c",
      None,
      [image],
      None,
      [],
    )
  operations.decode_display(
    encode(#(tag, "hi", "chat", "c", None, Some(image))),
  )
  |> should.equal(expected)
  operations.decode_display(
    encode(#(tag, "hi", "chat", "c", None, [image], Some("hi"))),
  )
  |> should.equal(operations.Display(..expected, title_text: Some("hi")))
}

pub fn submissions_saved_before_file_metadata_read_without_files_test() -> Nil {
  let tag = atom.create("submission")
  let expected =
    submission.Submission(
      "shown",
      "sent",
      "c",
      submission.Chat,
      [],
      None,
      None,
      None,
      [],
      None,
    )
  submission.decode(
    encode(#(tag, "shown", "sent", "c", submission.Chat, [], None, None)),
  )
  |> should.equal(expected)
  submission.decode(
    encode(#(
      tag,
      "shown",
      "sent",
      "c",
      submission.Chat,
      [],
      None,
      None,
      Some("shown"),
    )),
  )
  |> should.equal(submission.Submission(..expected, title_text: Some("shown")))
}

@external(erlang, "erlang", "term_to_binary")
fn encode(value: a) -> BitArray
