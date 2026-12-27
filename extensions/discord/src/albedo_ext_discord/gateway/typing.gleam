//// Which channels a bot shows itself typing in: those whose messages its
//// session's running turn has read, while the manager's typing mode has the
//// bot responding. Discord drops the indicator about ten seconds after each
//// request, or when the bot sends, so a shown channel is asked again every
//// `refresh_ms` while it responds.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/list

pub const refresh_ms = 7000

pub opaque type Typing {
  Typing(
    /// Letters posted for the session, by id, with their channel, until a
    /// turn reads them.
    unread: Dict(String, String),
    turn: Turn,
    /// Channels shown typing, with when the indicator was last requested.
    shown: Dict(String, Int),
  )
}

type Turn {
  Idle
  Preparing
  Responding
}

pub fn new() -> Typing {
  Typing(dict.new(), Idle, dict.new())
}

pub fn posted(typing: Typing, letter: String, channel: String) -> Typing {
  Typing(..typing, unread: dict.insert(typing.unread, letter, channel))
}

pub fn started(typing: Typing) -> Typing {
  Typing(..typing, turn: Preparing)
}

/// The running turn's request is responding.
pub fn responding(typing: Typing) -> Typing {
  case typing.turn {
    Idle -> typing
    Preparing | Responding -> Typing(..typing, turn: Responding)
  }
}

/// The request is over: typing goes back to preparing, so no indicator is
/// refreshed until a later request responds.
pub fn called(typing: Typing) -> Typing {
  case typing.turn {
    Idle -> typing
    Preparing | Responding -> Typing(..typing, turn: Preparing)
  }
}

/// The turn ended: the letters it read are answered, or left unanswered, and
/// show nothing in a later turn.
pub fn ended(
  typing: Typing,
  waiting: fn(List(String)) -> List(String),
) -> Typing {
  let #(still, _) = read(typing, waiting)
  Typing(unread: still, turn: Idle, shown: dict.new())
}

/// The bot sent in `channel`, which ends its indicator there.
pub fn sent(typing: Typing, channel: String) -> Typing {
  Typing(..typing, shown: dict.delete(typing.shown, channel))
}

/// While the bot responds, the unread letters that `waiting` no longer names
/// were read by the turn and show their channels; answers the channels whose
/// indicator is due at `now`, stamped as requested. `waiting` is asked only
/// then.
pub fn due(
  typing: Typing,
  waiting: fn(List(String)) -> List(String),
  now: Int,
) -> #(Typing, List(String)) {
  use <- bool.guard(when: typing.turn != Responding, return: #(typing, []))
  let #(still, read) = read(typing, waiting)
  let shown =
    dict.fold(read, typing.shown, fn(shown, _, channel) {
      case dict.has_key(shown, channel) {
        True -> shown
        False -> dict.insert(shown, channel, now - refresh_ms)
      }
    })
  let channels =
    dict.filter(shown, fn(_, last) { now - last >= refresh_ms })
    |> dict.keys
  let shown =
    list.fold(channels, shown, fn(shown, channel) {
      dict.insert(shown, channel, now)
    })
  #(Typing(..typing, unread: still, shown:), channels)
}

/// The unread letters split into those still waiting and those read.
fn read(
  typing: Typing,
  waiting: fn(List(String)) -> List(String),
) -> #(Dict(String, String), Dict(String, String)) {
  use <- bool.guard(when: dict.is_empty(typing.unread), return: #(
    typing.unread,
    dict.new(),
  ))
  let waiting = waiting(dict.keys(typing.unread))
  let #(still, read) =
    dict.to_list(typing.unread)
    |> list.partition(fn(entry) { list.contains(waiting, entry.0) })
  #(dict.from_list(still), dict.from_list(read))
}
