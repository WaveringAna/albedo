//// The image store keeps one payload per distinct image while any
//// transcript row names it, and drops it, with its thumbnails and profile
//// copies, when the last session naming it is deleted. A defect here loses
//// an image another session still shows, or keeps payloads forever. The
//// model is the multiset of images each live session's rows name.

import albedo/records/history/conversation
import albedo/records/storage/images as stored_images
import albedo/records/storage/sessions/family
import albedo/runtime
import albedo_clock
import albedo_model as types
import albedo_property
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/set
import qcheck.{type Generator}
import sqlight

type Op {
  /// A user row in `session` with these images, repeats included.
  Commit(session: Int, images: List(Int))
  Delete(session: Int)
  /// A thumbnail and a profile copy for every stored payload.
  Derive
}

const sessions = ["a", "b", "c"]

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn payloads_live_exactly_while_a_session_names_them_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  use ops <- albedo_property.run(
    120,
    qcheck.generic_list(op(), qcheck.bounded_int(1, 14)),
  )
  // Each case starts with no sessions and no payloads.
  list.each(sessions, fn(session) { delete(ledger, session) })
  let model =
    list.fold(ops, dict.new(), fn(model, op) {
      let model = step(ledger, model, op)
      check(ledger, model)
      model
    })
  let _ = model
  Nil
}

/// Images each live session's rows name, by session.
type Model =
  Dict(String, List(Int))

fn step(ledger: store.Store, model: Model, op: Op) -> Model {
  case op {
    Commit(session:, images:) -> {
      let session = name(session)
      case dict.has_key(model, session) {
        True -> Nil
        False -> {
          let assert Ok(_) = conversation.create(ledger, info(session))
          Nil
        }
      }
      let input = types.UserImage("look", list.map(images, image))
      let assert Ok(_) =
        conversation.commit(ledger, session, [input], session_info.Idle)
      dict.upsert(model, session, fn(found) {
        case found {
          option.Some(named) -> list.append(named, images)
          None -> images
        }
      })
    }
    Delete(session:) -> {
      let session = name(session)
      case dict.has_key(model, session) {
        True -> {
          delete(ledger, session)
          dict.delete(model, session)
        }
        False -> model
      }
    }
    Derive -> {
      save_derivatives(ledger)
      model
    }
  }
}

fn save_derivatives(ledger: store.Store) -> Nil {
  list.each(hashes(ledger), fn(hash) {
    let assert Ok(_) =
      stored_images.save_thumbnail(ledger, hash, 64, "image/png", <<1>>)
    let assert Ok(_) =
      stored_images.save_copy(
        ledger,
        hash,
        "profile",
        Ok(stored_images.Derived("image/png", <<2>>, 1, 1)),
        None,
      )
  })
}

/// One stored payload per distinct image a live session names; every
/// session reads its images back; derived rows exist only for stored ones.
fn check(ledger: store.Store, model: Model) -> Nil {
  let named = dict.values(model) |> list.flatten |> set.from_list
  assert list.length(hashes(ledger)) == set.size(named)
  dict.each(model, fn(session, images) {
    let assert Ok(entries) = conversation.load_entries(ledger, session)
    let read =
      list.flat_map(entries, fn(entry) {
        case entry.input {
          types.UserImage(_, stored) ->
            list.map(stored, fn(image) {
              let assert types.StoredData(read:, ..) = types.image_data(image)
              let assert Ok(data) = read()
              data
            })
          _ -> []
        }
      })
    assert read == list.map(images, data)
  })
  assert count(
      ledger,
      "SELECT count(*) FROM image_thumbnails WHERE hash NOT IN (SELECT hash FROM images)",
    )
    == 0
  assert count(
      ledger,
      "SELECT count(*) FROM image_copies WHERE source NOT IN (SELECT hash FROM images)",
    )
    == 0
}

fn delete(ledger: store.Store, session: String) -> Nil {
  case conversation.capture(ledger, session) {
    Error(_) -> Nil
    Ok(captured) -> {
      let assert Ok(claim) =
        family.claim_deletion(
          ledger,
          family.DeletionRequest(
            session,
            captured.configuration.revision,
            captured.family.revision,
            False,
          ),
          "delete-" <> session,
          albedo_clock.monotonic_ms() + 5000,
        )
      let assert Ok(_) = conversation.delete_claimed(ledger, session, claim, [])
      Nil
    }
  }
}

fn hashes(ledger: store.Store) -> List(String) {
  let assert Ok(found) =
    store.query(ledger, fn(db) {
      sqlight.query(
        "SELECT hash FROM images",
        db,
        [],
        decode.field(0, decode.string, decode.success),
      )
    })
  found
}

fn count(ledger: store.Store, sql: String) -> Int {
  let assert Ok([n]) =
    store.query(ledger, fn(db) {
      sqlight.query(sql, db, [], decode.field(0, decode.int, decode.success))
    })
  n
}

/// Image `n`: a payload of its own, as base64.
fn data(n: Int) -> String {
  bit_array.base64_encode(<<"pixels-":utf8, int.to_string(n):utf8>>, True)
}

fn image(n: Int) -> types.Image {
  let assert Ok(image) = types.image("image/png", data(n), 1, 1, 8)
  image
}

fn info(session: String) -> conversation.Info {
  session_info.Info(
    session,
    "fixture",
    "/tmp",
    "fixture",
    "fixture",
    types.Responses,
    session_info.Idle,
    None,
    None,
    None,
    False,
    None,
    None,
    None,
  )
}

fn name(n: Int) -> String {
  let assert Ok(session) = list.drop(sessions, n % 3) |> list.first
  session
}

fn op() -> Generator(Op) {
  let session = qcheck.bounded_int(0, 2)
  qcheck.from_weighted_generators(
    #(
      4,
      qcheck.map2(
        session,
        qcheck.generic_list(qcheck.bounded_int(0, 3), qcheck.bounded_int(0, 3)),
        Commit,
      ),
    ),
    [#(2, qcheck.map(session, Delete)), #(1, qcheck.return(Derive))],
  )
}
