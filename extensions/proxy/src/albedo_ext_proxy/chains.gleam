//// The responses the Responses route answered with `store`, kept so a later
//// request that names one as `previous_response_id` sends only its new
//// input. A row holds what one request added and what its reply said,
//// linked to the response before it, so reading a chain walks the links
//// instead of every row copying the conversation.

import albedo_bytes/term
import albedo_bytes/term_codec
import albedo_env/log
import albedo_ext_proxy/generated/sql/chains_sql
import albedo_model as types
import albedo_sdk/storage
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// The tables the chains keep.
pub const tables = ["proxy_responses"]

/// A response unused this long is deleted the next time one is saved: 30
/// days. Continuing a chain uses every response in it.
const kept_seconds = 2_592_000

/// Continuing refreshes a response's last use at most this often, so a long
/// chain is not rewritten on every request.
const touch_seconds = 86_400

/// One kept response.
pub type Response {
  Response(
    id: String,
    previous: Option(String),
    /// The profile that answered; its native output replays only to it.
    profile: String,
    /// The leading system and developer messages of a chain's first input,
    /// which every later request of the chain reads as instructions.
    system: Option(String),
    /// What a provider's kept conversation depends on (`fingerprint`).
    fingerprint: String,
    /// The provider's id for this reply when the provider kept the
    /// conversation, so the next request can continue there.
    thread: Option(String),
    /// What this request added.
    input: List(Added),
    /// The reply's native output.
    output: List(types.ReplayItem),
  )
}

/// One thing a request added to its conversation.
pub type Added {
  /// An input, portable to every profile.
  Said(input: types.Input)
  /// A reply of an earlier chain that the client sent back, by the response
  /// that holds its native output, with the portable form it falls back to.
  Echoed(response: String, portable: List(types.Input))
}

/// The native output of kept responses, by response id: entries tagged with
/// the profile that produced them.
pub type Outputs =
  Dict(String, List(transcript.Entry))

/// Why a chain cannot be continued.
pub type Missing {
  /// No kept response answers the id: it was never stored, went unused for
  /// 30 days, or an earlier response of its chain did.
  NotFound(id: String)
  /// A kept response did not read back.
  Damaged(id: String)
  /// The store could not be read.
  Unavailable(reason: String)
}

pub fn describe(missing: Missing) -> String {
  case missing {
    NotFound(id) -> "Previous response with id '" <> id <> "' not found."
    Damaged(id) -> "Previous response with id '" <> id <> "' did not read back."
    Unavailable(reason) -> "kept responses are unavailable: " <> reason
  }
}

/// Keeps `response`, and deletes the responses unused for `kept_seconds`.
pub fn save(
  storage: storage.Storage,
  response: Response,
  now: Int,
) -> Result(Nil, String) {
  let input = pack_added(response.input)
  let output =
    pack(
      list.map(response.output, fn(item) {
        transcript_codec.pack(types.Replay(item))
      }),
    )
  storage.writing(storage, fn(db) {
    use <- storage.transaction(db)
    use _ <- result.try(chains_sql.delete_unused(
      db:,
      cutoff: now - kept_seconds,
    ))
    chains_sql.insert_response(
      db:,
      id: response.id,
      previous: response.previous,
      profile: response.profile,
      system: response.system,
      fingerprint: response.fingerprint,
      thread: response.thread,
      input:,
      output:,
      now:,
    )
  })
}

/// The chain ending at `id`, oldest first, marking every response in it used.
/// A response unused for `kept_seconds` ends the chain whether or not a save
/// has deleted it yet, so reading never brings it back.
pub fn chain(
  storage: storage.Storage,
  id: String,
  now: Int,
) -> Result(List(Response), Missing) {
  storage.writing(storage, fn(db) {
    use <- storage.transaction(db)
    use rows <- result.try(chains_sql.chain_ending(
      db:,
      id:,
      cutoff: now - kept_seconds,
    ))
    case rows {
      // The first row must start the chain: a row that names a previous one
      // the store no longer has, or no longer keeps, lost its earlier turns.
      [] | [chains_sql.ChainRow(previous: Some(_), ..), ..] -> Ok(None)
      rows -> {
        let ids =
          json.array(rows, fn(row) { json.string(row.id) }) |> json.to_string
        chains_sql.touch_responses(db:, now:, ids:, stale: now - touch_seconds)
        |> result.replace(Some(rows))
      }
    }
  })
  |> result.map_error(Unavailable)
  |> result.try(fn(found) {
    case found {
      None -> Error(NotFound(id))
      Some(rows) -> list.try_map(rows, read)
    }
  })
}

