//// `subscriptions/listen` as a 2026-07-28 client holds it
//// (basic/patterns/subscriptions): the request asks only for what the
//// server declared, every notification is told apart by the subscription it
//// names, and the server's response or cancellation ends a subscription for
//// good. These drive the real client against a stdio fake, since the
//// acknowledgement, the ids, and the closing response all arrive over the
//// transport.
////
//// Defects: a listen asking for lists the server never declared; a
//// notification acted on that names no subscription the client holds, or
//// one that did not ask for its type; an older server's notification, which
//// names none, dropped; a closing response or a server's cancellation left
//// unread, so the ended subscription's notifications still count, or an
//// invalid cancellation ending one; a listen the server never acknowledges
//// held for good; watched resources not asked for, or a URI the server left
//// out reported as watched; the subscription a new one replaces cancelled
//// before the new one is acknowledged, or never, or more than one
//// replacement waiting at once; a replacement never acknowledged held, or the
//// old one cancelled with it; a notification on the other kind of
//// subscription taken; a late response to a cancelled listen ending the
//// watch; an older server's updates lost.

import albedo_clock
import albedo_ext_mcp/client
import albedo_ext_mcp/client/client_subscriptions.{
  type ResourceNotice, Unwatched, Updated, Watching,
}
import albedo_ext_mcp/events/subscription_support as fake
import albedo_property/poll
import albedo_protect
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleeunit/should

/// The longest wait for a callback a test expects.
const event_ms = 10_000

fn tools_changing() -> json.Json {
  json.object([
    #("tools", json.object([#("listChanged", json.bool(True))])),
    #("prompts", json.object([])),
  ])
}

fn start() -> client.Client {
  open(fake.transport("modern", tools_changing()))
}

fn open(transport: client.Transport) -> client.Client {
  client.start(transport, 10_000, process.self())
  |> should.be_ok
}

fn stop(started: client.Client) -> Nil {
  let pid = client.pid(started)
  let monitor = process.monitor(pid)
  client.close(started)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(event_ms)
  Nil
}

fn watched(started: client.Client) -> Subject(Nil) {
  let changed = process.new_subject()
  client.on_change(started, fn() { process.send(changed, Nil) })
  changed
}

fn tools_changed(subscription: json.Json) -> json.Json {
  fake.notification("notifications/tools/list_changed", subscription, [])
}

/// A list change naming no subscription, as an older server sends it.
fn unnamed() -> json.Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string("notifications/tools/list_changed")),
  ])
}

fn cancelled(request: json.Json) -> json.Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string("notifications/cancelled")),
    #("params", json.object([#("requestId", request)])),
  ])
}

/// How many list changes the client heard of the frames pushed so far: the
/// fake answers a request only after writing what it was asked to push
/// before it, and the client reads them in order.
fn heard(started: client.Client, changed: Subject(Nil)) -> Int {
  let assert Ok(_) = client.request(started, "tools/list", "{}", fake.wait_ms)
  count(changed, 0)
}

fn count(changed: Subject(Nil), counted: Int) -> Int {
  case process.receive(changed, 0) {
    Ok(Nil) -> count(changed, counted + 1)
    Error(Nil) -> counted
  }
}

