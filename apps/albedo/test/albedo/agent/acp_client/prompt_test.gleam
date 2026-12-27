//// What a turn's rows become for an agent: prompt blocks, and the earlier
//// conversation as text. A dropped row here is context the agent never
//// sees; a picture sent to an agent that takes none fails its prompt.

import albedo/agent/acp_client/prompt
import albedo/agent/acp_client/wire
import albedo_model as types
import albedo_sdk/compaction/row
import albedo_sdk/transcript
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn picture() -> types.Image {
  let assert Ok(image) = types.image("image/png", "AAAA", 1, 1, 3)
  image
}

fn call(id: String, name: String, arguments: String) -> types.Input {
  let assert Ok(item) =
    types.replay_from_json(
      types.Responses,
      json.object([
        #("type", json.string("function_call")),
        #("call_id", json.string(id)),
        #("name", json.string(name)),
        #("arguments", json.string(arguments)),
      ]),
    )
  types.Replay(item)
}

pub fn a_turn_opens_with_what_was_said_and_shown_test() -> Nil {
  let inputs = [
    types.User("first"),
    types.UserImage("look", [picture()]),
    types.UserImage("", [picture()]),
    // Rows only a model's own request carries are not a prompt.
    types.Assistant("mine"),
    types.ToolOutput("c", "out", []),
  ]
  assert prompt.blocks(inputs, prompt.Takes(True, False, False))
    == [
      wire.Text("first"),
      wire.Text("look"),
      wire.Image("image/png", "AAAA"),
      wire.Image("image/png", "AAAA"),
    ]
  // An agent that takes no pictures is told one was there.
  let assert [wire.Text("first"), wire.Text("look"), wire.Text(named), _] =
    prompt.blocks(inputs, prompt.Takes(False, False, False))
  assert string.contains(named, "image/png")
}

fn clip(mime_type: String) -> types.Image {
  let assert Ok(image) = types.image(mime_type, "AAAA", 0, 0, 3)
  image
}

// A picture the session stored is read when its block is built. Its payload
// is otherwise a part only an HTTP request body can write, which an agent's
// line cannot hold. One that cannot be read is named instead.
pub fn a_stored_picture_is_read_into_its_block_test() -> Nil {
  let stored = fn(read) {
    let assert Ok(image) =
      types.stored_image("image/png", "hash", 4, read, 1, 1, 3)
    image
  }
  let takes = prompt.Takes(True, False, False)
  let kept = [types.UserImage("see", [stored(fn() { Ok("QUJD") })])]
  assert prompt.blocks(kept, takes)
    == [wire.Text("see"), wire.Image("image/png", "QUJD")]
  let line = json.to_string(wire.prompt("c", prompt.history(kept, takes)))
  assert string.contains(line, "\"data\":\"QUJD\"")
  let lost = [types.UserImage("see", [stored(fn() { Error(Nil) })])]
  let assert [wire.Text("see"), wire.Text(named)] = prompt.blocks(lost, takes)
  assert string.contains(named, "image/png")
  let assert [wire.Text(told)] = prompt.history(lost, takes)
  assert string.contains(told, "(1 attachments not shown)")
}

pub fn audio_and_video_go_as_blocks_the_agent_takes_test() -> Nil {
  let inputs = [
    types.UserImage("listen", [clip("audio/wav"), clip("video/mp4")]),
  ]
  // Audio has a block of its own, and video goes as a file's bytes.
  assert prompt.blocks(inputs, prompt.Takes(False, True, True))
    == [
      wire.Text("listen"),
      wire.Audio("audio/wav", "AAAA"),
      wire.Embedded("clip.mp4", "video/mp4", "AAAA"),
    ]
  // An agent that takes neither is told what it was not sent.
  let assert [_, wire.Text(sound), wire.Text(film)] =
    prompt.blocks(inputs, prompt.Takes(True, False, False))
  assert string.contains(sound, "audio/wav")
  assert string.contains(film, "video/mp4")
}

pub fn a_results_clips_become_a_prompt_and_its_pictures_do_not_test() -> Nil {
  let takes = prompt.Takes(True, True, True)
  let both = [picture(), clip("audio/mpeg")]
  // Pictures ride in the result itself, so they make no prompt.
  assert prompt.apart([picture()], True) == #([], [picture()])
  assert prompt.attached([], takes) == []
  let #(ahead, left) = prompt.apart(both, True)
  assert left == [picture()]
  assert prompt.attached(ahead, takes)
    == [
      wire.Text("Tool result media:"),
      wire.Audio("audio/mpeg", "AAAA"),
    ]
  // An agent that shows its model none of a result's pictures, as `omp`,
  // is sent them ahead of it too.
  assert prompt.apart(both, False) == #(both, [])
  let assert [wire.Text(_), wire.Image(..), wire.Audio(..)] =
    prompt.attached(both, takes)
  Nil
}

