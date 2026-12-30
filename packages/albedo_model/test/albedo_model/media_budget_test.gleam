//// A history over its clip budget keeps the newest clips that fit, the
//// newest pictures within the count, and no clip past the per-clip cap, each
//// dropped one named in a note; trimming again changes nothing. The property replays generated
//// histories against a newest-first greedy model; the examples fix the
//// boundary, the cap's wording, and which picture is the oldest one sent.

import albedo_model as types
import albedo_property
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

pub fn a_second_picture_limit_never_reopens_a_text_only_route_test() -> Nil {
  let route = types.ImageLimits(..types.any_images, media: types.chat_audio)
  assert types.takes_pictures(route)
  let two = types.limit_pictures(route, Some(2))
  assert types.limit_pictures(two, None) == two
  assert types.limit_pictures(two, Some(5)) == two
  let none = types.limit_pictures(two, Some(0))
  assert !types.takes_pictures(none)
  assert types.limit_pictures(none, Some(1)) == none
  assert none.media == route.media
}

fn clip(hash: String) -> types.Image {
  let assert Ok(image) =
    types.stored_image(
      "audio/wav",
      hash,
      types.max_clip_encoded_bytes,
      fn() { Error(Nil) },
      0,
      0,
      types.max_clip_bytes,
    )
  image
}

fn picture() -> types.Image {
  let assert Ok(image) =
    types.stored_image("image/png", "p", 1024, fn() { Error(Nil) }, 8, 8, 700)
  image
}

pub fn a_clip_past_the_wires_cap_is_left_out_test() -> Nil {
  let limits = types.ImageLimits(..types.any_images, max_clip_bytes: 20_000_000)
  let assert [types.UserImage(text, [kept])] =
    types.within_request_budget(
      [types.UserImage("both", [clip("a"), picture()])],
      limits,
    )
  assert kept == picture()
  assert text
    == "both\n[1 clip(s) omitted: this model takes clips of at most 19.1 MiB]"
  assert types.media_refusal(
      types.ImageLimits(..limits, media: ["audio/wav"]),
      clip("a"),
    )
    == Some("this model takes clips of at most 19.1 MiB, not 20 MiB")
}

pub fn clips_that_fill_the_budget_exactly_fit_test() -> Nil {
  let budget = 12_582_912
  assert types.clip_budget_refusal(budget, budget - 10, 10) == None
  assert types.clip_budget_refusal(budget, budget + 5, 0) == None
  let assert Some(reason) = types.clip_budget_refusal(budget, budget - 10, 11)
  assert reason
    == "these clips take 0 MiB, and the session's clips already hold 12 MiB of the 12 MiB one request carries"
  let assert Some(reason) =
    types.clip_budget_refusal(
      types.request_clip_budget,
      40 * 1_048_576,
      types.max_clip_encoded_bytes,
    )
  assert reason
    == "these clips take 26.7 MiB, and the session's clips already hold 40 MiB of the 64 MiB one request carries"
}

fn oldest_sent(held: Int, most: Int) -> String {
  let inputs =
    list.repeat(Nil, held)
    |> list.index_map(fn(_, at) {
      types.ToolOutput(int.to_string(at + 1), "ran", [picture()])
    })
  let limits = types.ImageLimits(..types.any_images, max_images: Some(most))
  let assert Ok(id) =
    types.within_request_budget(inputs, limits)
    |> list.find_map(fn(input) {
      case input {
        types.ToolOutput(id, _, [_]) -> Ok(id)
        _ -> Error(Nil)
      }
    })
  id
}

pub fn the_request_loses_only_its_oldest_pictures_test() -> Nil {
  let assert Ok(newest) =
    types.stored_image(
      "image/png",
      "last",
      1024,
      fn() { panic as "budgeting read a stored picture" },
      8,
      8,
      700,
    )
  let inputs = [
    types.UserImage("", [picture()]),
    types.ToolOutput("1", "ran", [picture(), clip("a"), newest]),
  ]
  let assert [types.User(first), types.ToolOutput("1", second, [audio, kept])] =
    types.without_oldest_pictures(inputs, 1500)
  assert string.contains(first, "1 image(s) omitted")
  assert string.contains(first, "await commands.shake()")
  assert second == "ran" <> first
  assert audio == clip("a")
  assert kept == newest
}