pub fn a_listen_asks_only_for_the_lists_the_server_declared_test() -> Nil {
  let started = start()
  let assert [listen] = fake.received(started, "subscriptions/listen")
  let assert Ok(asked) =
    decode.run(
      listen,
      decode.at(
        ["params", "notifications"],
        decode.dict(decode.string, decode.bool),
      ),
    )
  asked |> should.equal(dict.from_list([#("toolsListChanged", True)]))
  stop(started)
}

pub fn only_a_notification_naming_a_held_subscription_is_taken_test() -> Nil {
  let started = start()
  let changed = watched(started)
  fake.push(started, [
    unnamed(),
    tools_changed(json.bool(True)),
    tools_changed(json.int(9999)),
    tools_changed(json.string("listen-1")),
    tools_changed(json.string("$0")),
  ])
  heard(started, changed) |> should.equal(1)
  stop(started)
}

pub fn a_notification_its_subscription_did_not_ask_for_is_dropped_test() -> Nil {
  let started = start()
  let changed = watched(started)
  // The fake declares prompts without list changes, so none were asked for.
  fake.push(started, [
    fake.notification(
      "notifications/prompts/list_changed",
      json.string("$0"),
      [],
    ),
  ])
  heard(started, changed) |> should.equal(0)
  stop(started)
}

pub fn an_older_server_s_notification_naming_none_is_taken_test() -> Nil {
  let started = open(fake.transport("legacy", tools_changing()))
  let changed = watched(started)
  fake.push(started, [unnamed(), tools_changed(json.bool(True))])
  heard(started, changed) |> should.equal(1)
  stop(started)
}

pub fn a_closing_response_ends_the_subscription_test() -> Nil {
  let started = start()
  let changed = watched(started)
  fake.push(started, [fake.closed(0), tools_changed(json.string("$0"))])
  // The connection outlives the subscription: `heard` makes a request.
  heard(started, changed) |> should.equal(0)
  stop(started)
}

pub fn a_server_cancellation_ends_the_subscription_test() -> Nil {
  let started = start()
  let changed = watched(started)
  fake.push(started, [
    cancelled(json.string("$0")),
    tools_changed(json.string("$0")),
  ])
  heard(started, changed) |> should.equal(0)
  stop(started)
}

pub fn an_invalid_server_cancellation_is_ignored_test() -> Nil {
  let started = start()
  let changed = watched(started)
  fake.push(started, [
    cancelled(json.int(9999)),
    cancelled(json.string("listen-1")),
    cancelled(json.object([])),
    tools_changed(json.string("$0")),
  ])
  heard(started, changed) |> should.equal(1)
  stop(started)
}

pub fn a_listen_never_acknowledged_is_cancelled_and_asked_again_test() -> Nil {
  // This package runs modules sequentially, so the VM-global test scale is isolated.
  let previous = albedo_clock.scale()
  albedo_clock.set_scale(10)
  use <- albedo_protect.finally(after: fn() { albedo_clock.set_scale(previous) })
  // Scaled to a tenth: ten seconds to start, a second to acknowledge.
  let started =
    client.start(
      fake.unacknowledging("modern", tools_changing()),
      100_000,
      process.self(),
    )
    |> should.be_ok
  let changed = watched(started)
  let listens = fn() { fake.received(started, "subscriptions/listen") }
  eventually(fn() { list.length(listens()) >= 2 }, 100) |> should.be_true
  let assert [first, ..] = listens()
  let cancelled =
    fake.received(started, "notifications/cancelled")
    |> list.map(decode.run(_, decode.at(["params", "requestId"], decode.int)))
  list.first(cancelled)
  |> should.equal(Ok(decode.run(first, decode.at(["id"], decode.int))))
  // The cancelled subscription's notifications no longer count.
  fake.push(started, [tools_changed(json.string("$0"))])
  heard(started, changed) |> should.equal(0)
  stop(started)
}

/// Whether `check` holds within `tries` looks a tenth of a second apart.
fn eventually(check: fn() -> Bool, tries: Int) -> Bool {
  poll.eventually(tries * 100, 100, check)
}

fn watching_resources() -> json.Json {
  json.object([#("resources", json.object([#("subscribe", json.bool(True))]))])
}

/// A client of a server that offers resource subscriptions, and the subject
/// its watcher hears on, watching `uris`.
fn watch(
  mode: String,
  uris: List(String),
) -> #(client.Client, Subject(ResourceNotice)) {
  let started =
    client.start(
      fake.transport(mode, watching_resources()),
      10_000,
      process.self(),
    )
    |> should.be_ok
  client.resource_updates(started) |> should.be_true
  let notices = process.new_subject()
  client.watch_resources(started, uris, process.send(notices, _))
  #(started, notices)
}

fn updated(uri: String, subscription: json.Json) -> json.Json {
  fake.notification("notifications/resources/updated", subscription, [
    #("uri", json.string(uri)),
  ])
}

pub fn watched_resources_are_asked_for_and_their_updates_heard_test() -> Nil {
  let #(started, notices) =
    watch("modern", ["file:///a", "file:///unwatched/b"])
  // The fake leaves out a URI naming "unwatched", as a server may.
  process.receive(notices, event_ms)
  |> should.equal(Ok(Watching(["file:///a"])))
  let assert [listen] = fake.received(started, "subscriptions/listen")
  decode.run(
    listen,
    decode.at(
      ["params", "notifications", "resourceSubscriptions"],
      decode.list(decode.string),
    ),
  )
  |> should.equal(Ok(["file:///a", "file:///unwatched/b"]))
  fake.push(started, [updated("file:///a/inner", json.string("$0"))])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Updated("file:///a/inner")))
  stop(started)
}

pub fn a_new_subscription_replaces_the_old_once_acknowledged_test() -> Nil {
  let #(started, notices) = watch("modern", ["file:///a"])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Watching(["file:///a"])))
  // The fake leaves a URI naming "unacknowledged" for the test to answer.
  let wider = ["file:///a", "file:///unacknowledged"]
  client.watch_resources(started, wider, process.send(notices, _))
  fake.push(started, [updated("file:///a", json.string("$0"))])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Updated("file:///a")))
  fake.received(started, "notifications/cancelled") |> should.equal([])
  fake.push(started, [
    fake.notification(
      "notifications/subscriptions/acknowledged",
      json.string("$1"),
      [
        #(
          "notifications",
          json.object([
            #("resourceSubscriptions", json.array(wider, json.string)),
          ]),
        ),
      ],
    ),
  ])
  process.receive(notices, event_ms) |> should.equal(Ok(Watching(wider)))
  let assert [first, _] = fake.received(started, "subscriptions/listen")
  let assert Ok(first) = decode.run(first, decode.at(["id"], decode.int))
  let assert [cancelled] = fake.received(started, "notifications/cancelled")
  decode.run(cancelled, decode.at(["params", "requestId"], decode.int))
  |> should.equal(Ok(first))
  fake.push(started, [
    updated("file:///a", json.string("$0")),
    updated("file:///unacknowledged", json.string("$1")),
  ])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Updated("file:///unacknowledged")))
  stop(started)
}

