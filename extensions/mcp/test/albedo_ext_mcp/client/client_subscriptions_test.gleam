//// Pure resource subscription state transitions, without a server process.

import albedo_ext_mcp/client/client_protocol
import albedo_ext_mcp/client/client_subscriptions
import albedo_ext_mcp/protocol/http
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/option.{None, Some}
import gleeunit/should

fn ack(id: Int, uris: List(String)) -> dynamic.Dynamic {
  let value =
    json.object([
      #(
        "_meta",
        json.object([
          #("io.modelcontextprotocol/subscriptionId", json.int(id)),
        ]),
      ),
      #(
        "notifications",
        json.object([
          #("resourceSubscriptions", json.array(uris, json.string)),
        ]),
      ),
    ])
  let assert Ok(value) = json.parse(json.to_string(value), decode.dynamic)
  value
}

fn notice_sink() -> #(
  process.Subject(client_subscriptions.ResourceNotice),
  fn(client_subscriptions.ResourceNotice) -> Nil,
) {
  let subject = process.new_subject()
  #(subject, fn(notice) { process.send(subject, notice) })
}

fn watch_one(
  subscriptions: client_subscriptions.Subscriptions,
  uris: List(String),
  notify: fn(client_subscriptions.ResourceNotice) -> Nil,
) -> client_subscriptions.Subscriptions {
  let #(subscriptions, _) =
    client_subscriptions.watch(
      subscriptions,
      uris,
      notify,
      Some(client_protocol.Modern(client_protocol.newest_modern_version)),
    )
  subscriptions
}

pub fn a_failed_replacement_restores_the_acknowledged_watch_test() -> Nil {
  let #(notices, notify) = notice_sink()
  let subscriptions = client_subscriptions.new(2, 60_000)
  let subscriptions = watch_one(subscriptions, ["file:///a"], notify)
  let subscriptions =
    client_subscriptions.opened(subscriptions, 1, ["file:///a"], None)
  let #(subscriptions, _) =
    client_subscriptions.acknowledged(subscriptions, ack(1, ["file:///a"]))
  let assert Ok(client_subscriptions.Watching(["file:///a"])) =
    process.receive(notices, 0)

  let subscriptions =
    watch_one(subscriptions, ["file:///a", "file:///b"], notify)
  let subscriptions =
    client_subscriptions.opened(
      subscriptions,
      2,
      ["file:///a", "file:///b"],
      None,
    )
  // The caller reverts before the replacement is acknowledged.
  let subscriptions = watch_one(subscriptions, ["file:///a"], notify)
  let #(subscriptions, steps) =
    client_subscriptions.streamed(
      subscriptions,
      2,
      http.Dropped("", None, False),
    )
  steps |> should.equal([])
  process.receive(notices, 0)
  |> should.equal(Ok(client_subscriptions.Watching(["file:///a"])))
  client_subscriptions.streams(subscriptions) |> should.equal([])
}

pub fn a_final_failed_replacement_retires_the_old_stream_test() -> Nil {
  let #(notices, notify) = notice_sink()
  let old_worker = process.self()
  let subscriptions = client_subscriptions.new(1, 60_000)
  let subscriptions = watch_one(subscriptions, ["file:///a"], notify)
  let subscriptions =
    client_subscriptions.opened(
      subscriptions,
      1,
      ["file:///a"],
      Some(old_worker),
    )
  let #(subscriptions, _) =
    client_subscriptions.acknowledged(subscriptions, ack(1, ["file:///a"]))
  let assert Ok(client_subscriptions.Watching(_)) = process.receive(notices, 0)

  let subscriptions = watch_one(subscriptions, ["file:///b"], notify)
  let subscriptions =
    client_subscriptions.opened(subscriptions, 2, ["file:///b"], None)
  let #(subscriptions, _) =
    client_subscriptions.streamed(
      subscriptions,
      2,
      http.Dropped("", None, False),
    )
  let assert Ok(client_subscriptions.Unwatched(_, True)) =
    process.receive(notices, 0)
  let subscriptions =
    client_subscriptions.opened(subscriptions, 3, ["file:///b"], None)
  let #(subscriptions, steps) =
    client_subscriptions.streamed(
      subscriptions,
      3,
      http.Dropped("", None, False),
    )
  steps |> should.equal([client_subscriptions.Stop(old_worker)])
  client_subscriptions.streams(subscriptions) |> should.equal([])
  let assert Ok(client_subscriptions.Unwatched(_, False)) =
    process.receive(notices, 0)
  Nil
}
