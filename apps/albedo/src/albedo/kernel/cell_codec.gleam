//// The stored form of a cell's outcome and trace: version 1 of Erlang's
//// external term format, which earlier daemons wrote and this one must still
//// read. Images are journaled in the transcript row shape
//// (`image_codec.pack`).

import albedo/kernel as python
import albedo/kernel/protocol/cell_status
import albedo_bytes/term_codec
import albedo_model as types
import albedo_sdk/image_codec
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const version = 1

/// A cell result as the journal stores it.
pub fn pack(outcome: Result(python.Outcome, python.Error)) -> BitArray {
  case outcome {
    Ok(python.Outcome(
      id:,
      status:,
      output:,
      value:,
      truncated:,
      images:,
      image_errors:,
      duration:,
    )) -> {
      let record = #(
        version,
        Ok(#(
          atom.create("outcome"),
          id,
          status,
          output,
          value,
          truncated,
          list.map(images, image_codec.pack),
          image_errors,
          duration,
        )),
      )
      // The cells_images index finds stored_data in the raw payload.
      case
        images == []
        && string.code_unit_size(output) + string.code_unit_size(value) >= 4096
      {
        True -> term_codec.encode_compressed(record, 1)
        False -> term_codec.encode(record)
      }
    }
    Error(_) -> term_codec.encode(#(version, outcome))
  }
}

/// A stored cell result. Stored images keep `read` as a lazy reader, so
/// opening a cell never fetches image bytes. Malformed bytes are an error.
pub fn unpack(
  bytes: BitArray,
  read: fn(String) -> Result(String, Nil),
) -> Result(Result(python.Outcome, python.Error), Nil) {
  use #(tag, body) <- result.try(versioned(bytes))
  case is_atom(tag, atom.create("ok")), is_atom(tag, atom.create("error")) {
    True, _ -> unpack_outcome(body, read) |> result.map(Ok)
    _, True -> unpack_error(body) |> result.map(Error)
    _, _ -> Error(Nil)
  }
}

/// A finished cell without its images, with the elision marker after its
/// output. A cell with no images is an error.
pub fn elide_images(bytes: BitArray) -> Result(BitArray, Nil) {
  case unpack(bytes, fn(_) { Error(Nil) }) {
    Ok(Ok(outcome)) if outcome.images != [] ->
      Ok(
        pack(Ok(
          python.Outcome(
            ..outcome,
            output: image_codec.elision_marker(outcome.output),
            images: [],
          ),
        )),
      )
    _ -> Error(Nil)
  }
}

