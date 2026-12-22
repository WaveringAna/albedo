//// The archive's text before it is rendered: normalization leaves one
//// continuous stream of complete scalars with no control characters, pages
//// hold at most a frame's cells and concatenate back to the text, and a
//// bound keeps the first and newest frames, aligned as they were paginated.
//// Rendered images cannot show byte integrity, so these run on the text.

import albedo_bytes/scalars
import albedo_ext_snapcompact/extension as snapcompact
import albedo_file
import albedo_model as types
import albedo_property
import albedo_sdk/renderer
import gleam/bit_array
import gleam/list
import gleam/string
import gleeunit/should
import qcheck

pub fn bound_keeps_the_first_and_newest_frames_test() -> Nil {
  let shape = snapcompact.Shape(11, 16, 256, 1)
  // 23 cells per frame: ten frames, bounded to four.
  let pages =
    list.map(["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"], string.repeat(
      _,
      23,
    ))
  let #(kept, dropped) = snapcompact.bound(shape, 4, string.concat(pages))
  snapcompact.paginate(shape, kept)
  |> should.equal([
    string.repeat("a", 23),
    string.repeat("h", 23),
    string.repeat("i", 23),
    string.repeat("j", 23),
  ])
  dropped |> should.equal(6 * 23)
  snapcompact.bound(shape, 10, string.concat(pages))
  |> should.equal(#(string.concat(pages), 0))
}

const cell = "\u{2588}"

fn exchange(said: String) -> String {
  "¶user: "
  <> said
  <> cell
  <> "¶user: <mail id=\"1\">a letter</mail>"
  <> cell
  <> "¶user: <system-note origin=\"compaction notes\">a note</system-note>"
  <> cell
  <> "¶user: <system-notice>a notice</system-notice>"
  <> cell
  <> "¶ai:"
  <> cell
  <> string.repeat("work ", 100)
}

pub fn a_bound_keeps_what_the_person_typed_test() -> Nil {
  let shape = snapcompact.Shape(1, 16, 100, 1)
  let archive = fn(said) { string.join(list.map(said, exchange), cell) }
  let #(once, _) =
    snapcompact.bound(
      shape,
      12,
      archive(["start", "no middle dots", "use the remote tool", "ok", "now"]),
    )
  // A later compaction only has the kept text to read typed messages from.
  let #(twice, dropped) =
    snapcompact.bound(
      shape,
      12,
      once <> cell <> archive(["prose pass first", "thanks", "next"]),
    )
  let pages = snapcompact.paginate(shape, twice)
  list.length(pages) |> should.equal(12)
  let assert Ok(#(typed, _)) =
    string.split_once(string.concat(list.drop(pages, 1)), cell <> "¶cut: ")
  string.split(typed, cell)
  |> should.equal([
    "¶user: no middle dots", "¶user: use the remote tool", "¶user: ok",
    "¶user: now", "¶user: prose pass first", "¶user: thanks",
  ])
  { dropped > 0 } |> should.be_true
}

pub fn a_bound_drops_the_oldest_typed_messages_past_their_share_test() -> Nil {
  let shape = snapcompact.Shape(1, 16, 100, 1)
  let archive =
    list.map(["a", "b", "c", "d", "e"], fn(name) {
      exchange(name <> string.repeat("!", 40))
    })
    |> string.join(cell)
  // A limit of four frames leaves one for typed messages.
  let #(kept, _) = snapcompact.bound(shape, 4, archive)
  let assert [_, typed, ..] = snapcompact.paginate(shape, kept)
  string.starts_with(typed, "¶user: e!") |> should.be_true
}

pub fn a_bound_skips_a_typed_message_too_long_to_keep_test() -> Nil {
  let shape = snapcompact.Shape(1, 16, 100, 1)
  let archive =
    ["start", "keep this", string.repeat("pasted ", 60), "next"]
    |> list.map(exchange)
    |> string.join(cell)
  let #(kept, _) = snapcompact.bound(shape, 5, archive)
  let assert [_, typed, ..] = snapcompact.paginate(shape, kept)
  string.starts_with(typed, "¶user: keep this" <> cell <> "¶user: next" <> cell)
  |> should.be_true
}

pub fn paginate_never_splits_a_multibyte_cell_test() -> Nil {
  let shape = snapcompact.Shape(11, 16, 256, 1)
  // The 23rd cell, which fills the first frame, is the 3-byte newline cell.
  let first = string.repeat("a", 22) <> "\u{2588}"
  let second = string.repeat("b", 23)
  snapcompact.paginate(shape, first <> second)
  |> should.equal([first, second])
}

pub fn normalization_preserves_utf8_at_escape_boundaries_test() -> Nil {
  [
    #("a\r\n\n\rb\tc", "a█b    c"),
    #("a\u{1b}[31mé\u{1b}[0mz", "aéz"),
    #("a\n\u{1b}[0m\nb", "a██b"),
    #("a\u{1b}]title\u{7}b", "ab"),
    #("a\u{1b}]title\u{1b}\\b", "ab"),
    #("a\u{1b}]title\u{1b}Xb", "ab"),
    #("a\u{1b}éB", "aB"),
    #("a\u{1b}界B", "aB"),
    #("a\u{1b}😀B", "aB"),
    #("a\u{1b}]title\u{1b}éB", "aB"),
    #("a\u{1b}[31;", "a"),
    #("a\u{1b}]unfinished", "a"),
    #("a\u{1b}", "a"),
  ]
  |> list.each(fn(scenario) {
    snapcompact.normalize([types.User(scenario.0)])
    |> should.equal("¶user: " <> scenario.1)
  })
  snapcompact.normalize([]) |> should.equal("")
}

pub fn pagination_counts_scalars_including_combining_and_joining_characters_test() -> Nil {
  let shape = snapcompact.Shape(1, 16, 2, 1)
  snapcompact.paginate(shape, "aé界😀e\u{301}x")
  |> should.equal(["aé", "界😀", "e\u{301}", "x"])
  snapcompact.paginate(shape, "👩\u{200d}💻")
  |> should.equal(["👩\u{200d}", "💻"])
  snapcompact.paginate(shape, "") |> should.equal([])
}

pub fn pagination_with_no_usable_cells_returns_no_pages_test() -> Nil {
  [
    snapcompact.Shape(11, 16, 0, 1),
    snapcompact.Shape(11, 16, 1, 1),
    snapcompact.Shape(0, 16, 256, 1),
    snapcompact.Shape(-1, 16, 256, 1),
    snapcompact.Shape(11, 16, 256, 0),
    snapcompact.Shape(11, 16, 256, -1),
  ]
  |> list.each(fn(shape) {
    snapcompact.paginate(shape, "xé") |> should.equal([])
    snapcompact.paginate(shape, "") |> should.equal([])
  })
}

// Generated text and shapes -------------------------------------------------

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = list.map(values, qcheck.return)
  qcheck.from_generators(first, rest)
}

/// Text of one- to four-byte scalars, combining and joining marks, the
/// newline cell, and the control characters normalization removes.
fn text_generator() -> qcheck.Generator(String) {
  qcheck.generic_list(
    pick([
      "a", "é", "界", "😀", "\u{301}", "\u{200d}", "\u{2588}", "\n", "\r\n", "\t",
      "\u{1b}[31m", "\u{1b}]t\u{7}", "\u{1b}", "x",
    ]),
    qcheck.bounded_int(0, 40),
  )
  |> qcheck.map(string.concat)
}

fn shape_generator() -> qcheck.Generator(snapcompact.Shape) {
  use advance <- qcheck.bind(qcheck.bounded_int(1, 3))
  // A width under the advance leaves no cell in a row.
  use width <- qcheck.bind(qcheck.bounded_int(1, 9))
  use rows <- qcheck.map(qcheck.bounded_int(1, 3))
  snapcompact.Shape(advance, 16, width, rows)
}

fn per_frame(shape: snapcompact.Shape) -> Int {
  shape.width / shape.advance * shape.rows
}

pub fn normalized_text_has_no_control_characters_test() -> Nil {
  use text <- albedo_property.run(300, text_generator())
  let normalized = snapcompact.normalize([types.User(text)])
  list.each(["\u{1b}", "\r", "\n", "\t"], fn(control) {
    string.contains(normalized, control) |> should.be_false
  })
  // Normalizing what normalization wrote changes nothing more.
  snapcompact.normalize([types.User(text)])
  |> should.equal(normalized)
}

pub fn pages_hold_a_frame_each_and_rejoin_to_the_text_test() -> Nil {
  use #(shape, text) <- albedo_property.run(
    300,
    qcheck.tuple2(shape_generator(), text_generator()),
  )
  let text = snapcompact.normalize([types.User(text)])
  let pages = snapcompact.paginate(shape, text)
  case per_frame(shape) {
    0 -> pages |> should.equal([])
    _ -> string.concat(pages) |> should.equal(text)
  }
  let cells = per_frame(shape)
  case list.reverse(pages) {
    // A frame with no whole cell holds nothing.
    [] -> { text == "" || cells == 0 } |> should.be_true
    [last, ..full] -> {
      { scalars.length(last) >= 1 && scalars.length(last) <= cells }
      |> should.be_true
      list.each(full, fn(page) { scalars.length(page) |> should.equal(cells) })
    }
  }
}