pub fn a_session_holds_only_the_clip_types_its_agent_takes_test() -> Nil {
  let media = ["audio/wav", "video/mp4"]
  assert prompt.readable(media, prompt.Takes(True, True, True)) == media
  assert prompt.readable(media, prompt.Takes(True, True, False))
    == ["audio/wav"]
  assert prompt.readable(media, prompt.Takes(True, False, False)) == []
}

pub fn the_earlier_conversation_reads_in_order_with_its_calls_test() -> Nil {
  let assert [wire.Text(text)] =
    prompt.history(
      [
        types.User("add them"),
        types.Assistant("on it"),
        call("c1", "python", "{\"code\":\"1+1\"}"),
        types.ToolOutput("c1", "2", [picture()]),
        types.UserImage("and this", [picture(), picture()]),
      ],
      prompt.Takes(False, False, False),
    )
  let assert [_, body, _] = string.split(text, "earlier-conversation>")
  let marks = [
    "add them",
    "on it",
    "python",
    "{\"code\":\"1+1\"}",
    "c1]\n2",
    "and this",
  ]
  // Every row is there, in the order it happened.
  let positions =
    list.map(marks, fn(mark) {
      let assert Ok(#(before, _)) = string.split_once(body, mark)
      string.code_unit_size(before)
    })
  assert positions == list.sort(positions, by: int.compare)
  assert string.contains(body, "1 attachments not shown")
  assert string.contains(body, "2 attachments not shown")
}

pub fn a_session_with_nothing_said_has_no_earlier_conversation_test() -> Nil {
  assert prompt.history([], prompt.Takes(True, True, True)) == []
}

// A strategy that renders old turns as pictures, and a tail that holds a
// clip, reach an agent that takes them as they would reach a model: each
// after the row it came with, and what the agent does not take is counted.
pub fn the_earlier_conversations_attachments_follow_their_rows_test() -> Nil {
  let frame = wire.Image("image/png", "AAAA")
  let assert [
    wire.Text(opening),
    wire.Image(..) as first,
    wire.Image(..) as second,
    wire.Text(middle),
    wire.Audio("audio/wav", _),
    wire.Text(closing),
  ] =
    prompt.history(
      [
        types.UserImage("rendered frames", [picture(), picture()]),
        types.Assistant("read them"),
        types.ToolOutput("c1", "played", [clip("audio/wav"), clip("video/mp4")]),
        types.User("last"),
      ],
      prompt.Takes(True, True, False),
    )
  assert [first, second] == [frame, frame]
  assert string.starts_with(opening, "<earlier-conversation>")
  assert string.ends_with(opening, "[user]\nrendered frames")
  assert string.starts_with(middle, "[assistant]\nread them")
  // The video is not sent to an agent that takes no file's bytes.
  assert string.ends_with(middle, "played\n(1 attachments not shown)")
  assert closing == "[user]\nlast\n\n</earlier-conversation>"
}

// A new conversation is not handed the notes of a system prompt it is not
// opened with; a row a strategy wrote is kept by identity, even when its
// words match the new message.
pub fn a_new_conversation_is_not_handed_old_prompts_test() -> Nil {
  let stored = fn(seq, input) {
    transcript.Entry(
      input,
      Some(seq),
      None,
      None,
      Some(transcript.SourceRef("s", seq)),
      None,
      True,
    )
  }
  let #(changed, _) =
    transcript.note_row("capabilities changed", "the system prompt, again")
  let assert Ok(rows) =
    row.history([stored(4, types.User("meow")), stored(5, changed)])
  let rows = list.append(rows, [row.wrote(types.User("meow"))])
  assert list.map(prompt.handed_rows(rows), row.input)
    == [types.User("meow"), types.User("meow")]
}

// A rendered frame after the first comes as a row of its own with nothing
// said, which reads as a picture and not as an empty message.
pub fn a_row_that_only_shows_a_picture_has_no_label_test() -> Nil {
  let frame = wire.Image("image/png", "AAAA")
  let assert [wire.Text(opening), first, second, wire.Text(closing)] =
    prompt.history(
      [
        types.UserImage("frames follow", [picture()]),
        types.UserImage("", [picture()]),
        types.User("after"),
      ],
      prompt.Takes(True, False, False),
    )
  assert [first, second] == [frame, frame]
  assert string.ends_with(opening, "[user]\nframes follow")
  assert string.starts_with(closing, "[user]\nafter")
  // One the agent is not sent still says so under its label.
  let assert [wire.Text(told)] =
    prompt.history(
      [types.UserImage("", [picture()])],
      prompt.Takes(False, False, False),
    )
  assert string.contains(told, "[user]\n\n(1 attachments not shown)")
}

// A prompt with more text than an agent takes is cut into prompts that each
// fit and that read as the same text together, in order.
pub fn a_long_prompt_is_cut_into_parts_that_fit_test() -> Nil {
  let frame = wire.Image("image/png", "AAAA")
  let texts = fn(part: List(wire.Block)) {
    list.filter_map(part, fn(block) {
      case block {
        wire.Text(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  }
  // An agent with no limit, or a prompt within it, gets one prompt.
  let short = [wire.Text("one"), frame, wire.Text("two")]
  assert prompt.parts(short, None) == [short]
  assert prompt.parts(short, Some(6)) == [short]
  // Blocks are kept whole while they fit, and a picture stays with the
  // text before it. Every part but the last says that more follows.
  let assert [[wire.Text("one"), same, wire.Text(more)], [wire.Text("two")]] =
    prompt.parts(short, Some(5))
  assert same == frame
  assert string.contains(more, "continues in the next one")
  // A block longer than the limit is cut between lines, and a line longer
  // than the limit between characters, with nothing added or lost.
  let long = "ab\ncd\n" <> string.repeat("é", 7) <> "\nlast"
  let cut = prompt.parts([wire.Text(long), wire.Text("END")], Some(6))
  let said =
    list.index_map(cut, fn(part, index) {
      case index == list.length(cut) - 1 {
        True -> texts(part)
        False -> list.take(texts(part), list.length(texts(part)) - 1)
      }
    })
  assert string.concat(list.flatten(said)) == long <> "END"
  assert list.all(list.flatten(said), fn(text) {
    string.code_unit_size(text) <= 6
  })
  assert list.all(said, fn(part) {
    list.fold(part, 0, fn(sum, text) { sum + string.code_unit_size(text) }) <= 6
  })
  assert list.length(cut) > 3
}

pub fn what_was_recorded_since_reads_in_order_test() -> Nil {
  let none = prompt.Takes(False, False, False)
  assert prompt.since([], none) == []
  // A row with nothing to read says nothing here either.
  assert prompt.since([types.Assistant("")], none) == []
  let assert [wire.Text(text)] =
    prompt.since(
      [
        types.ToolOutput("c9", "interrupted", []),
        types.User("the person ran: ls"),
      ],
      none,
    )
  let assert [_, body, _] = string.split(text, "since-your-last-turn>")
  let assert Ok(#(first, _)) = string.split_once(body, "the person ran: ls")
  assert string.contains(first, "c9]\ninterrupted")
}

pub fn a_summary_of_rows_is_asked_with_all_it_needs_test() -> Nil {
  let asked =
    prompt.summary("RULES", Some("TASK"), Some("SO FAR"), ["row one", "row two"])
  let marks = ["RULES", "SO FAR", "row one", "row two", "TASK", "plain text"]
  let positions =
    list.map(marks, fn(mark) {
      let assert Ok(#(before, _)) = string.split_once(asked, mark)
      string.code_unit_size(before)
    })
  assert positions == list.sort(positions, by: int.compare)
  // Without a summary so far or a task, neither is named.
  let plain = prompt.summary("RULES", None, None, ["row"])
  assert !string.contains(plain, "previous-summary")
  assert string.contains(plain, "<history>\nrow\n</history>")
}

pub fn what_leads_a_prompt_comes_before_it_test() -> Nil {
  let own = [wire.Text("now")]
  assert prompt.led(None, [], own) == own
  // An agent joins text blocks as they are, so each one that leads ends
  // with a blank line, around a picture too.
  let frame = wire.Image("image/png", "AAAA")
  let assert [
    wire.Text(instructions),
    wire.Text("EARLIER\n\n"),
    shown,
    wire.Text("</earlier>\n\n"),
    wire.Text("now"),
  ] =
    prompt.led(
      Some("RULES"),
      [wire.Text("EARLIER"), frame, wire.Text("</earlier>")],
      own,
    )
  assert shown == frame
  assert string.contains(instructions, "RULES")
  assert string.ends_with(instructions, "</instructions>\n\n")
}