pub fn a_replacement_never_acknowledged_is_cancelled_while_the_old_one_delivers_test() -> Nil {
  let #(started, notices) = watch("modern", ["file:///a"])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Watching(["file:///a"])))
  // This package runs modules sequentially, so the VM-global test scale is isolated.
  let previous = albedo_clock.scale()
  albedo_clock.set_scale(10)
  use <- albedo_protect.finally(after: fn() { albedo_clock.set_scale(previous) })
  // The fake never acknowledges a URI naming "unacknowledged". The set
  // asked for while that one waits is asked for only after it.
  let rewatch = fn(uri) {
    client.watch_resources(started, ["file:///a", uri], process.send(notices, _))
  }
  rewatch("file:///unacknowledged/b")
  rewatch("file:///unacknowledged/c")
  fake.push(started, [updated("file:///a", json.string("$0"))])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Updated("file:///a")))
  let listens = fn() { fake.received(started, "subscriptions/listen") }
  list.length(listens()) |> should.equal(2)
  // A second later, scaled to a tenth, the waiting one is cancelled.
  let assert Ok(Unwatched(_, True)) = process.receive(notices, event_ms)
  let assert [_, waiting] = list.take(listens(), 2)
  let assert [cancelled] = fake.received(started, "notifications/cancelled")
  decode.run(cancelled, decode.at(["params", "requestId"], decode.int))
  |> should.equal(decode.run(waiting, decode.at(["id"], decode.int)))
  fake.push(started, [updated("file:///a", json.string("$0"))])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Updated("file:///a")))
  eventually(fn() { list.length(listens()) >= 3 }, 100) |> should.be_true
  let assert [_, _, latest, ..] = listens()
  decode.run(
    latest,
    decode.at(
      ["params", "notifications", "resourceSubscriptions"],
      decode.list(decode.string),
    ),
  )
  |> should.equal(Ok(["file:///a", "file:///unacknowledged/c"]))
  stop(started)
}

pub fn a_notification_on_the_other_kind_of_subscription_is_dropped_test() -> Nil {
  let started =
    open(fake.transport(
      "modern",
      json.object([
        #("tools", json.object([#("listChanged", json.bool(True))])),
        #("resources", json.object([#("subscribe", json.bool(True))])),
      ]),
    ))
  let changed = watched(started)
  let notices = process.new_subject()
  client.watch_resources(started, ["file:///a"], process.send(notices, _))
  process.receive(notices, event_ms)
  |> should.equal(Ok(Watching(["file:///a"])))
  // The list changes are the first listen, the resources the second.
  fake.push(started, [
    updated("file:///a", json.string("$0")),
    tools_changed(json.string("$1")),
    updated("file:///a/inner", json.string("$1")),
  ])
  heard(started, changed) |> should.equal(0)
  process.receive(notices, 0)
  |> should.equal(Ok(Updated("file:///a/inner")))
  stop(started)
}

pub fn a_response_to_a_cancelled_listen_is_ignored_test() -> Nil {
  let #(started, notices) = watch("modern", ["file:///a"])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Watching(["file:///a"])))
  let wider = ["file:///a", "file:///b"]
  client.watch_resources(started, wider, process.send(notices, _))
  process.receive(notices, event_ms) |> should.equal(Ok(Watching(wider)))
  // The first was cancelled once the second was acknowledged; the server
  // closing it as well changes nothing.
  fake.push(started, [fake.closed(0), updated("file:///b", json.string("$1"))])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Updated("file:///b")))
  stop(started)
}

pub fn a_resource_subscription_the_server_closed_is_not_watched_test() -> Nil {
  let #(started, notices) = watch("modern", ["file:///a"])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Watching(["file:///a"])))
  fake.push(started, [fake.closed(0), updated("file:///a", json.string("$0"))])
  let assert Ok(Unwatched(_, reopening)) = process.receive(notices, event_ms)
  reopening |> should.be_false
  stop(started)
}

pub fn an_older_server_s_updates_reach_the_watcher_test() -> Nil {
  let #(started, notices) = watch("legacy", ["file:///a"])
  fake.push(started, [
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("method", json.string("notifications/resources/updated")),
      #("params", json.object([#("uri", json.string("file:///a"))])),
    ]),
  ])
  process.receive(notices, event_ms)
  |> should.equal(Ok(Updated("file:///a")))
  // An older server has no subscriptions/listen to be asked with.
  fake.received(started, "subscriptions/listen") |> should.equal([])
  stop(started)
}
