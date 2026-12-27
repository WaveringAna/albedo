//// Preflight and activation compare each session’s requested profile and
//// model with the profiles reported by the target.

import albedo/generated/sql/records/transfer/moves_sql
import albedo/records/transfer/relays
import albedo/records/transfer/transfers.{type Refusal, Refusal}
import albedo_sdk/family
import albedo_sdk/storage
import albedo_sdk/store
import albedo_wire_http as http
import albedo_wire_operations as ops
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// Whether one session of a move can run on the target: its profile there
/// offering its model, else why not and which other profiles there offer it.
pub type RunsThere {
  RunsThere(
    session: String,
    name: String,
    ok: Bool,
    profile: String,
    model: String,
    reason: Option(String),
    alternatives: List(String),
  )
}

/// Each session's (id, profile, model): the profile `profiles` maps it to,
/// else the one its row names. A row from before sessions kept one names
/// none, and the target's own default for it need not be this daemon's.
pub fn wanted(
  ledger: store.Store,
  sessions: List(String),
  profiles: List(#(String, String)),
) -> Result(List(#(String, String, String)), String) {
  store.reading(ledger, wanted_in(_, sessions, profiles))
}

/// Checkpoint activation must name the profile in the exported snapshot.
pub fn wanted_in(
  db: sqlight.Connection,
  sessions: List(String),
  profiles: List(#(String, String)),
) -> Result(List(#(String, String, String)), String) {
  let ids = json.to_string(json.array(sessions, json.string))
  use rows <- result.map(moves_sql.wanted(db:, param: ids))
  use session <- list.filter_map(sessions)
  use row <- result.map(list.find(rows, fn(row) { row.id == session }))
  let profile = list.key_find(profiles, session) |> result.unwrap(row.provider)
  #(session, profile, row.model)
}

/// The target's check reads table columns and lists each profile's models
/// within one first fetch (8 s).
const preflight_check_ms = 10_000

/// Checks the export shape and each session's profile without staging the move.
pub fn check(
  ledger: store.Store,
  relay: relays.Relay,
  host: String,
  segments: List(transfers.Entry),
  wants: List(#(String, String, String)),
) -> Result(#(List(RunsThere), Option(String)), relays.Trouble) {
  use #(fits, takes_unfit) <- result.try(
    relays.ask(
      relay,
      host,
      ops.op_check_transfer_shape,
      [],
      http.json_body(transfers.encode_shape(segments, wants)),
      preflight_check_ms,
      {
        use fits <- decode.field("sessions", decode.list(fit_decoder()))
        // A daemon from before it took such sessions does not say.
        use takes_unfit <- decode.optional_field(
          "takes_unfit",
          False,
          decode.bool,
        )
        decode.success(#(fits, takes_unfit))
      },
    )
    |> result.map_error(fn(trouble) {
      case trouble {
        relays.Refused(refusal) -> relays.Refused(relays.checked(refusal))
        _ -> trouble
      }
    }),
  )
  let runs = runs_there(ledger, host, wants, fits)
  Ok(#(runs, blocked(host, runs, takes_unfit)))
}

/// Why the target would refuse sessions it can't run and has no other
/// profile for. One that takes them (`takes_unfit`) still refuses a session
/// that names no profile, which would run there on whatever profile is
/// active instead of waiting.
fn blocked(
  host: String,
  runs: List(RunsThere),
  takes_unfit: Bool,
) -> Option(String) {
  let #(unnamed, named) = list.partition(runs, fn(run) { run.profile == "" })
  let nameless =
    cannot_run(unnamed)
    |> option.map(string.append(_, ": choose its model with /model first"))
  use <- option.lazy_or(nameless)
  use <- bool.guard(takes_unfit, None)
  use reason <- option.map(cannot_run(named))
  reason
  <> ": sign in there first, or update albedo on "
  <> host
  <> " to move without it"
}

/// The reason of the first session that can't run there and has no other
/// profile to run on.
fn cannot_run(runs: List(RunsThere)) -> Option(String) {
  list.find_map(runs, fn(run) {
    case run.ok, run.alternatives, run.reason {
      False, [], Some(reason) -> Ok(reason)
      _, _, _ -> Error(Nil)
    }
  })
  |> option.from_result
}

/// One session's fit as a target answers it: (session, ok, problem,
/// alternatives).
fn fit_decoder() -> decode.Decoder(
  #(String, Bool, Option(String), List(String)),
) {
  use session <- decode.field("session_id", decode.string)
  use ok <- decode.field("ok", decode.bool)
  use problem <- decode.field("problem", decode.optional(decode.string))
  use alternatives <- decode.field("alternatives", decode.list(decode.string))
  decode.success(#(session, ok, problem, alternatives))
}

/// Whether each of `wants` can run on `host`, as the target's `fits` say.
fn runs_there(
  ledger: store.Store,
  host: String,
  wants: List(#(String, String, String)),
  fits: List(#(String, Bool, Option(String), List(String))),
) -> List(RunsThere) {
  list.map(wants, fn(want) {
    let #(session, profile, model) = want
    let #(ok, problem, alternatives) =
      list.find_map(fits, fn(found) {
        case found.0 == session {
          True -> Ok(#(found.1, found.2, found.3))
          False -> Error(Nil)
        }
      })
      |> result.unwrap(#(False, Some("no_profile"), []))
    let reason = case ok, problem {
      True, _ -> None
      False, _ if profile == "" -> Some("the session names no provider profile")
      False, Some("no_model") ->
        Some(
          host
          <> "'s "
          <> profile
          <> " profile does not list "
          <> model
          <> " and may refuse it",
        )
      False, _ -> Some(host <> " has no " <> profile <> " profile")
    }
    RunsThere(
      session,
      family.name_of(storage.host(ledger), session),
      ok,
      profile,
      model,
      reason,
      alternatives,
    )
  })
}

/// The refusal of a move whose session can't run on the target, naming the
/// first such session from the fits the target's 422 carries. A session the
/// move switches to another profile comes first: a target that takes the rest
/// as they are refuses only those.
pub fn activation_refusal(
  ledger: store.Store,
  host: String,
  wants: List(#(String, String, String)),
  switched: List(#(String, String)),
  answer: #(Int, BitArray),
  detail: String,
) -> Refusal {
  let fits =
    bit_array.to_string(answer.1)
    |> result.try(fn(text) {
      json.parse(
        text,
        decode.field("sessions", decode.list(fit_decoder()), decode.success),
      )
      |> result.replace_error(Nil)
    })
    |> result.unwrap([])
  let #(first, rest) =
    runs_there(ledger, host, wants, fits)
    |> list.filter(fn(run) { !run.ok })
    |> list.partition(fn(run) {
      result.is_ok(list.key_find(switched, run.session))
    })
  case fits, list.first(list.append(first, rest)) {
    [_, ..], Ok(run) ->
      Refusal(
        "profile_unavailable",
        run.name
          <> " ("
          <> run.session
          <> "): "
          <> option.unwrap(run.reason, "it can't run there"),
      )
    _, _ -> Refusal("profile_unavailable", detail)
  }
}
