//// Gives transcripts their vectors in the background. A session begins when its
//// whole transcript is first asked about, newest rows first, and later rows
//// follow as its turns end. One process does it for every session, one request
//// at a time, and nothing waits for it.
////
//// When the endpoint fails it tries again a few times, more and more slowly,
//// and then waits for the next question or turn.

import albedo_clock
import albedo_ext_ask/embeddings
import albedo_ext_ask/vector
import albedo_ext_ask/vectors.{type Progress, Progress}
import albedo_process/actor_call
import albedo_sdk/log
import albedo_sdk/passages.{type Passage}
import albedo_sdk/retrieval
import albedo_sdk/search
import albedo_sdk/storage
import albedo_sdk/supervisor_owner
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string

/// About how many passages one request and one transaction hold.
const batch = 128

const attempts = 5

const retry_ms = 30_000

pub opaque type Filler {
  Filler(name: process.Name(Message))
}

type Finders =
  fn() -> Result(retrieval.Finders, String)

type Message {
  Asked(session: String, finders: Finders)
  TurnEnded(session: String)
  Changed
  Step
}

type State {
  State(
    self: Subject(Message),
    storage: storage.Storage,
    /// Whether the choice of model may have changed since `retire`. True at
    /// first, but nothing is read until there is work: extensions start before
    /// core has made its tables.
    changed: Bool,
    /// The sessions asked about since the daemon started.
    known: Dict(String, Finders),
    /// Those that may have rows without vectors.
    waiting: List(String),
    /// Whether a `Step` is on its way.
    stepping: Bool,
    failures: Int,
  )
}

/// Starts the process under a supervisor that ends with the store.
pub fn start(storage: storage.Storage) -> Result(Filler, String) {
  let filler = Filler(process.new_name("albedo_ask_filler"))
  supervisor_owner.start(
    storage.owner(storage),
    fn() {
      supervisor.new(supervisor.OneForOne)
      |> supervisor.add(
        // A request can outlast any shutdown, and nothing is lost with it.
        supervision.worker(fn() { run(filler, storage) })
        |> supervision.timeout(0),
      )
      |> supervisor.start
      |> result.map(fn(started) { started.pid })
      |> result.map_error(string.inspect)
    },
    storage.stop_before_close(storage, _),
  )
  |> result.replace(filler)
}

fn run(
  filler: Filler,
  storage: storage.Storage,
) -> Result(actor.Started(Nil), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    actor.initialised(State(self, storage, True, dict.new(), [], False, 0))
    |> Ok
  })
  |> actor.named(filler.name)
  |> actor.on_message(handle)
  |> actor.start
}

/// `session`'s whole transcript was asked about, so its rows need vectors.
pub fn asked(filler: Filler, session: String, finders: Finders) -> Nil {
  send(filler, Asked(session, finders))
}

/// `session` may have new rows, which get vectors if it was asked about. What
/// a deleted session left goes now too.
pub fn turn_ended(filler: Filler, session: String) -> Nil {
  send(filler, TurnEnded(session))
}

/// Another model may have been chosen.
pub fn changed(filler: Filler) -> Nil {
  send(filler, Changed)
}

fn send(filler: Filler, message: Message) -> Nil {
  actor_call.try_send(process.named_subject(filler.name), message)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Asked(session, finders) -> {
      let known = dict.insert(state.known, session, finders)
      let _begun = log_failure(begin(state.storage, session))
      State(..state, known:) |> queue(session)
    }
    TurnEnded(session) ->
      case dict.has_key(state.known, session) {
        True -> queue(state, session)
        False -> wake(state)
      }
    Changed -> wake(State(..state, changed: True))
    Step -> State(..state, stepping: False) |> retire |> step
  }
  |> actor.continue
}

fn log_failure(outcome: Result(a, String)) -> Result(a, String) {
  use reason <- result.map_error(outcome)
  log.warning("transcript vectors: " <> reason)
  reason
}

fn queue(state: State, session: String) -> State {
  let waiting =
    list.append(list.filter(state.waiting, fn(other) { other != session }), [
      session,
    ])
  wake(State(..state, waiting:))
}

fn wake(state: State) -> State {
  use <- bool.guard(state.stepping, state)
  process.send(state.self, Step)
  State(..state, stepping: True)
}