pub fn the_oldest_picture_sent_stays_until_a_batch_goes_test() -> Nil {
  assert list.map([30, 31, 32, 33, 34, 36, 37], oldest_sent(_, 30))
    == ["1", "4", "4", "4", "7", "7", "10"]
}

// Generated histories ----------------------------------------------------------

/// A clip of `size` encoded bytes and `bytes` decoded ones, or a picture.
type Media {
  Clip(size: Int, bytes: Int)
  Picture
}

fn media_generator() -> qcheck.Generator(Media) {
  let mib = 1_048_576
  let pick = fn(values: List(a)) {
    let assert [first, ..rest] = list.map(values, qcheck.return)
    qcheck.from_generators(first, rest)
  }
  qcheck.from_weighted_generators(#(1, qcheck.return(Picture)), [
    #(4, {
      use size <- qcheck.bind(
        pick([mib, 4 * mib, 9 * mib, types.max_clip_encoded_bytes]),
      )
      use large <- qcheck.map(qcheck.bool())
      Clip(size, case large {
        True -> 12 * mib
        False -> mib
      })
    }),
  ])
}

type Row {
  Said(List(Media))
  Ran(List(Media))
  Plain
}

fn row_generator() -> qcheck.Generator(Row) {
  let media = qcheck.generic_list(media_generator(), qcheck.bounded_int(0, 3))
  qcheck.from_generators(qcheck.map(media, Said), [
    qcheck.map(media, Ran),
    qcheck.return(Plain),
  ])
}

fn image(media: Media, label: String) -> types.Image {
  let assert Ok(image) = case media {
    Picture ->
      types.stored_image(
        "image/png",
        label,
        1024,
        fn() { Error(Nil) },
        8,
        8,
        700,
      )
    Clip(size, bytes) ->
      types.stored_image(
        "audio/wav",
        label,
        size,
        fn() { Error(Nil) },
        0,
        0,
        bytes,
      )
  }
  image
}

fn input(row: Row, index: Int) -> types.Input {
  let label = int.to_string(index)
  let images = fn(media: List(Media)) {
    list.index_map(media, fn(m, at) {
      image(m, label <> "." <> int.to_string(at))
    })
  }
  case row {
    Said(media) -> types.UserImage("said " <> label, images(media))
    Ran(media) ->
      types.ToolOutput("call " <> label, "ran " <> label, images(media))
    Plain -> types.User("plain " <> label)
  }
}

fn limits_generator() -> qcheck.Generator(types.ImageLimits) {
  let mib = 1_048_576
  let pick = fn(values: List(a)) {
    let assert [first, ..rest] = list.map(values, qcheck.return)
    qcheck.from_generators(first, rest)
  }
  use budget <- qcheck.bind(
    pick([0, 5 * mib, 13 * mib, types.request_clip_budget]),
  )
  use cap <- qcheck.bind(pick([10 * mib, types.max_clip_bytes]))
  use max_images <- qcheck.map(pick([None, Some(1), Some(2), Some(5)]))
  types.ImageLimits(
    ..types.any_images,
    max_images:,
    clip_budget: budget,
    max_clip_bytes: cap,
  )
}

/// The trim worked out newest first: a picture stays while newer ones leave
/// room in the count, a clip past the cap goes, and a clip stays while it
/// still fits what newer clips left.
fn model(
  inputs: List(types.Input),
  limits: types.ImageLimits,
) -> List(types.Input) {
  let #(_, trimmed) =
    list.fold(list.reverse(inputs), #(#(0, 0), []), fn(acc, input) {
      let #(spent, done) = acc
      case input {
        types.UserImage(text, images) -> {
          let #(spent, kept, note) = trim_images(images, spent, limits)
          let trimmed = case note, kept {
            "", _ -> input
            _, [] -> types.User(text <> note)
            _, _ -> types.UserImage(text <> note, kept)
          }
          #(spent, [trimmed, ..done])
        }
        types.ToolOutput(id, output, images) -> {
          let #(spent, kept, note) = trim_images(images, spent, limits)
          let trimmed = case note {
            "" -> input
            _ -> types.ToolOutput(id, output <> note, kept)
          }
          #(spent, [trimmed, ..done])
        }
        _ -> #(spent, [input, ..done])
      }
    })
  trimmed
}

