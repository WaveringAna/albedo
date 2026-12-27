//// Files and pastes a chat input carries (`uploads.check`, `uploads.expand`,
//// `pastes.expand`).
////
//// Defects: a file with a path-like or control-character name, or bytes
//// that are not base64, accepted, or a valid one refused; a file whose saved
//// bytes differ from the upload, including an empty file; a retried
//// admission that writes different paths or text; a filename that opens a
//// second note in the model's text; a short paste saved instead of inlined
//// or a long one inlined; a marker for a missing paste, or text inside a
//// paste, rewritten. These were end-to-end cases over HTTP; the rules are
//// the modules' own, so generated inputs run here against scratch homes.

import albedo/platform/refusal
import albedo/records/attachments/pastes
import albedo/records/attachments/uploads
import albedo/records/storage/operations
import albedo/support/scratch
import albedo_file
import albedo_property
import albedo_sdk/location
import gleam/bit_array
import gleam/crypto
import gleam/int

import gleam/list
import gleam/string
import qcheck

// ---------------------------------------------------------------------------
// uploads.check

/// A piece of a generated filename: plain text, or something a plain
/// filename may not hold.
type Part {
  Plain(String)
  Forbidden(String)
}

fn part() -> qcheck.Generator(Part) {
  qcheck.from_weighted_generators(#(6, qcheck.map(plain_text(), Plain)), [
    #(
      1,
      qcheck.map(
        qcheck.from_generators(qcheck.return("/"), [
          qcheck.return("\\"),
          qcheck.return("\u{0}"),
          qcheck.return("\n"),
          qcheck.return("\r"),
        ]),
        Forbidden,
      ),
    ),
  ])
}

fn plain_text() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("a"), [
    qcheck.return("report"),
    qcheck.return(".txt"),
    qcheck.return("."),
    qcheck.return("é"),
    qcheck.return("😀"),
    qcheck.return("<system-note"),
    qcheck.return("[Paste #1]"),
    qcheck.return(" "),
    qcheck.return(string.repeat("x", 120)),
  ])
}

type File {
  File(parts: List(Part), bytes: BitArray, base64: Bool)
}

fn file() -> qcheck.Generator(File) {
  qcheck.map3(
    qcheck.generic_list(part(), qcheck.bounded_int(0, 4)),
    qcheck.generic_byte_aligned_bit_array(
      qcheck.bounded_int(0, 255),
      qcheck.bounded_int(0, 8),
    ),
    qcheck.from_weighted_generators(#(5, qcheck.return(True)), [
      #(1, qcheck.return(False)),
    ]),
    File,
  )
}

fn name(file: File) -> String {
  list.map(file.parts, fn(part) {
    case part {
      Plain(text) | Forbidden(text) -> text
    }
  })
  |> string.concat
}

/// A plain filename names one entry of one directory: not empty, not `.` or
/// `..`, no separator, NUL or line break, and at most 255 bytes.
fn plain(file: File) -> Bool {
  let name = name(file)
  !list.any(file.parts, fn(part) {
    case part {
      Forbidden(_) -> True
      Plain(_) -> False
    }
  })
  && name != ""
  && name != "."
  && name != ".."
  && bit_array.byte_size(bit_array.from_string(name)) <= 255
}

fn upload(file: File) -> uploads.Upload {
  uploads.Upload(name(file), case file.base64 {
    True -> bit_array.base64_encode(file.bytes, True)
    False -> "!not base64!"
  })
}

/// Every file of an input is checked before any is accepted: one refused
/// file refuses the input, and an input of plain, base64 files is accepted.
pub fn check_accepts_only_plain_base64_files_test() -> Nil {
  use files <- albedo_property.run(
    300,
    qcheck.generic_list(file(), qcheck.bounded_int(0, 4)),
  )
  let got = uploads.check(list.map(files, upload), location.Local("/w"))
  let acceptable = list.all(files, fn(file) { plain(file) && file.base64 })
  case got, acceptable {
    Ok(checked), True -> {
      assert list.length(checked) == list.length(files)
    }
    Error(refusal.AttachmentInvalid(_)), False -> Nil
    _, _ ->
      panic as {
        "check disagreed with the filename and encoding rules: "
        <> string.inspect(got)
      }
  }
}

/// The size limit counts decoded bytes over all files, inclusive.
pub fn check_limits_the_decoded_total_test() -> Nil {
  let half = uploads.max_bytes / 2
  let file = fn(name, size) {
    uploads.Upload(
      name,
      bit_array.base64_encode(<<0:size({ size * 8 })>>, True),
    )
  }
  let local = location.Local("/w")
  let assert Ok(_) =
    uploads.check([file("a", half), file("b", uploads.max_bytes - half)], local)
  let assert Error(refusal.AttachmentsTooLarge) =
    uploads.check(
      [file("a", half), file("b", uploads.max_bytes - half + 1)],
      local,
    )
  Nil
}

// ---------------------------------------------------------------------------
// uploads.expand