/// The native output of each response in `ids` that is still kept, marking
/// those responses used.
pub fn outputs(
  storage: storage.Storage,
  ids: List(String),
  now: Int,
) -> Result(Outputs, Missing) {
  use <- bool.guard(ids == [], Ok(dict.new()))
  let ids = json.array(list.unique(ids), json.string) |> json.to_string
  use rows <- result.try(
    storage.writing(storage, fn(db) {
      use <- storage.transaction(db)
      use rows <- result.try(chains_sql.outputs_named(
        db:,
        ids:,
        cutoff: now - kept_seconds,
      ))
      chains_sql.touch_responses(db:, now:, ids:, stale: now - touch_seconds)
      |> result.replace(rows)
    })
    |> result.map_error(Unavailable),
  )
  list.try_map(rows, fn(row) {
    unpack_output(row.output)
    |> result.map(fn(output) { #(row.id, native(output, row.profile)) })
    |> result.replace_error(Damaged(row.id))
  })
  |> result.map(dict.from_list)
}

/// The responses whose output the requests of `chain` sent back.
pub fn echoes(chain: List(Response)) -> List(String) {
  list.flat_map(chain, fn(response) { response.input })
  |> list.filter_map(fn(added) {
    case added {
      Echoed(response:, ..) -> Ok(response)
      Said(_) -> Error(Nil)
    }
  })
}

/// The conversation a chain holds, as history: what each request added, then
/// its reply's output tagged with the profile that produced it. `outputs`
/// holds what the chain `echoes`.
pub fn history(
  chain: List(Response),
  outputs: Outputs,
) -> List(transcript.Entry) {
  list.flat_map(chain, fn(response) {
    list.append(
      list.flat_map(response.input, added_entries(_, outputs)),
      native(response.output, response.profile),
    )
  })
}

/// What one added item replays as. A reply whose response is gone replays
/// portably, without the reasoning only its native output holds.
pub fn added_entries(added: Added, outputs: Outputs) -> List(transcript.Entry) {
  case added {
    Said(input) -> [entry(input, None)]
    Echoed(response, portable) ->
      dict.get(outputs, response)
      |> result.lazy_unwrap(fn() {
        log.warning("proxy replays a reply portably: no response " <> response)
        list.map(portable, entry(_, None))
      })
  }
}

fn native(
  output: List(types.ReplayItem),
  profile: String,
) -> List(transcript.Entry) {
  list.map(output, fn(item) { entry(types.Replay(item), Some(profile)) })
}

fn entry(input: types.Input, provider: Option(String)) -> transcript.Entry {
  transcript.Entry(input, None, provider, None, None, None, False)
}

/// The row `response` is kept as: its input and output as packed
/// transcript rows, each list compressed.
pub fn row(response: Response) -> chains_sql.ChainRow {
  chains_sql.ChainRow(
    response.id,
    response.previous,
    response.profile,
    response.system,
    response.fingerprint,
    response.thread,
    pack_added(response.input),
    pack(
      list.map(response.output, fn(item) {
        transcript_codec.pack(types.Replay(item))
      }),
    ),
  )
}

/// The response a kept row holds.
pub fn read(row: chains_sql.ChainRow) -> Result(Response, Missing) {
  let unpacked = {
    use input <- result.try(unpack_added(row.input))
    use output <- result.map(unpack_output(row.output))
    Response(
      row.id,
      row.previous,
      row.profile,
      row.system,
      row.fingerprint,
      row.thread,
      input,
      output,
    )
  }
  result.replace_error(unpacked, Damaged(row.id))
}

/// Transcript rows, packed as one compressed list.
fn pack(rows: List(BitArray)) -> BitArray {
  term_codec.encode_compressed(rows, 6)
}

fn unpack_output(bytes: BitArray) -> Result(List(types.ReplayItem), Nil) {
  use rows <- result.try(unpack(bytes, decode.bit_array))
  list.try_map(rows, fn(row) {
    case unpack_input(row) {
      Ok(types.Replay(item)) -> Ok(item)
      _ -> Error(Nil)
    }
  })
}

/// A saved item of a request's input: a packed transcript row, or an echoed
/// response's id with its packed rows.
type Packed {
  PackedSaid(row: BitArray)
  PackedEcho(response: String, rows: List(BitArray))
}

fn pack_added(added: List(Added)) -> BitArray {
  list.map(added, fn(added) {
    case added {
      Said(input) -> term.to_dynamic(transcript_codec.pack(input))
      Echoed(response, portable) ->
        term.to_dynamic(#(response, list.map(portable, transcript_codec.pack)))
    }
  })
  |> term_codec.encode_compressed(6)
}

fn unpack_added(bytes: BitArray) -> Result(List(Added), Nil) {
  let echo_decoder = {
    use response <- decode.field(0, decode.string)
    use rows <- decode.field(1, decode.list(decode.bit_array))
    decode.success(PackedEcho(response, rows))
  }
  use items <- result.try(unpack(
    bytes,
    decode.one_of(decode.map(decode.bit_array, PackedSaid), [echo_decoder]),
  ))
  list.try_map(items, fn(item) {
    case item {
      PackedSaid(row) -> unpack_input(row) |> result.map(Said)
      PackedEcho(response, rows) ->
        list.try_map(rows, unpack_input) |> result.map(Echoed(response, _))
    }
  })
}

fn unpack_input(row: BitArray) -> Result(types.Input, Nil) {
  transcript_codec.unpack(row, fn(_) { Error(Nil) })
}

fn unpack(bytes: BitArray, item: decode.Decoder(a)) -> Result(List(a), Nil) {
  use term <- result.try(term_codec.decode_safe(bytes))
  decode.run(term, decode.list(item)) |> result.replace_error(Nil)
}