fn trim_images(
  images: List(types.Image),
  spent: #(Int, Int),
  limits: types.ImageLimits,
) -> #(#(Int, Int), List(types.Image), String) {
  let #(spent, kept, large, dropped, pictures) =
    list.fold(list.reverse(images), #(spent, [], 0, 0, 0), fn(acc, image) {
      let #(#(bytes_spent, shown) as spent, kept, large, dropped, pictures) =
        acc
      let #(mime_type, _, _, bytes) = types.image_meta(image)
      case mime_type {
        "image/png" ->
          case limits.max_images {
            Some(most) if shown >= most -> #(
              spent,
              kept,
              large,
              dropped,
              pictures + 1,
            )
            _ -> #(
              #(bytes_spent, shown + 1),
              [image, ..kept],
              large,
              dropped,
              pictures,
            )
          }
        _ ->
          case bytes > limits.max_clip_bytes {
            True -> #(spent, kept, large + 1, dropped, pictures)
            False ->
              case bytes_spent + types.image_size(image) <= limits.clip_budget {
                True -> #(
                  #(bytes_spent + types.image_size(image), shown),
                  [image, ..kept],
                  large,
                  dropped,
                  pictures,
                )
                False -> #(spent, kept, large, dropped + 1, pictures)
              }
          }
      }
    })
  let note =
    note(
      large,
      "clip(s)",
      "this model takes clips of at most "
        <> types.mebibytes(limits.max_clip_bytes),
    )
    <> note(dropped, "clip(s)", "newer clips fill this request's media budget")
    <> note(
      pictures,
      "image(s)",
      "newer images fill this request's image limit",
    )
  #(spent, kept, note)
}

fn note(count: Int, what: String, why: String) -> String {
  case count {
    0 -> ""
    _ ->
      "\n[" <> int.to_string(count) <> " " <> what <> " omitted: " <> why <> "]"
  }
}

fn kept_clip_bytes(inputs: List(types.Input)) -> Int {
  list.flat_map(inputs, fn(input) {
    case input {
      types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
      _ -> []
    }
  })
  |> list.filter(fn(image) {
    string.starts_with({ types.image_meta(image) }.0, "audio/")
  })
  |> list.fold(0, fn(sum, image) { sum + types.image_size(image) })
}

fn kept_pictures(inputs: List(types.Input)) -> Int {
  list.flat_map(inputs, fn(input) {
    case input {
      types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
      _ -> []
    }
  })
  |> list.count(fn(image) { types.media_kind(image) == types.Picture })
}

pub fn a_trimmed_history_keeps_the_newest_clips_that_fit_test() -> Nil {
  let cases =
    qcheck.tuple2(
      qcheck.generic_list(row_generator(), qcheck.bounded_int(0, 6)),
      limits_generator(),
    )
  use #(rows, limits) <- albedo_property.run(300, cases)
  let inputs = list.index_map(rows, input)
  let trimmed = types.within_request_budget(inputs, limits)
  trimmed |> should_equal(model(inputs, limits))
  { kept_clip_bytes(trimmed) <= limits.clip_budget } |> should_equal(True)
  case limits.max_images {
    Some(most) -> { kept_pictures(trimmed) <= most } |> should_equal(True)
    None -> kept_pictures(trimmed) |> should_equal(kept_pictures(inputs))
  }
  types.within_request_budget(trimmed, limits) |> should_equal(trimmed)
}

fn should_equal(a: a, b: a) -> Nil {
  assert a == b
}