pub fn a_bound_keeps_the_first_and_newest_pages_test() -> Nil {
  use #(shape, text, limit) <- albedo_property.run(
    300,
    qcheck.tuple3(shape_generator(), text_generator(), qcheck.bounded_int(1, 4)),
  )
  let text = snapcompact.normalize([types.User(text)])
  let pages = snapcompact.paginate(shape, text)
  let #(kept, dropped) = snapcompact.bound(shape, limit, text)
  let count = list.length(pages)
  case count > limit {
    False -> #(kept, dropped) |> should.equal(#(text, 0))
    True -> {
      let head = case limit > 1 {
        True -> list.take(pages, 1)
        False -> []
      }
      // The kept text paginates to the very pages it was cut from.
      snapcompact.paginate(shape, kept)
      |> should.equal(list.append(
        head,
        list.drop(pages, count - limit + list.length(head)),
      ))
      { scalars.length(kept) + dropped } |> should.equal(scalars.length(text))
    }
  }
}

pub fn split_line_splits_first_newline_and_avoids_partial_bit_panic_test() -> Nil {
  let line_gen =
    qcheck.generic_list(
      pick(["a", "b", "image path 10x20", "é", ""]),
      qcheck.bounded_int(0, 4),
    )
    |> qcheck.map(string.concat)
  let lines_gen =
    qcheck.tuple2(
      qcheck.generic_list(line_gen, qcheck.bounded_int(0, 5)),
      qcheck.bool(),
    )

  albedo_property.run(120, lines_gen, fn(sample) {
    let #(parts, trailing_nl) = sample
    let joined =
      string.join(parts, "\n")
      <> case trailing_nl {
        True -> "\n"
        False -> ""
      }
    let bytes = bit_array.from_string(joined)
    let got = snapcompact.split_line(bytes, 0)
    case string.split_once(joined, "\n") {
      Ok(#(head, rest)) ->
        got
        |> should.equal(#(
          bit_array.from_string(head),
          bit_array.from_string(rest),
          True,
        ))
      Error(Nil) -> got |> should.equal(#(bytes, <<>>, False))
    }
  })

  // Non-byte-aligned tail after `\n` returns cleanly instead of crashing.
  let partial = <<65, 10, 66, 1:size(1)>>
  snapcompact.split_line(partial, 0) |> should.equal(#(partial, <<>>, False))
}

pub fn write_render_inputs_reports_write_errors_test() -> Nil {
  let assert Ok(Nil) =
    renderer.in_scratch("snapcompact-write-", "unexpected panic", fn(dir) {
      let file = albedo_file.join(dir, "not-a-dir")
      let assert Ok(Nil) = albedo_file.write(file, <<"occupied":utf8>>)
      snapcompact.write_render_inputs(file, ["frame 1"])
      |> should.equal(Error("frame rendering failed"))
      Ok(Nil)
    })
  Nil
}

/// A report must name one frame per chunk. One with fewer frames than
/// chunks fails rather than archiving part of the text.
pub fn a_report_with_fewer_frames_than_chunks_fails_test() -> Nil {
  let assert Ok(Nil) =
    renderer.in_scratch("snapcompact-frames-", "unexpected panic", fn(dir) {
      let report =
        list.map(["1", "2"], fn(n) {
          let path = albedo_file.join(dir, "snap-" <> n <> ".png")
          let assert Ok(Nil) = albedo_file.write(path, <<"png", n:utf8>>)
          "image " <> path <> " 4x3\n"
        })
        |> string.concat
      let assert Ok(frames) = snapcompact.frames_from(<<report:utf8>>, 2)
      assert list.length(frames) == 2
      let assert Error(_) = snapcompact.frames_from(<<report:utf8>>, 3)
      Ok(Nil)
    })
  Nil
}
