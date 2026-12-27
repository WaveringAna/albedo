//// Defects: typing shown while no turn runs (an idle bot spamming
//// Discord), or before the turn's model answers (while it prepares, waits
//// on the provider, or restarts), in a channel whose message the turn has
//// not read, again before `refresh_ms` (spam) or not again within it (the
//// indicator lapses mid-turn), after the bot sent there, after the turn
//// ended, or in a later turn for a letter an earlier turn read.

import albedo_ext_discord/gateway/typing
import albedo_property
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/set.{type Set}
import qcheck.{type Generator}

type Op {
  /// A letter for one of three channels reaches the inbox.
  Post(channel: Int)
  /// The inbox hands the oldest waiting letter to the turn.
  Read
  Start
  /// The turn's model begins to answer.
  Respond
  End
  Sent(channel: Int)
  /// Time passes, then the manager asks what is due.
  Tick(ms: Int)
}

fn ops() -> List(#(Int, Generator(Op))) {
  let channel = qcheck.bounded_int(1, 3)
  [
    #(3, qcheck.map(channel, Post)),
    #(3, qcheck.return(Read)),
    #(1, qcheck.return(Start)),
    #(1, qcheck.return(Respond)),
    #(1, qcheck.return(End)),
    #(1, qcheck.map(channel, Sent)),
    #(5, qcheck.map(qcheck.bounded_int(0, 9000), Tick)),
  ]
}

type Model {
  Model(
    typing: typing.Typing,
    now: Int,
    next: Int,
    /// Letters the inbox still holds, oldest first, with their channels.
    waiting: List(#(String, String)),
    /// Letters a turn read since they were posted.
    read: Dict(String, String),
    turn: Turn,
    /// Channels shown, with when each was last requested.
    shown: Dict(String, Int),
  )
}

type Turn {
  Idle
  Preparing
  Responding
}

fn name(channel: Int) -> String {
  "c" <> int.to_string(channel)
}

pub fn typing_shows_read_channels_while_a_turns_model_answers_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use history <- albedo_property.run(
    300,
    albedo_property.sequence(ops(), 1, 40),
  )
  let initial = Model(typing.new(), 0, 0, [], dict.new(), Idle, dict.new())
  list.fold(history, initial, fn(model, op) {
    case op {
      Post(channel) -> {
        let letter = "l" <> int.to_string(model.next)
        Model(
          ..model,
          typing: typing.posted(model.typing, letter, name(channel)),
          next: model.next + 1,
          waiting: list.append(model.waiting, [#(letter, name(channel))]),
        )
      }
      Read ->
        case model.waiting {
          [first, ..rest] ->
            Model(
              ..model,
              waiting: rest,
              read: dict.insert(model.read, first.0, first.1),
            )
          [] -> model
        }
      Start ->
        Model(..model, typing: typing.started(model.typing), turn: Preparing)
      Respond ->
        Model(
          ..model,
          typing: typing.responding(model.typing),
          turn: case model.turn {
            Idle -> Idle
            _ -> Responding
          },
        )
      End ->
        Model(
          ..model,
          typing: typing.ended(model.typing, held(model)),
          read: dict.new(),
          turn: Idle,
          shown: dict.new(),
        )
      Sent(channel) ->
        Model(
          ..model,
          typing: typing.sent(model.typing, name(channel)),
          shown: dict.delete(model.shown, name(channel)),
        )
      Tick(ms) -> tick(Model(..model, now: model.now + ms))
    }
  })
  Nil
}

pub fn typing_stops_when_the_request_is_over_and_shows_again_for_the_next_call_test() -> Nil {
  let typing = typing.started(typing.new()) |> typing.posted("l1", "c1")
  let waiting = fn(_) { [] }
  let #(typing, channels) = typing.due(typing, waiting, 0)
  assert channels == []
  let typing = typing.responding(typing)
  let #(typing, channels) = typing.due(typing, waiting, 0)
  assert channels == ["c1"]
  let typing = typing.called(typing)
  let #(typing, channels) = typing.due(typing, waiting, 20_000)
  assert channels == []
  let typing = typing.responding(typing)
  let #(_, channels) = typing.due(typing, waiting, 20_000)
  assert channels == ["c1"]
}

/// The inbox, answering which of the letters asked about it still holds.
fn held(model: Model) -> fn(List(String)) -> List(String) {
  fn(letters) {
    let held = list.map(model.waiting, fn(entry) { entry.0 })
    list.filter(letters, list.contains(held, _))
  }
}

fn tick(model: Model) -> Model {
  let #(next, channels) = typing.due(model.typing, held(model), model.now)
  let requested: Set(String) = set.from_list(channels)
  assert list.length(channels) == set.size(requested)
  case model.turn {
    Idle | Preparing -> {
      assert channels == []
      Model(..model, typing: next)
    }
    Responding -> {
      let shown =
        dict.fold(model.read, model.shown, fn(shown, _, channel) {
          case dict.has_key(shown, channel) {
            True -> shown
            False -> dict.insert(shown, channel, model.now - typing.refresh_ms)
          }
        })
      let due =
        dict.filter(shown, fn(_, last) { model.now - last >= typing.refresh_ms })
        |> dict.keys
        |> set.from_list
      assert requested == due
      let shown =
        set.fold(due, shown, fn(shown, channel) {
          dict.insert(shown, channel, model.now)
        })
      Model(..model, typing: next, read: dict.new(), shown:)
    }
  }
}
