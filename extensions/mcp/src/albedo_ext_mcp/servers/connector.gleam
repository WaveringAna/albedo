//// Connector policy, threaded by the connector process in `connection.gleam`.
//// Process handles are carried unchanged; only that process operates them.
//// A dial remains pending until transport transfer and attempt acknowledgment.

import gleam/option.{type Option, None, Some}

pub type Lifetime {
  Preparing
  Active
  Closing
}

pub type Refresh(identity, attempt) {
  Idle
  Refreshing(identity: identity, attempt: attempt, again: Bool)
}

pub opaque type State(connection, identity, attempt, waiter) {
  State(
    connection: Option(connection),
    dial: Option(#(identity, attempt)),
    refresh: Refresh(identity, attempt),
    waiters: List(waiter),
    lifetime: Lifetime,
  )
}

pub type Request(connection) {
  Available(connection)
  StartDial
  Waiting
  Unavailable
}

pub type Refreshed {
  Obsolete
  Finished
  Repeat
}

pub fn new() -> State(connection, identity, attempt, waiter) {
  State(None, None, Idle, [], Preparing)
}

pub fn adopt(
  state: State(connection, identity, attempt, waiter),
) -> State(connection, identity, attempt, waiter) {
  case state.lifetime {
    Preparing -> State(..state, lifetime: Active)
    _ -> state
  }
}

pub fn connection(
  state: State(connection, identity, attempt, waiter),
) -> Option(connection) {
  state.connection
}

pub fn dial_attempt(
  state: State(connection, identity, attempt, waiter),
) -> Option(#(identity, attempt)) {
  state.dial
}

pub fn refresh_attempt(
  state: State(connection, identity, attempt, waiter),
) -> Refresh(identity, attempt) {
  state.refresh
}

pub fn waiters(
  state: State(connection, identity, attempt, waiter),
) -> List(waiter) {
  state.waiters
}

pub fn request(
  state: State(connection, identity, attempt, waiter),
  waiter: waiter,
) -> #(State(connection, identity, attempt, waiter), Request(connection)) {
  case state.lifetime, state.connection, state.dial {
    Active, Some(connection), _ -> #(state, Available(connection))
    Active, None, None -> #(
      State(..state, waiters: [waiter, ..state.waiters]),
      StartDial,
    )
    Active, None, Some(_) -> #(
      State(..state, waiters: [waiter, ..state.waiters]),
      Waiting,
    )
    _, _, _ -> #(state, Unavailable)
  }
}

pub fn dial_started(
  state: State(connection, identity, attempt, waiter),
  identity: identity,
  attempt: attempt,
) -> State(connection, identity, attempt, waiter) {
  State(..state, dial: Some(#(identity, attempt)))
}

pub fn accepts_dial(
  state: State(connection, identity, attempt, waiter),
  identity: identity,
) -> Bool {
  case state.lifetime, state.dial {
    Active, Some(#(current, _)) -> current == identity
    _, _ -> False
  }
}

/// Settle after acknowledging a result or observing attempt death.
pub fn dial_finished(
  state: State(connection, identity, attempt, waiter),
) -> State(connection, identity, attempt, waiter) {
  State(..state, dial: None, waiters: [])
}

pub fn hold(
  state: State(connection, identity, attempt, waiter),
  connection: connection,
) -> State(connection, identity, attempt, waiter) {
  State(..state, connection: Some(connection))
}

pub fn connection_lost(
  state: State(connection, identity, attempt, waiter),
) -> State(connection, identity, attempt, waiter) {
  State(..state, connection: None, refresh: Idle)
}

/// Repeated notifications coalesce into one additional discovery.
pub fn request_refresh(
  state: State(connection, identity, attempt, waiter),
) -> #(State(connection, identity, attempt, waiter), Bool) {
  case state.lifetime, state.connection, state.refresh {
    Active, Some(_), Idle -> #(state, True)
    Active, _, Refreshing(identity, attempt, _) -> #(
      State(..state, refresh: Refreshing(identity, attempt, True)),
      False,
    )
    _, _, _ -> #(state, False)
  }
}

pub fn refresh_started(
  state: State(connection, identity, attempt, waiter),
  identity: identity,
  attempt: attempt,
) -> State(connection, identity, attempt, waiter) {
  State(..state, refresh: Refreshing(identity, attempt, False))
}

pub fn refresh_finished(
  state: State(connection, identity, attempt, waiter),
  identity: identity,
) -> #(State(connection, identity, attempt, waiter), Refreshed) {
  case state.refresh {
    Refreshing(current, _, again) if current == identity -> {
      let next = State(..state, refresh: Idle)
      #(next, case again {
        True -> Repeat
        False -> Finished
      })
    }
    _ -> #(state, Obsolete)
  }
}

/// Worker death settles the attempt without retrying discovery.
pub fn refresh_failed(
  state: State(connection, identity, attempt, waiter),
) -> State(connection, identity, attempt, waiter) {
  State(..state, refresh: Idle)
}

/// Retain handles until the connector process has closed them.
pub fn closing(
  state: State(connection, identity, attempt, waiter),
) -> State(connection, identity, attempt, waiter) {
  State(..state, lifetime: Closing)
}
