//// Multiplexed, bounded session and collection follows owned by one socket.

import albedo/http/event_delivery
import albedo/http/events/event_command
import albedo/http/http_iroh
import albedo/http/sessions/http_session_collection as collection
import albedo/http/sessions/http_session_stream as stream
import albedo/platform/refusal
import albedo/runtime
import albedo/session
import albedo/session/registry.{type Config, type Message}
import albedo_clock
import albedo_sdk/http_api as sdk_http_api
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import mist

type Wake {
  Wake(key: String, incarnation: Int)
  Tick
}

type Follow {
  Session(
    worker: session.Session,
    watch_key: String,
    cursor: session.Cursor,
    tail: Int,
  )
  Collection(collection.Follow)
}

type State {
  State(
    config: Config,
    registry: Subject(Message),
    host: runtime.Runtime,
    subject: Subject(Wake),
    follows: Dict(String, #(Int, Follow)),
    next: Int,
    paired: Bool,
  )
}

@external(erlang, "albedo_http_api", "stream_socket")
fn bounded_socket(connection: mist.Connection) -> Result(Nil, String)

pub fn attach(
  config: Config,
  registry: Subject(Message),
  req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case registry.host(registry) {
    Error(reason) -> sdk_http_api.fail(refusal.failure(reason))
    Ok(host) ->
      case bounded_socket(req.body) {
        Error(_) ->
          sdk_http_api.fail(
            refusal.failure(refusal.Unavailable("event socket unavailable")),
          )
        Ok(Nil) ->
          mist.websocket(
            req,
            handle,
            fn(_) {
              let subject = process.new_subject()
              let _timer = albedo_clock.send_after(subject, 15_000, Tick)
              #(
                State(
                  config,
                  registry,
                  host,
                  subject,
                  dict.new(),
                  0,
                  result.is_ok(request.get_header(req, http_iroh.signer_header)),
                ),
                Some(
                  process.new_selector()
                  |> process.select(subject),
                ),
              )
            },
            fn(state) {
              list.each(dict.values(state.follows), fn(entry) { close(entry.1) })
            },
          )
      }
  }
}

fn close(follow: Follow) -> Nil {
  case follow {
    Session(worker, key, _, _) -> stream.close(worker, key)
    Collection(follow) -> collection.close(follow)
  }
}

fn drop(state: State, key: String) -> State {
  case dict.get(state.follows, key) {
    Error(_) -> state
    Ok(#(_, follow)) -> {
      close(follow)
      State(..state, follows: dict.delete(state.follows, key))
    }
  }
}

fn send(
  connection: mist.WebsocketConnection,
  frame: String,
) -> Result(Nil, Nil) {
  event_delivery.send(frame, mist.send_text_frame(connection, _))
}

fn batch(
  connection: mist.WebsocketConnection,
  key: String,
  batch: String,
) -> Result(Nil, Nil) {
  send(
    connection,
    "{\"key\":"
      <> json.to_string(json.string(key))
      <> ",\"batch\":"
      <> batch
      <> "}",
  )
}

fn failure(
  connection: mist.WebsocketConnection,
  key: String,
  failure: sdk_http_api.Failure,
) -> Result(Nil, Nil) {
  json.object([
    #("key", json.string(key)),
    #("failure", sdk_http_api.reason(failure.code, failure.detail)),
  ])
  |> json.to_string
  |> send(connection, _)
}