/// Error(Nil) means `drop` removed nothing.
pub fn drop_images(
  bytes: BitArray,
  drop: fn(List(types.Image)) -> Result(#(List(types.Image), String), Nil),
) -> Result(BitArray, Nil) {
  case unpack(bytes, fn(_) { Error(Nil) }) {
    Ok(Ok(outcome)) -> {
      use #(kept, markers) <- result.map(drop(outcome.images))
      pack(Ok(
        python.Outcome(
          ..outcome,
          output: outcome.output <> markers,
          images: kept,
        ),
      ))
    }
    _ -> Error(Nil)
  }
}

/// Whether a stored cell holds an inline image, the only kind a migration
/// rewrites. Stored references need no work.
pub fn has_inline_image(bytes: BitArray) -> Bool {
  case unpack(bytes, fn(_) { Error(Nil) }) {
    Ok(Ok(outcome)) ->
      list.any(outcome.images, fn(image) {
        case types.image_data(image) {
          types.InlineData(_) -> True
          _ -> False
        }
      })
    _ -> False
  }
}

/// The payload hashes of a current stored cell's stored images. Anything
/// else, including a cell in a legacy shape, has none.
pub fn hashes(bytes: BitArray) -> List(String) {
  let found = {
    use #(tag, body) <- result.try(versioned(bytes))
    use <- guard(is_atom(tag, atom.create("ok")))
    use fields <- result.try(term_codec.tuple(body))
    case fields {
      [name, _, _, _, _, _, images, _, _] ->
        case is_atom(name, atom.create("outcome")) {
          True ->
            decode.run(images, decode.list(decode.dynamic))
            |> result.replace_error(Nil)
            |> result.map(list.filter_map(_, image_codec.stored_hash))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  }
  result.unwrap(found, [])
}

/// A cell trace, a JSON-shaped value, as the journal stores it.
pub fn pack_trace(value: Dynamic) -> BitArray {
  term_codec.encode(#(version, value))
}

/// A stored trace: a map with `activities` and `changes` lists.
pub fn unpack_trace(bytes: BitArray) -> Result(Dynamic, Nil) {
  use decoded <- result.try(term_codec.decode_safe(bytes))
  use fields <- result.try(term_codec.tuple(decoded))
  case fields {
    [stored, trace] -> {
      use <- guard(stored == dynamic.int(version))
      let shape = {
        use _ <- decode.field("activities", decode.list(decode.dynamic))
        use _ <- decode.field("changes", decode.list(decode.dynamic))
        decode.success(trace)
      }
      decode.run(trace, shape) |> result.replace_error(Nil)
    }
    _ -> Error(Nil)
  }
}

/// The tag and body of a version 1 `{Tag, Body}` cell result. Its packed
/// images name `image_codec`'s constructors, whose atoms a safe decode needs,
/// and this module names the rest.
fn versioned(bytes: BitArray) -> Result(#(Dynamic, Dynamic), Nil) {
  let _preloaded = image_codec.preload()
  use decoded <- result.try(term_codec.decode_safe(bytes))
  use fields <- result.try(term_codec.tuple(decoded))
  case fields {
    [stored, result] -> {
      use <- guard(stored == dynamic.int(version))
      use parts <- result.try(term_codec.tuple(result))
      case parts {
        [tag, body] -> Ok(#(tag, body))
        _ -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

fn unpack_outcome(
  body: Dynamic,
  read: fn(String) -> Result(String, Nil),
) -> Result(python.Outcome, Nil) {
  use fields <- result.try(term_codec.tuple(body))
  // Cells journaled before images carry neither image field, and cells
  // journaled before timing carry no duration.
  use #(name, id, status, output, value, truncated, images, errors, duration) <- result.try(
    case fields {
      [name, id, status, output, value, truncated] ->
        Ok(#(
          name,
          id,
          status,
          output,
          value,
          truncated,
          dynamic.list([]),
          dynamic.list([]),
          none(),
        ))
      [name, id, status, output, value, truncated, images, errors] ->
        Ok(#(name, id, status, output, value, truncated, images, errors, none()))
      [name, id, status, output, value, truncated, images, errors, duration] ->
        Ok(#(
          name,
          id,
          status,
          output,
          value,
          truncated,
          images,
          errors,
          duration,
        ))
      _ -> Error(Nil)
    },
  )
  use <- guard(is_atom(name, atom.create("outcome")))
  use id <- result.try(run(id, decode.string))
  use status <- result.try(run(status, status_decoder()))
  use output <- result.try(run(output, decode.string))
  use value <- result.try(run(value, decode.string))
  use truncated <- result.try(run(truncated, decode.bool))
  use images <- result.try(run(images, decode.list(decode.dynamic)))
  use errors <- result.try(run(errors, decode.list(decode.string)))
  use duration <- result.try(unpack_duration(duration))
  use images <- result.try(image_codec.load_all(images, read))
  Ok(python.Outcome(
    id:,
    status:,
    output:,
    value:,
    truncated:,
    images:,
    image_errors: errors,
    duration:,
  ))
}

/// Only the errors a cell result could be journaled with.
fn unpack_error(body: Dynamic) -> Result(python.Error, Nil) {
  case is_atom(body, atom.create("busy")), is_atom(body, atom.create("lost")) {
    True, _ -> Ok(python.Busy)
    _, True -> Ok(python.Lost)
    _, _ -> unpack_tagged_error(body)
  }
}

fn unpack_tagged_error(body: Dynamic) -> Result(python.Error, Nil) {
  use fields <- result.try(term_codec.tuple(body))
  case fields {
    [tag, text] -> {
      use text <- result.try(run(text, decode.string))
      case
        is_atom(tag, atom.create("invalid")),
        is_atom(tag, atom.create("unavailable"))
      {
        True, _ -> Ok(python.Invalid(text))
        _, True -> Ok(python.Unavailable(text))
        _, _ -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

/// A journaled status. `Backgrounded` is never journaled as a final result.
fn status_decoder() -> decode.Decoder(cell_status.CellStatus) {
  use name <- decode.then(atom.decoder())
  case atom.to_string(name) {
    "succeeded" -> decode.success(cell_status.Succeeded)
    "failed" -> decode.success(cell_status.Failed)
    "interrupted" -> decode.success(cell_status.Interrupted)
    _ -> decode.failure(cell_status.Failed, "Status")
  }
}

/// `none` or `{some, Seconds}` with float seconds.
fn unpack_duration(value: Dynamic) -> Result(Option(Float), Nil) {
  use <- bool.guard(when: is_atom(value, atom.create("none")), return: Ok(None))
  use fields <- result.try(term_codec.tuple(value))
  case fields {
    [tag, seconds] -> {
      use <- guard(is_atom(tag, atom.create("some")))
      run(seconds, decode.float) |> result.map(Some)
    }
    _ -> Error(Nil)
  }
}

fn run(value: Dynamic, decoder: decode.Decoder(a)) -> Result(a, Nil) {
  decode.run(value, decoder) |> result.replace_error(Nil)
}

fn guard(condition: Bool, then: fn() -> Result(a, Nil)) -> Result(a, Nil) {
  use <- bool.guard(when: !condition, return: Error(Nil))
  then()
}

fn is_atom(value: Dynamic, name: atom.Atom) -> Bool {
  value == atom.to_dynamic(name)
}

fn none() -> Dynamic {
  atom.to_dynamic(atom.create("none"))
}