fn begin(storage: storage.Storage, session: String) -> Result(Nil, String) {
  use pick <- result.try(embeddings.picked())
  case pick {
    None -> Ok(Nil)
    Some(model) -> {
      use last <- result.try(search.last_row(storage, session))
      vectors.begin(storage, session, model, last)
    }
  }
}

/// Drops the sessions that have another model's vectors.
fn retire(state: State) -> State {
  use <- bool.guard(!state.changed, state)
  let retired = {
    use pick <- result.try(embeddings.picked())
    option.unwrap(pick, vectors.Model("", ""))
    |> vectors.retire_others(state.storage, _)
  }
  State(..state, changed: result.is_error(log_failure(retired)))
}

/// One page of deletion, or one batch of the session that waited longest.
fn step(state: State) -> State {
  case vectors.collect(state.storage), state.waiting {
    Ok(True), _ -> wake(state)
    _, [] -> state
    _, [session, ..rest] ->
      case fill(state, session) {
        Ok(more) -> {
          let waiting = case more {
            True -> list.append(rest, [session])
            False -> rest
          }
          wake(State(..state, waiting:, failures: 0))
        }
        Error(reason) -> failed(state, reason)
      }
  }
}

fn failed(state: State, reason: String) -> State {
  let failures = state.failures + 1
  case failures < attempts {
    True -> {
      let _timer =
        albedo_clock.send_after(state.self, retry_ms * failures, Step)
      State(..state, stepping: True, failures:)
    }
    False -> {
      log.warning("transcript vectors wait for the next question: " <> reason)
      State(..state, waiting: [], failures: 0)
    }
  }
}

/// Gives the next batch of `session`'s rows vectors: newer ones than it has,
/// then older ones. Answers whether there may be more.
fn fill(state: State, session: String) -> Result(Bool, String) {
  use pick <- result.try(embeddings.picked())
  case pick, dict.get(state.known, session) {
    Some(model), Ok(finders) -> {
      use progress <- result.try(vectors.progress(state.storage, session, model))
      case progress {
        None -> Ok(False)
        Some(at) -> fill_from(state.storage, session, model, finders, at)
      }
    }
    _, _ -> Ok(False)
  }
}

fn fill_from(
  storage: storage.Storage,
  session: String,
  model: vectors.Model,
  finders: Finders,
  at: Progress,
) -> Result(Bool, String) {
  use next <- result.try(next(storage, session, at))
  use <- bool.guard(next.rows == [], Ok(False))
  use finders <- result.try(finders())
  use embed <- result.try(embeddings.embedder(finders.embedders, model))
  vectors.cover(storage, model, at, next.progress, next.rows, in_requests(
    embed,
    _,
  ))
  |> result.replace(True)
}

type Next {
  Next(rows: List(#(Int, List(Passage))), progress: Progress)
}

fn next(
  storage: storage.Storage,
  session: String,
  at: Progress,
) -> Result(Next, String) {
  use newer <- result.try(
    search.walk(storage, session, at.high, search.Newer, batch)
    |> result.map(up_to_batch(_, batch)),
  )
  case list.last(newer) {
    Ok(#(seq, _)) -> Ok(Next(newer, Progress(..at, high: seq)))
    Error(Nil) -> {
      use older <- result.map(
        search.walk(storage, session, at.low + 1, search.Older, batch)
        |> result.map(up_to_batch(_, batch)),
      )
      let low = case list.last(older) {
        Ok(#(seq, _)) -> seq - 1
        Error(Nil) -> at.low
      }
      Next(older, Progress(..at, low:))
    }
  }
}

/// The first rows until their passages come to `room`.
fn up_to_batch(
  rows: List(#(Int, List(Passage))),
  room: Int,
) -> List(#(Int, List(Passage))) {
  case rows {
    [row, ..rest] if room > 0 -> [
      row,
      ..up_to_batch(rest, room - list.length(row.1))
    ]
    _ -> []
  }
}

/// A single row can hold more passages than a server takes at once.
fn in_requests(
  embed: embeddings.Embed,
  texts: List(String),
) -> Result(List(retrieval.Vector), String) {
  list.sized_chunk(texts, batch)
  |> list.try_map(fn(texts) {
    embed(retrieval.Texts(retrieval.Document, vector.numbers, texts))
  })
  |> result.map(list.flatten)
}