fn finish(
  state: State,
  key: String,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Wake) {
  case
    send(
      connection,
      json.to_string(
        json.object([#("key", json.string(key)), #("end", json.bool(True))]),
      ),
    )
  {
    Error(_) -> mist.stop()
    Ok(_) -> mist.continue(drop(state, key))
  }
}

fn handle(
  state: State,
  message: mist.WebsocketMessage(Wake),
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Wake) {
  case message {
    mist.Text(text) -> handle_text(state, text, connection)
    mist.Custom(Tick) -> {
      let _timer = albedo_clock.send_after(state.subject, 15_000, Tick)
      pong(state, connection)
    }
    mist.Custom(Wake(key, incarnation)) ->
      handle_wake(state, key, incarnation, connection)
    mist.Binary(_) -> mist.stop()
    mist.Closed | mist.Shutdown -> mist.stop()
  }
}

fn handle_text(
  state: State,
  text: String,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Wake) {
  case event_command.parse(text) {
    Error(error) ->
      case failure(connection, event_command.error_key(text), error) {
        Error(_) -> mist.stop()
        Ok(_) -> mist.continue(state)
      }
    Ok(event_command.Ping) -> pong(state, connection)
    Ok(event_command.Stop(key)) -> finish(state, key, connection)
    Ok(event_command.Subscribe(key, target)) ->
      subscribe(state, key, target, connection)
  }
}

fn handle_wake(
  state: State,
  key: String,
  incarnation: Int,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Wake) {
  case dict.get(state.follows, key) {
    Ok(#(current, follow)) if current == incarnation ->
      deliver(state, key, incarnation, follow, connection)
    _ -> mist.continue(state)
  }
}

fn pong(
  state: State,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Wake) {
  case send(connection, "{\"type\":\"pong\"}") {
    Error(_) -> mist.stop()
    Ok(_) -> mist.continue(state)
  }
}

fn open(
  state: State,
  key: String,
  target: event_command.Target,
) -> Result(#(Follow, String), sdk_http_api.Failure) {
  let subject = state.subject
  let incarnation = state.next
  let wake = Wake(key, incarnation)
  let notify = case target, state.paired {
    // One bus wake stays latched until delivery. A short collection batch
    // compresses repeated row fields without holding up the chat's stream.
    event_command.CollectionTarget, True -> fn() {
      let _timer = albedo_clock.send_after(subject, 100, wake)
      Nil
    }
    _, _ -> fn() { process.send(subject, wake) }
  }
  case target {
    event_command.SessionTarget(id, tail, generation, sequence) -> {
      use <- bool.guard(
        tail < 0 || tail > 200,
        Error(sdk_http_api.invalid("tail is outside its allowed range")),
      )
      use after <- result.try(stream.cursor(generation, sequence))
      use worker <- result.try(
        registry.lookup(state.registry, id)
        |> result.map_error(refusal.failure),
      )
      let watch_key = int.to_string(state.next)
      stream.watch(worker, watch_key, notify)
      // Register before capture so racing events still notify the socket.
      let read =
        stream.read_batch(state.config.token, state.host, worker, after, tail)
      case read {
        Error(error) -> {
          stream.close(worker, watch_key)
          Error(error)
        }
        Ok(None) -> {
          stream.close(worker, watch_key)
          Error(refusal.unavailable("session stopped"))
        }
        Ok(Some(#(page, initial))) ->
          Ok(#(Session(worker, watch_key, page.cursor, tail), initial))
      }
    }
    event_command.CollectionTarget -> {
      // The collection's own filter checks the scope, as on a JSON read.
      use follow <- result.try(collection.open(
        state.config,
        state.host,
        [],
        notify,
      ))
      case collection.next(follow, True) {
        Ok(Some(initial)) -> Ok(#(Collection(follow), initial))
        Ok(None) -> {
          collection.close(follow)
          Error(refusal.unavailable("follow stopped"))
        }
        Error(error) -> {
          collection.close(follow)
          Error(error)
        }
      }
    }
  }
}

fn subscribe(
  state: State,
  key: String,
  target: event_command.Target,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Wake) {
  let admission = event_delivery.admit(state.follows, key)
  let state = case admission {
    Ok(_) -> drop(state, key)
    Error(_) -> state
  }
  let outcome = {
    use _ <- result.try(admission)
    open(state, key, target)
  }
  case outcome {
    Error(error) ->
      case failure(connection, key, error) {
        Error(_) -> mist.stop()
        Ok(_) -> mist.continue(State(..state, next: state.next + 1))
      }
    Ok(#(follow, initial)) -> {
      let state =
        State(
          ..state,
          follows: dict.insert(state.follows, key, #(state.next, follow)),
          next: state.next + 1,
        )
      case batch(connection, key, initial) {
        Error(_) -> {
          close(follow)
          mist.stop()
        }
        Ok(_) -> {
          acknowledge(follow, False)
          mist.continue(state)
        }
      }
    }
  }
}

fn acknowledge(follow: Follow, wake: Bool) -> Nil {
  case follow {
    Session(worker, key, cursor, _) ->
      stream.acknowledge(worker, key, cursor, wake)
    Collection(follow) -> collection.ack(follow, wake)
  }
}

fn deliver(
  state: State,
  key: String,
  incarnation: Int,
  follow: Follow,
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Wake) {
  let outcome = next_follow_batch(state, follow)
  case outcome {
    Error(error) -> {
      let sent = case follow {
        Session(_, _, cursor, _) ->
          batch(connection, key, stream.failure_batch(cursor, error))
        Collection(_) -> batch(connection, key, collection.overflow_batch())
      }
      case sent {
        Error(_) -> mist.stop()
        Ok(_) -> finish(state, key, connection)
      }
    }
    Ok(#(Session(..), None)) -> finish(state, key, connection)
    Ok(#(updated, encoded)) -> {
      let sent = case encoded {
        None -> Ok(Nil)
        Some(encoded) -> batch(connection, key, encoded)
      }
      case sent {
        Error(_) -> mist.stop()
        Ok(_) -> {
          acknowledge(updated, True)
          mist.continue(
            State(
              ..state,
              follows: dict.insert(state.follows, key, #(incarnation, updated)),
            ),
          )
        }
      }
    }
  }
}

fn next_follow_batch(
  state: State,
  follow: Follow,
) -> Result(#(Follow, option.Option(String)), sdk_http_api.Failure) {
  case follow {
    Collection(follow) ->
      collection.next(follow, False)
      |> result.map(fn(batch) { #(Collection(follow), batch) })
    Session(worker, watch_key, cursor, tail) -> {
      use read <- result.try(stream.read_batch(
        state.config.token,
        state.host,
        worker,
        Some(cursor),
        tail,
      ))
      case read {
        None -> Ok(#(follow, None))
        Some(#(page, encoded)) ->
          Ok(#(Session(worker, watch_key, page.cursor, tail), Some(encoded)))
      }
    }
  }
}
