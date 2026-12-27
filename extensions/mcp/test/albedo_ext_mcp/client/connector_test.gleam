//// Internal attempt identities and refresh notifications cannot be ordered
//// reliably through E2E. These regressions guard stale completion and the
//// independent connection/refresh state that must keep calls available.

import albedo_ext_mcp/servers/connector
import gleam/option.{None, Some}
import gleeunit/should

pub fn refreshing_keeps_connection_available_and_coalesces_notifications_test() -> Nil {
  let state = connector.new() |> connector.adopt |> connector.hold("client")
  let assert #(state, True) = connector.request_refresh(state)
  let state = connector.refresh_started(state, 1, "refresh worker")
  let assert #(state, False) = connector.request_refresh(state)
  let assert #(state, False) = connector.request_refresh(state)
  let assert #(state, connector.Available("client")) =
    connector.request(state, "caller")
  connector.waiters(state) |> should.equal([])
  let assert #(state, connector.Repeat) = connector.refresh_finished(state, 1)
  let assert #(state, True) = connector.request_refresh(state)
  let state = connector.refresh_started(state, 2, "next worker")
  let assert #(unchanged, connector.Obsolete) =
    connector.refresh_finished(state, 1)
  unchanged |> should.equal(state)
  let assert #(state, connector.Finished) = connector.refresh_finished(state, 2)
  connector.connection(state) |> should.equal(Some("client"))
  let state = connector.refresh_started(state, 3, "failed worker")
  let assert #(state, False) = connector.request_refresh(state)
  let state = connector.refresh_failed(state)
  connector.refresh_attempt(state) |> should.equal(connector.Idle)
  let assert #(_, connector.Available("client")) =
    connector.request(state, "after failure")
  Nil
}

pub fn lost_connection_invalidates_refresh_and_obsolete_results_test() -> Nil {
  let state =
    connector.new()
    |> connector.adopt
    |> connector.hold("old client")
    |> connector.refresh_started(1, "old worker")
    |> connector.connection_lost
  let assert #(state, False) = connector.request_refresh(state)
  let assert #(state, connector.StartDial) = connector.request(state, "caller")
  let state = connector.dial_started(state, 2, "dial worker")
  let assert #(state, connector.Obsolete) = connector.refresh_finished(state, 1)
  connector.dial_attempt(state) |> should.equal(Some(#(2, "dial worker")))
  connector.connection(state) |> should.equal(None)
}

pub fn dial_identity_and_waiters_survive_until_acknowledged_test() -> Nil {
  let assert #(state, connector.StartDial) =
    connector.new() |> connector.adopt |> connector.request("first")
  let state = connector.dial_started(state, 1, "first attempt")
  let assert #(state, connector.Waiting) = connector.request(state, "second")
  connector.accepts_dial(state, 1) |> should.be_true
  connector.accepts_dial(state, 0) |> should.be_false
  connector.waiters(state) |> should.equal(["second", "first"])
  let state = connector.dial_finished(state)
  let assert #(state, connector.StartDial) = connector.request(state, "third")
  let state = connector.dial_started(state, 2, "second attempt")
  connector.accepts_dial(state, 1) |> should.be_false
  connector.accepts_dial(state, 2) |> should.be_true
  connector.waiters(state) |> should.equal(["third"])
}

pub fn preparation_and_closing_refuse_work_but_retain_cleanup_handles_test() -> Nil {
  let assert #(state, connector.Unavailable) =
    connector.request(connector.new(), 1)
  let state =
    state
    |> connector.adopt
    |> connector.hold("client")
    |> connector.refresh_started(1, "worker")
    |> connector.closing
  let assert #(state, connector.Unavailable) = connector.request(state, 2)
  let assert #(state, False) = connector.request_refresh(state)
  connector.connection(state) |> should.equal(Some("client"))
  connector.refresh_attempt(state)
  |> should.equal(connector.Refreshing(1, "worker", False))
  let assert #(state, connector.Unavailable) =
    connector.request(connector.adopt(state), 3)
  connector.waiters(state) |> should.equal([])
}
