//// The Claude Code channel contract's messaging half: a server declares
//// `capabilities.experimental["claude/channel"]` when it opens, then pushes
//// `notifications/claude/channel` with `{content, meta?}` params per event.
//// These drive the real client against a stdio fake that declares and pushes
//// them, since the capability lives in the open result and the notification
//// arrives over the transport.

import albedo_ext_mcp/channels/channel_support
import albedo_ext_mcp/client
import albedo_ext_mcp/protocol/channels_wire.{type Event, Event}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleeunit/should

/// The longest wait for a callback a test expects.
const event_ms = 10_000

fn start(mode: String, declared: Bool) -> client.Client {
  client.start(
    channel_support.transport(mode, declared),
    10_000,
    process.self(),
  )
  |> should.be_ok
}

fn stop(started: client.Client) -> Nil {
  let pid = client.pid(started)
  client.close(started)
  let monitor = process.monitor(pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(event_ms)
  Nil
}

/// "m<from>" through "m<to>".
fn numbered(from: Int, to: Int) -> List(String) {
  case from > to {
    True -> []
    False -> ["m" <> int.to_string(from), ..numbered(from + 1, to)]
  }
}

/// A listener that forwards each event to the subject it returns.
fn listen(started: client.Client) -> process.Subject(Event) {
  let notified = process.new_subject()
  client.on_channel(started, process.send(notified, _))
  notified
}

/// The contents of up to `count` events, in the order they arrived.
fn contents(subject: process.Subject(Event), count: Int) -> List(String) {
  case count, process.receive(subject, event_ms) {
    0, _ | _, Error(Nil) -> []
    _, Ok(event) -> [event.content, ..contents(subject, count - 1)]
  }
}

pub fn declared_capability_marks_a_channel_server_test() -> Nil {
  let started = start("modern", True)
  client.channel(started) |> should.be_true
  client.modern(started) |> should.be_true
  // The capability is experimental, not an extension a modern server
  // negotiates per request.
  client.extension(started, "claude/channel") |> should.equal(None)
  stop(started)
}

pub fn absent_capability_marks_no_channel_test() -> Nil {
  let started = start("modern", False)
  client.channel(started) |> should.be_false
  stop(started)
}

pub fn legacy_initialize_result_declares_a_channel_test() -> Nil {
  let started = start("legacy", True)
  // A legacy server negotiates no extensions at all, and declares the
  // channel capability anyway.
  client.modern(started) |> should.be_false
  client.extension(started, "claude/channel") |> should.equal(None)
  client.channel(started) |> should.be_true
  stop(started)
}

pub fn channel_notification_reaches_the_callback_test() -> Nil {
  let started = start("modern", True)
  let notified = listen(started)
  channel_support.push(started, early: [], frames: [
    channel_support.notification("hello from the server", [
      #("chat_id", "C1"),
      #("ts", "42"),
    ]),
  ])
  process.receive(notified, event_ms)
  |> should.equal(
    Ok(Event("hello from the server", [#("chat_id", "C1"), #("ts", "42")])),
  )
  stop(started)
}

/// A notification with nothing to read never leaves the client, and the
/// connection lives on.
pub fn channel_notification_without_content_is_dropped_test() -> Nil {
  let started = start("modern", True)
  let notified = listen(started)
  channel_support.push(started, early: [], frames: [
    channel_support.frame("notifications/claude/channel", Error(Nil)),
    channel_support.frame(
      "notifications/claude/channel",
      Ok(json.preprocessed_array([json.string("not an object")])),
    ),
    channel_support.notification("after the unreadable ones", []),
  ])
  contents(notified, 1) |> should.equal(["after the unreadable ones"])
  client.request(started, "tools/list", "{}", 5000) |> should.be_ok
  stop(started)
}

pub fn other_notifications_still_dispatch_test() -> Nil {
  // An older server's list change names no subscription; a 2026-07-28
  // server's is sent only on one the client opened.
  let started = start("legacy", True)
  let changed = process.new_subject()
  client.on_change(started, fn() { process.send(changed, Nil) })
  let notified = listen(started)
  channel_support.push(started, early: [], frames: [
    channel_support.frame("notifications/tools/list_changed", Error(Nil)),
  ])
  process.receive(changed, event_ms) |> should.equal(Ok(Nil))
  process.receive(notified, 200) |> should.equal(Error(Nil))
  stop(started)
}

pub fn channel_notifications_pushed_before_registration_are_drained_test() -> Nil {
  let started = start("modern", True)
  // The server pushes as the connection opens, ahead of the listener that
  // registers a message hop later.
  channel_support.push(
    started,
    early: [
      channel_support.notification("first", []),
      channel_support.notification("second", []),
    ],
    frames: [],
  )
  contents(listen(started), 2) |> should.equal(["first", "second"])
  stop(started)
}

pub fn channel_backlog_drops_the_oldest_test() -> Nil {
  let started = start("modern", True)
  let many = list.map(numbered(0, 39), channel_support.notification(_, []))
  channel_support.push(started, early: many, frames: [])
  let notified = listen(started)
  // Only the backlog's 32 newest survive, oldest first: m8 through m39.
  contents(notified, 32) |> should.equal(numbered(8, 39))
  process.receive(notified, 200) |> should.equal(Error(Nil))
  stop(started)
}

/// A server that never declared the capability reaches no listener, whether
/// it pushes before one registers or after.
pub fn an_undeclared_server_reaches_no_listener_test() -> Nil {
  let started = start("modern", False)
  channel_support.push(
    started,
    early: [channel_support.notification("early", [])],
    frames: [],
  )
  let notified = listen(started)
  channel_support.push(started, early: [], frames: [
    channel_support.notification("late", []),
  ])
  process.receive(notified, 300) |> should.equal(Error(Nil))
  client.request(started, "tools/list", "{}", 5000) |> should.be_ok
  stop(started)
}

pub fn registering_again_replaces_and_drains_nothing_test() -> Nil {
  let started = start("modern", True)
  channel_support.push(
    started,
    early: [
      channel_support.notification("first", []),
      channel_support.notification("second", []),
    ],
    frames: [],
  )
  let first = listen(started)
  contents(first, 2) |> should.equal(["first", "second"])
  // The drained backlog is not handed over twice, and the new listener
  // replaces the first.
  let second = listen(started)
  process.receive(second, 200) |> should.equal(Error(Nil))
  channel_support.push(started, early: [], frames: [
    channel_support.notification("third", []),
  ])
  process.receive(first, 200) |> should.equal(Error(Nil))
  contents(second, 1) |> should.equal(["third"])
  stop(started)
}
