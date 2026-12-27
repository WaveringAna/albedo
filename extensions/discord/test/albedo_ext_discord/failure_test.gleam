//// A failed turn's Discord notice: sent where the session last heard a
//// person, or the owner's DM; never repeated while failures continue; never
//// for a cancelled turn; still sent after a daemon restart.

import albedo_bytes/scalars
import albedo_ext_discord/extension as discord_extension
import albedo_ext_discord/gateway/manager
import albedo_ext_discord/gateway/port
import albedo_ext_discord/ledger
import albedo_ext_discord/messages/refs
import albedo_ext_discord/table_fixture
import albedo_sdk/core_tables
import albedo_sdk/extension
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/input
import albedo_sdk/mail
import albedo_sdk/session_info.{Standing}
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set
import gleam/string
import sqlight

const session = "discord-failure-session"

const owner = "100000000000000001"

const bot_user = "900000000000000001"

const token = "MTIzNDU2Nzg5MDEyMzQ1Njc.X.Y"

const dm_channel = "200000000000000002"

type BotMessage {
  Call(
    fields: List(#(String, json.Json)),
    sender: Pid,
    reply: Subject(Result(Dynamic, String)),
  )
  Ops(reply: Subject(List(List(#(String, json.Json)))))
  /// Answers once the bot has been asked `count` times.
  Await(count: Int, reply: Subject(Nil))
  /// The process that asked last.
  LastSender(reply: Subject(Option(Pid)))
  Fail(fail: Bool, reply: Subject(Nil))
}

type BotState {
  BotState(
    ops: List(List(#(String, json.Json))),
    next: Int,
    fail: Bool,
    sender: Option(Pid),
    waiting: List(#(Int, Subject(Nil))),
  )
}

fn start_bot() -> Subject(BotMessage) {
  let assert Ok(started) =
    actor.new(BotState([], 0, False, None, []))
    |> actor.on_message(bot_message)
    |> actor.start
  started.data
}

fn bot_message(
  state: BotState,
  message: BotMessage,
) -> actor.Next(BotState, BotMessage) {
  case message {
    Call(fields, sender, reply) -> {
      let state =
        BotState(..state, ops: [fields, ..state.ops], sender: Some(sender))
        |> answer_waiting
      case state.fail {
        True -> {
          process.send(reply, Error("send failed"))
          actor.continue(state)
        }
        False -> {
          let assert Ok(dynamic) =
            json.parse(json.to_string(json.object(fields)), decode.dynamic)
          let op =
            decode.run(dynamic, {
              use op <- decode.field("op", decode.string)
              decode.success(op)
            })
            |> result.unwrap("")
          let channel = case op {
            "send" ->
              decode.run(dynamic, {
                use channel <- decode.field("channel_id", decode.string)
                decode.success(channel)
              })
              |> result.unwrap("")
            "dm" -> dm_channel
            _ -> ""
          }
          let id = "9000000000000000" <> int.to_string(state.next)
          let assert Ok(answer) =
            json.parse(
              json.to_string(
                json.object([
                  #("ids", json.array([id], json.string)),
                  #("channel_id", json.string(channel)),
                ]),
              ),
              decode.dynamic,
            )
          process.send(reply, Ok(answer))
          actor.continue(BotState(..state, next: state.next + 1))
        }
      }
    }
    Ops(reply) -> {
      process.send(reply, list.reverse(state.ops))
      actor.continue(state)
    }
    Await(count, reply) ->
      BotState(..state, waiting: [#(count, reply), ..state.waiting])
      |> answer_waiting
      |> actor.continue
    LastSender(reply) -> {
      process.send(reply, state.sender)
      actor.continue(state)
    }
    Fail(fail, reply) -> {
      process.send(reply, Nil)
      actor.continue(BotState(..state, fail:))
    }
  }
}

fn answer_waiting(state: BotState) -> BotState {
  let asked = list.length(state.ops)
  let #(met, waiting) =
    list.partition(state.waiting, fn(wait) { wait.0 <= asked })
  list.each(met, fn(wait) { process.send(wait.1, Nil) })
  BotState(..state, waiting:)
}

type Fixture {
  Fixture(
    gateway: manager.Manager,
    db: storage.Storage,
    home: String,
    bot_id: String,
    bot: Subject(BotMessage),
  )
}

fn noop_inbox() -> input.Inbox {
  input.Inbox(
    initialise: fn(_) { Ok(Nil) },
    post: fn(_, _) { Ok(True) },
    post_in: fn(_, _) { Ok(True) },
    post_image_event_in: fn(_, _) { Ok(True) },
    defer_events_in: fn(_, _, _, _) { Ok(Nil) },
    withdraw: fn(_, _, _) { Ok(False) },
    waiting: fn(_, _, _) { Ok([]) },
  )
}

fn test_tables() -> core_tables.Tables {
  let tables = table_fixture.unavailable()
  core_tables.Tables(
    ..tables,
    sessions: core_tables.Sessions(
      ..tables.sessions,
      standing: fn(_, _) { Ok(Some(Standing(importing: False, moved: False))) },
      importing: fn(_, _) { Ok(set.new()) },
    ),
    images: core_tables.Images(..tables.images, insert: fn(_, _) { Ok(Nil) }),
  )
}

fn opener(
  subject: Subject(BotMessage),
  ready: Subject(fn(String) -> Nil),
) -> port.Opener {
  fn(_env, on_line) {
    let pid = process.spawn_unlinked(fn() { process.sleep_forever() })
    process.send(ready, on_line)
    let call = fn(fields, _timeout) {
      actor.call(subject, 5000, Call(fields, process.self(), _))
    }
    let stop = fn() { process.kill(pid) }
    Ok(port.Bot(pid, call, stop, stop))
  }
}

fn status_json() -> String {
  "{\"type\":\"status\",\"state\":\"online\",\"application_id\":\""
  <> bot_user
  <> "\",\"user\":{\"id\":\""
  <> bot_user
  <> "\",\"username\":\"albedo-bot\"}}"
}

fn start_manager(
  db: storage.Storage,
  home: String,
  subject: Subject(BotMessage),
) -> manager.Manager {
  let gateway = manager.new()
  let ready = process.new_subject()
  let assert Ok(_) =
    manager.start_with(
      gateway,
      db,
      home,
      noop_inbox(),
      fn(_, _, _) { Nil },
      fn(_) { True },
      opener(subject, ready),
      None,
    )
  manager.reconcile(gateway)
  let assert Ok(on_line) = process.receive(ready, 5000)
  on_line(status_json())
  manager.reconcile(gateway)
  gateway
}

fn start_fixture() -> Fixture {
  let home = "/tmp/albedo-discord-failure-" <> mail.new_id()
  let _ = make_dir(home)
  let inbox = noop_inbox()
  let assert Ok(ledger_store) =
    store.start(
      ":memory:",
      fn(conn) {
        use _ <- result.try(
          albedo_sqlite.run(
            "CREATE TABLE sessions (id TEXT PRIMARY KEY)",
            on: conn,
            with: [],
          ),
        )
        use _ <- result.try(extension_sql.create_session_extensions(conn))
        grants.publish_in(conn, ["discord"])
      },
      test_tables(),
    )
  let db = storage.new(ledger_store, "discord", ledger.tables)
  let db = storage.declare(db, discord_extension.uses)
  let assert Ok(Nil) = ledger.initialise(db, inbox)
  let assert Ok(_) =
    store.writing(ledger_store, fn(conn) {
      albedo_sqlite.run("INSERT INTO sessions(id) VALUES(?)", on: conn, with: [
        sqlight.text(session),
      ])
    })
  let assert Ok(created) =
    ledger.create_at(db, home, session, "bot", token, owner)
  let bot_subject = start_bot()
  let gateway = start_manager(db, home, bot_subject)
  Fixture(gateway, db, home, created.id, bot_subject)
}

fn stop_fixture(fix: Fixture) -> Nil {
  let assert Ok(pid) = manager.pid(fix.gateway)
  process.unlink(pid)
  process.kill(pid)
  let _ = del_dir_r(fix.home)
  Nil
}

fn restart(fix: Fixture) -> Fixture {
  let assert Ok(pid) = manager.pid(fix.gateway)
  process.unlink(pid)
  process.kill(pid)
  let bot = start_bot()
  let gateway = start_manager(fix.db, fix.home, bot)
  Fixture(gateway, fix.db, fix.home, fix.bot_id, bot)
}

fn add_message(
  fix: Fixture,
  channel: String,
  author: String,
  id: String,
  dm: Bool,
) -> Nil {
  let #(name, guild) = case dm {
    True -> #(None, None)
    False -> #(Some("general"), Some("guild"))
  }
  storage.query(fix.db, fn(conn) {
    let assert Ok(_) = refs.channel(conn, fix.bot_id, channel, name, guild)
    let assert Ok(_) =
      refs.message(
        conn,
        fix.bot_id,
        channel,
        id,
        Some(author),
        Some("person"),
        Some("hi"),
      )
    Nil
  })
}

fn allow(fix: Fixture, user: String) -> Nil {
  let assert Ok(_) =
    ledger.set_person(
      fix.db,
      fix.bot_id,
      user,
      None,
      ledger.Access(dm: Some(True), instructions: None),
    )
  Nil
}

fn add_bot_message(fix: Fixture, channel: String, id: String) -> Nil {
  storage.query(fix.db, fn(conn) {
    let assert Ok(_) =
      refs.channel(conn, fix.bot_id, channel, Some("other"), Some("guild"))
    let assert Ok(_) =
      refs.message(
        conn,
        fix.bot_id,
        channel,
        id,
        Some(bot_user),
        Some("albedo-bot"),
        Some("mine"),
      )
    Nil
  })
}

fn flush(fix: Fixture) -> Nil {
  manager.reconcile(fix.gateway)
}

fn failed(fix: Fixture, reason: String) -> Nil {
  manager.observe(fix.gateway, session, extension.TurnFailed(reason))
  flush(fix)
}

fn ops(fix: Fixture) -> List(List(#(String, json.Json))) {
  actor.call(fix.bot, 5000, Ops)
}

/// What the bot was asked, once it has been asked `count` times or `within_ms`
/// has passed.
fn wait_ops(
  fix: Fixture,
  count: Int,
  within_ms: Int,
) -> List(List(#(String, json.Json))) {
  let reached = process.new_subject()
  process.send(fix.bot, Await(count, reached))
  let _ = process.receive(reached, within_ms)
  ops(fix)
}

fn text_field(fields: List(#(String, json.Json)), name: String) -> String {
  let assert Ok(dynamic) =
    json.parse(json.to_string(json.object(fields)), decode.dynamic)
  decode.run(dynamic, {
    use value <- decode.optional_field(name, "", decode.string)
    decode.success(value)
  })
  |> result.unwrap("")
}

fn number(fix: Fixture, channel: String, number: Int) -> Option(String) {
  storage.query(fix.db, fn(conn) {
    refs.resolve_number(conn, fix.bot_id, channel, number)
  })
  |> result.unwrap(None)
}

/// Waits for the process that last asked the bot to end. It saves the sent
/// message's number after the bot has answered, so a test that has seen the
/// send may still be ahead of the number.
fn await_sender(fix: Fixture) -> Nil {
  let assert Some(sender) = actor.call(fix.bot, 5000, LastSender)
  let monitor = process.monitor(sender)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
  Nil
}

pub fn a_letter_turn_failure_goes_to_the_last_person_channel_test() -> Nil {
  let fix = start_fixture()
  add_message(fix, "300000000000000001", owner, "100000000000000001", False)
  add_bot_message(fix, "400000000000000001", "100000000000000002")
  manager.observe(fix.gateway, session, extension.TurnStarted(None))
  manager.observe(fix.gateway, session, extension.Responding)
  failed(fix, "provider down")
  manager.observe(fix.gateway, session, extension.TurnEnded(False))
  flush(fix)
  let assert [op] = wait_ops(fix, 1, 10_000)
  assert text_field(op, "op") == "send"
  assert text_field(op, "channel_id") == "300000000000000001"
  assert text_field(op, "content")
    == "-# the turn failed, the reason is in albedo"
  await_sender(fix)
  assert number(fix, "300000000000000001", 2) != None
  stop_fixture(fix)
}

pub fn a_heartbeat_turn_failure_uses_the_last_person_channel_test() -> Nil {
  let fix = start_fixture()
  add_message(fix, "300000000000000001", owner, "100000000000000001", False)
  manager.observe(fix.gateway, session, extension.TurnStarted(None))
  failed(fix, "mail check failed")
  manager.observe(fix.gateway, session, extension.TurnEnded(False))
  flush(fix)
  let assert [op] = wait_ops(fix, 1, 10_000)
  assert text_field(op, "op") == "send"
  assert text_field(op, "channel_id") == "300000000000000001"
  stop_fixture(fix)
}

pub fn a_failure_after_restart_uses_the_stored_last_person_channel_test() -> Nil {
  let fix = start_fixture()
  add_message(fix, "300000000000000001", owner, "100000000000000001", False)
  let fix = restart(fix)
  failed(fix, "provider down")
  let assert [op] = wait_ops(fix, 1, 10_000)
  assert text_field(op, "op") == "send"
  assert text_field(op, "channel_id") == "300000000000000001"
  stop_fixture(fix)
}

pub fn another_bot_in_a_channel_does_not_hide_the_owners_dm_test() -> Nil {
  let fix = start_fixture()
  add_message(fix, dm_channel, owner, "100000000000000001", True)
  add_message(
    fix,
    "300000000000000001",
    "700000000000000001",
    "100000000000000002",
    False,
  )
  failed(fix, "provider down")
  let assert [op] = wait_ops(fix, 1, 10_000)
  assert text_field(op, "op") == "dm"
  assert text_field(op, "user_id") == owner
  assert text_field(op, "content") == "-# the turn failed: provider down"
  stop_fixture(fix)
}

pub fn the_owners_unnamed_channel_gets_the_reason_by_dm_test() -> Nil {
  let fix = start_fixture()
  add_message(fix, "300000000000000001", owner, "100000000000000001", True)
  failed(fix, "provider down")
  let assert [op] = wait_ops(fix, 1, 10_000)
  assert text_field(op, "op") == "dm"
  assert text_field(op, "user_id") == owner
  assert text_field(op, "content") == "-# the turn failed: provider down"
  stop_fixture(fix)
}

pub fn another_person_in_an_unnamed_channel_gets_no_reason_test() -> Nil {
  let fix = start_fixture()
  let second = "500000000000000002"
  allow(fix, second)
  add_message(fix, "300000000000000001", second, "100000000000000001", True)
  failed(fix, "provider down")
  let assert [op] = wait_ops(fix, 1, 10_000)
  assert text_field(op, "op") == "send"
  assert text_field(op, "channel_id") == "300000000000000001"
  assert text_field(op, "content")
    == "-# the turn failed, the reason is in albedo"
  stop_fixture(fix)
}

pub fn the_owner_dm_gets_the_reason_on_one_line_test() -> Nil {
  let fix = start_fixture()
  let reason = "boom\nsecond\tline " <> string.repeat("x", 400)
  failed(fix, reason)
  let assert [op] = wait_ops(fix, 1, 10_000)
  assert text_field(op, "op") == "dm"
  assert text_field(op, "user_id") == owner
  let content = text_field(op, "content")
  let prefix = "-# the turn failed: "
  assert string.starts_with(content, prefix <> "boom second line ")
  assert !string.contains(content, "\n")
  assert scalars.length(content) <= scalars.length(prefix) + 300
  stop_fixture(fix)
}

pub fn two_people_alternating_are_each_told_once_test() -> Nil {
  let fix = start_fixture()
  let second = "500000000000000002"
  allow(fix, second)
  add_message(fix, "300000000000000001", owner, "100000000000000001", False)
  let heartbeat = fn() {
    manager.observe(fix.gateway, session, extension.TurnStarted(None))
    manager.observe(fix.gateway, session, extension.TurnFailed("down"))
    manager.observe(fix.gateway, session, extension.TurnEnded(False))
    flush(fix)
  }
  heartbeat()
  assert list.length(wait_ops(fix, 1, 10_000)) == 1
  add_message(fix, "300000000000000002", second, "100000000000000002", False)
  heartbeat()
  let seen = wait_ops(fix, 2, 10_000)
  assert list.length(seen) == 2
  let assert Ok(last) = list.last(seen)
  assert text_field(last, "channel_id") == "300000000000000002"
  add_message(fix, "300000000000000003", owner, "100000000000000003", False)
  heartbeat()
  assert list.length(wait_ops(fix, 3, 100)) == 2
  add_message(fix, "300000000000000004", second, "100000000000000004", False)
  heartbeat()
  assert list.length(wait_ops(fix, 3, 100)) == 2
  manager.observe(fix.gateway, session, extension.TurnStarted(None))
  manager.observe(fix.gateway, session, extension.TurnEnded(False))
  flush(fix)
  heartbeat()
  let seen = wait_ops(fix, 3, 10_000)
  assert list.length(seen) == 3
  let assert Ok(last) = list.last(seen)
  assert text_field(last, "channel_id") == "300000000000000004"
  stop_fixture(fix)
}

pub fn a_failed_notice_is_not_retried_while_failures_continue_test() -> Nil {
  let fix = start_fixture()
  add_message(fix, "300000000000000001", owner, "100000000000000001", False)
  let _ = actor.call(fix.bot, 5000, Fail(True, _))
  manager.observe(fix.gateway, session, extension.TurnStarted(None))
  manager.observe(fix.gateway, session, extension.TurnFailed("down"))
  manager.observe(fix.gateway, session, extension.TurnEnded(False))
  flush(fix)
  assert list.length(wait_ops(fix, 1, 10_000)) == 1
  manager.observe(fix.gateway, session, extension.TurnStarted(None))
  manager.observe(fix.gateway, session, extension.TurnFailed("down"))
  manager.observe(fix.gateway, session, extension.TurnEnded(False))
  flush(fix)
  assert list.length(wait_ops(fix, 2, 100)) == 1
  assert manager.status(fix.gateway, fix.bot_id).state == "online"
  stop_fixture(fix)
}

pub fn a_turn_without_a_bot_leaves_no_notice_behind_test() -> Nil {
  let fix = start_fixture()
  let other = "session-without-a-bot"
  manager.observe(fix.gateway, other, extension.TurnStarted(None))
  manager.observe(fix.gateway, other, extension.TurnFailed("down"))
  manager.observe(fix.gateway, other, extension.TurnEnded(False))
  flush(fix)
  assert manager.notice_count(fix.gateway) == 0
  assert ops(fix) == []
  stop_fixture(fix)
}

pub fn a_cancelled_turn_sends_no_notice_test() -> Nil {
  let fix = start_fixture()
  add_message(fix, "300000000000000001", owner, "100000000000000001", False)
  manager.observe(fix.gateway, session, extension.TurnStarted(None))
  manager.observe(fix.gateway, session, extension.TurnEnded(True))
  flush(fix)
  assert wait_ops(fix, 1, 100) == []
  assert manager.notice_count(fix.gateway) == 0
  stop_fixture(fix)
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