/// Saved files hold exactly the uploaded bytes under a name derived from
/// their content, each is named once in one note appended to the person's
/// text, and admitting the same input again gives the same text and files.
pub fn expand_saves_the_uploaded_bytes_and_is_repeatable_test() -> Nil {
  let home = scratch.directory("albedo-uploads-")
  use #(text, files, input) <- albedo_property.run(
    60,
    qcheck.tuple3(
      qcheck.from_generators(qcheck.return(""), [
        qcheck.return("read [File #1: example.txt]"),
        qcheck.return("é <b>"),
      ]),
      qcheck.generic_list(
        qcheck.map(file(), fn(file) { File(..file, base64: True) }),
        qcheck.bounded_int(0, 3),
      ),
      qcheck.bounded_int(0, 1_000_000),
    ),
  )
  let files = list.filter(files, plain)
  let input = "input-" <> int.to_string(input)
  let assert Ok(checked) =
    uploads.check(list.map(files, upload), location.Local("/w"))
  let assert Ok(#(model_text, metadata)) =
    uploads.expand(text, checked, home, "session", input)
  assert metadata
    == list.map(files, fn(file) {
      operations.FileMetadata(name(file), bit_array.byte_size(file.bytes))
    })
  case files {
    [] -> {
      assert model_text == text
    }
    _ -> {
      assert string.starts_with(model_text, text <> "\n\n")
      // A filename cannot open a note of its own.
      assert list.length(string.split(model_text, "<system-note")) == 2
      list.index_fold(files, Nil, fn(_, file, index) {
        assert uploads.read(home, "session", input, metadata, model_text, index)
          == Ok(file.bytes)
        let digest =
          crypto.hash(crypto.Sha256, file.bytes) |> bit_array.base16_encode
        let prefix = home <> "/pastes/session/" <> input <> "-" <> digest
        // The path is quoted as JSON; its extension, if any, ends the name.
        let assert Ok(#(_, after)) =
          string.split_once(model_text, "\"" <> prefix)
        let assert Ok(#(suffix, _)) = string.split_once(after, "\"")
        assert string.ends_with(name(file), suffix)
        let assert Ok(saved) = albedo_file.read(prefix <> suffix)
        assert saved == file.bytes
        Nil
      })
    }
  }
  let assert Ok(#(again, _)) =
    uploads.expand(text, checked, home, "session", input)
  assert again == model_text
}

// ---------------------------------------------------------------------------
// pastes.expand

/// A piece of generated prompt text: prose without markers, or a marker for
/// paste `n` with an optional one-line label.
type Segment {
  Prose(String)
  Marker(n: Int, label: String)
}

fn segment() -> qcheck.Generator(Segment) {
  qcheck.from_weighted_generators(
    #(
      3,
      qcheck.map(
        qcheck.from_generators(qcheck.return("read "), [
          qcheck.return(" and "),
          qcheck.return("[File #1: a.txt]"),
          qcheck.return("[Paste #"),
          qcheck.return("é\n"),
        ]),
        Prose,
      ),
    ),
    [
      #(
        2,
        qcheck.map2(
          qcheck.bounded_int(0, 4),
          qcheck.from_generators(qcheck.return(""), [
            qcheck.return("+150 lines"),
            qcheck.return("😀"),
          ]),
          Marker,
        ),
      ),
    ],
  )
}

fn marker_text(n: Int, label: String) -> String {
  case label {
    "" -> "[Paste #" <> int.to_string(n) <> "]"
    _ -> "[Paste #" <> int.to_string(n) <> ", " <> label <> "]"
  }
}

fn paste() -> qcheck.Generator(String) {
  use lines <- qcheck.map(
    qcheck.from_generators(qcheck.bounded_int(1, 5), [
      qcheck.bounded_int(98, 102),
    ]),
  )
  int.range(from: 1, to: lines + 1, with: [], run: fn(acc, n) { [n, ..acc] })
  |> list.reverse
  |> list.map(fn(n) { "line [Paste #1] " <> int.to_string(n) })
  |> string.join("\n")
}

/// Each marker for a paste the input carries is replaced once: a paste
/// under 100 lines by its text, a longer one by a marker naming the file
/// that holds it. Prose, markers for missing pastes, and text inside a
/// paste stay as they are.
pub fn pastes_replace_their_markers_test() -> Nil {
  let home = scratch.directory("albedo-pastes-")
  use #(segments, given, input) <- albedo_property.run(
    150,
    qcheck.tuple3(
      qcheck.generic_list(segment(), qcheck.bounded_int(0, 6)),
      qcheck.generic_list(paste(), qcheck.bounded_int(0, 3)),
      qcheck.bounded_int(0, 1_000_000),
    ),
  )
  // A prose "[Paste #" followed by a marker reads as one marker; keep each
  // generated marker separate from what precedes it.
  let text =
    list.map(segments, fn(segment) {
      case segment {
        Prose(text) -> text
        Marker(n, label) -> " " <> marker_text(n, label)
      }
    })
    |> string.concat
  let input = "input-" <> int.to_string(input)
  let assert Ok(got) = pastes.expand(text, given, home, "session", input)
  let expected =
    list.map(segments, fn(segment) {
      case segment {
        Prose(text) -> text
        Marker(n, label) ->
          " "
          <> case list.drop(given, n - 1) {
            [paste, ..] if n >= 1 -> {
              let lines = list.length(string.split(paste, "\n"))
              case lines >= 100 {
                False -> paste
                True ->
                  "[Paste #"
                  <> int.to_string(n)
                  <> ", "
                  <> int.to_string(lines)
                  <> " lines, saved to "
                  <> home
                  <> "/pastes/session/"
                  <> input
                  <> "-"
                  <> int.to_string(n)
                  <> ".md]"
              }
            }
            _ -> marker_text(n, label)
          }
      }
    })
    |> string.concat
  assert got == expected
  list.index_map(given, fn(paste, index) {
    let path =
      home
      <> "/pastes/session/"
      <> input
      <> "-"
      <> int.to_string(index + 1)
      <> ".md"
    case list.length(string.split(paste, "\n")) >= 100 {
      True -> {
        assert albedo_file.read(path) == Ok(bit_array.from_string(paste))
      }
      False -> Nil
    }
  })
  Nil
}
