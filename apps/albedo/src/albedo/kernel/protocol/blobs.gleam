//// a clip's parts come ahead of the frame that names it. resolve finds them held

import albedo/kernel/protocol/cell_status
import albedo/kernel/protocol/frame.{type Frame, Frame}
import albedo_bytes/scalars
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}

/// matches the kernel's outbox (OUTBOX_BYTES), the most it can resend
const limit = 67_108_864

pub opaque type Blobs {
  Blobs(held: Dict(#(String, String), Held), size: Int, next: Int)
}

type Held {
  Held(parts: Int, data: List(BitArray), got: Int, size: Int, order: Int)
}

pub fn new() -> Blobs {
  Blobs(held: dict.new(), size: 0, next: 0)
}

pub fn size(blobs: Blobs) -> Int {
  blobs.size
}

/// a part out of order drops its clip, and part 0 starts it over
pub fn add(blobs: Blobs, body: Dynamic) -> Blobs {
  let part = {
    use id <- decode.field("id", decode.string)
    use digest <- decode.field("digest", decode.string)
    use index <- decode.field("part", decode.int)
    use parts <- decode.field("parts", decode.int)
    use data <- decode.field("data", decode.bit_array)
    decode.success(#(#(id, digest), index, parts, data))
  }
  case decode.run(body, part) {
    Error(_) -> blobs
    Ok(#(key, index, parts, data)) -> {
      let previous = dict.get(blobs.held, key)
      let blobs = drop(blobs, key)
      let size = bit_array.byte_size(data)
      let next = case index, previous {
        0, _ if parts > 0 -> Some(Held(parts, [data], 1, size, blobs.next))
        _, Ok(held) if held.got == index && held.parts == parts ->
          Some(
            Held(
              ..held,
              data: [data, ..held.data],
              got: index + 1,
              size: held.size + size,
            ),
          )
        _, _ -> None
      }
      case next {
        None -> blobs
        Some(held) if held.got > held.parts -> blobs
        Some(held) ->
          bound(Blobs(
            held: dict.insert(blobs.held, key, held),
            size: blobs.size + held.size,
            next: blobs.next + 1,
          ))
      }
    }
  }
}

/// a cell that ends drops the parts its images never named
pub fn resolve(
  blobs: Blobs,
  received: Frame,
  read_media: fn(String, String) -> Result(BitArray, String),
) -> #(Frame, Blobs) {
  let outcome = {
    use id <- decode.field("id", decode.string)
    use images <- decode.optional_field(
      "images",
      [],
      decode.list(decode.dynamic),
    )
    decode.success(#(id, images))
  }
  case outcome_at(received) {
    None -> #(received, blobs)
    Some(#(path, ends)) ->
      case decode.run(received.body, decode.at(path, outcome)) {
        Error(_) -> #(received, blobs)
        Ok(#(id, images)) ->
          resolve_outcome(blobs, received, path, ends, id, images, read_media)
      }
  }
}

fn resolve_outcome(
  blobs: Blobs,
  received: Frame,
  path: List(String),
  ends: Bool,
  id: String,
  images: List(Dynamic),
  read_media: fn(String, String) -> Result(BitArray, String),
) -> #(Frame, Blobs) {
  let #(#(blobs, _), placed) =
    list.map_fold(images, #(blobs, set.new()), fn(held, image) {
      place(held, id, image, read_media)
    })
  let blobs = case ends {
    True -> forget(blobs, id)
    False -> blobs
  }
  case placed == images {
    True -> #(received, blobs)
    False -> {
      let body =
        update(received.body, path, fn(outcome) {
          maps_put(dynamic.string("images"), dynamic.list(placed), outcome)
        })
      #(Frame(..received, body:), blobs)
    }
  }
}

/// a backgrounded cell is not over. its parts stay held
fn outcome_at(received: Frame) -> Option(#(List(String), Bool)) {
  case received.kind {
    frame.Done(status) -> Some(#([], status != Some(cell_status.Backgrounded)))
    frame.Answer(frame.CellClaim) -> Some(#(["done"], False))
    frame.Call ->
      case decode.run(received.body, decode.at(["method"], decode.string)) {
        Ok("cells.finish") -> Some(#(["args", "outcome"], True))
        _ -> None
      }
    _ -> None
  }
}

fn place(
  held: #(Blobs, Set(String)),
  id: String,
  image: Dynamic,
  read_media: fn(String, String) -> Result(BitArray, String),
) -> #(#(Blobs, Set(String)), Dynamic) {
  let #(blobs, seen) = held
  case decode.run(image, decode.at(["host_media"], decode.string)) {
    Ok(receipt) -> {
      use <- bool.guard(set.contains(seen, receipt), #(
        held,
        media_error("this media was already attached to the cell"),
      ))
      case read_media(id, receipt) {
        Ok(data) -> #(
          #(blobs, set.insert(seen, receipt)),
          placed_media(data, image),
        )
        Error(reason) -> #(held, media_error(reason))
      }
    }
    Error(_) -> {
      let #(blobs, placed) = place_clip(blobs, id, image)
      #(#(blobs, seen), placed)
    }
  }
}

fn place_clip(blobs: Blobs, id: String, image: Dynamic) -> #(Blobs, Dynamic) {
  case decode.run(image, decode.at(["clip"], decode.string)) {
    Error(_) -> #(blobs, image)
    Ok(digest) -> {
      let key = #(id, digest)
      let placed = case dict.get(blobs.held, key) {
        Ok(held) if held.got == held.parts -> {
          list.reverse(held.data)
          |> bit_array.concat
          |> placed_media(image)
        }
        _ ->
          media_error(
            "clip "
            <> scalars.take(digest, 12)
            <> " did not reach albedo whole; show it again",
          )
      }
      #(drop(blobs, key), placed)
    }
  }
}

fn placed_media(bytes: BitArray, image: Dynamic) -> Dynamic {
  let data = dynamic.string(bit_array.base64_encode(bytes, True))
  case decode.run(image, decode.at(["fps"], decode.dynamic)) {
    Ok(fps) ->
      dynamic.properties([
        #(dynamic.string("data"), data),
        #(dynamic.string("fps"), fps),
      ])
    Error(_) -> data
  }
}

fn media_error(reason: String) -> Dynamic {
  dynamic.properties([#(dynamic.string("error"), dynamic.string(reason))])
}

fn forget(blobs: Blobs, id: String) -> Blobs {
  dict.keys(blobs.held)
  |> list.filter(fn(key) { key.0 == id })
  |> list.fold(blobs, drop)
}

fn drop(blobs: Blobs, key: #(String, String)) -> Blobs {
  case dict.get(blobs.held, key) {
    Ok(held) ->
      Blobs(
        ..blobs,
        held: dict.delete(blobs.held, key),
        size: blobs.size - held.size,
      )
    Error(Nil) -> blobs
  }
}

fn bound(blobs: Blobs) -> Blobs {
  use <- bool.guard(blobs.size <= limit, blobs)
  let oldest =
    dict.to_list(blobs.held)
    |> list.sort(fn(a, b) { int.compare({ a.1 }.order, { b.1 }.order) })
    |> list.first
  case oldest {
    Ok(#(key, _)) -> bound(drop(blobs, key))
    Error(Nil) -> blobs
  }
}

fn update(
  value: Dynamic,
  path: List(String),
  change: fn(Dynamic) -> Dynamic,
) -> Dynamic {
  case path {
    [] -> change(value)
    [name, ..rest] ->
      case decode.run(value, decode.at([name], decode.dynamic)) {
        Ok(inner) ->
          maps_put(dynamic.string(name), update(inner, rest, change), value)
        Error(_) -> value
      }
  }
}

@external(erlang, "maps", "put")
fn maps_put(key: Dynamic, value: Dynamic, map: Dynamic) -> Dynamic
