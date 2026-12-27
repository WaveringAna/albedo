//// The journal records decisions. Replaying a command never performs a tool call.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/json
import gleam/result

pub opaque type State {
  // Existing snapshots keep this constructor until the first authority write.
  State(pending_count: Int, sessions: Dict(String, Session))
  WithAuthorities(
    pending_count: Int,
    sessions: Dict(String, Session),
    authorities: Dict(String, #(Int, String)),
  )
}

type Session {
  Session(pending: String, checkpoint: String, entries: Dict(String, Entry))
}

type Entry {
  Entry(proposal: Proposal, revision: Int)
}

type Proposal {
  Proposal(kind: String, payload: String, effect: String)
}

pub fn new() -> State {
  State(0, dict.new())
}

fn authorities(state: State) -> Dict(String, #(Int, String)) {
  case state {
    State(..) -> dict.new()
    WithAuthorities(authorities:, ..) -> authorities
  }
}

pub fn authority(id: String, state: State) -> #(Int, String) {
  dict.get(authorities(state), id) |> result.unwrap(#(0, "null"))
}

pub fn replace_authority(
  state: State,
  id: String,
  expected: Int,
  value: String,
) -> #(State, #(String, Int)) {
  let #(revision, _) = authority(id, state)
  case bit_array.byte_size(bit_array.from_string(value)) {
    size if size > 16_384 -> #(state, #("proposal exceeds 16 KiB", 0))
    _ if revision != expected -> #(state, #("stale authority revision", 0))
    _ -> {
      let next = revision + 1
      let records = dict.insert(authorities(state), id, #(next, value))
      let updated =
        WithAuthorities(state.pending_count, state.sessions, records)
      #(updated, #("committed", next))
    }
  }
}

fn session(state: State, id: String) -> Session {
  dict.get(state.sessions, id)
  |> result.unwrap(Session("", "", dict.new()))
}

pub fn query(
  id: String,
  key: String,
  epoch: Int,
  leader: String,
  state: State,
) -> String {
  let stream = session(state, id)
  let entry = case dict.get(stream.entries, key) {
    Ok(existing) ->
      json.object([
        #("kind", json.string(existing.proposal.kind)),
        #("payload", json.string(existing.proposal.payload)),
        #("effect", json.string(existing.proposal.effect)),
        #("revision", json.int(existing.revision)),
      ])
    Error(_) -> json.null()
  }
  json.object([
    #("leader", json.string(leader)),
    #("epoch", json.int(epoch)),
    #("pending_count", json.int(state.pending_count)),
    #("revision", json.int(dict.size(stream.entries))),
    #("pending", json.string(stream.pending)),
    #("checkpoint", json.string(stream.checkpoint)),
    #("entry", entry),
  ])
  |> json.to_string
}

pub fn append(
  state: State,
  term: Int,
  epoch: Int,
  id: String,
  key: String,
  kind: String,
  payload: String,
  effect: String,
) -> #(State, #(String, Int)) {
  let stream = session(state, id)
  let proposal = Proposal(kind, payload, effect)
  case dict.get(stream.entries, key) {
    _ if epoch != term -> #(state, #("stale epoch", 0))
    Ok(existing) if existing.proposal == proposal -> #(
      state,
      #("duplicate", existing.revision),
    )
    Ok(_) -> #(state, #("key conflict", 0))
    Error(_) ->
      case advance(stream, proposal, key) {
        Error(reason) -> #(state, #(reason, 0))
        Ok(#(next, delta)) -> {
          let revision = dict.size(stream.entries) + 1
          let entry = Entry(proposal, revision)
          let next =
            Session(..next, entries: dict.insert(stream.entries, key, entry))
          let count = state.pending_count + delta
          let sessions = dict.insert(state.sessions, id, next)
          let updated = case state {
            State(..) -> State(count, sessions)
            WithAuthorities(..) ->
              WithAuthorities(..state, pending_count: count, sessions:)
          }
          #(updated, #("committed", revision))
        }
      }
  }
}

fn advance(
  stream: Session,
  proposal: Proposal,
  key: String,
) -> Result(#(Session, Int), String) {
  let Proposal(kind, payload, effect) = proposal
  case kind {
    "receipt" if effect != "" && effect == stream.pending ->
      Ok(#(Session(..stream, pending: ""), -1))
    "receipt" -> Error("no matching pending effect")
    _ if stream.pending != "" -> Error("receipt required")
    "pending" -> Ok(#(Session(..stream, pending: key), 1))
    "checkpoint" -> Ok(#(Session(..stream, checkpoint: payload), 0))
    "event" -> Ok(#(stream, 0))
    _ -> Error("unknown proposal")
  }
}
