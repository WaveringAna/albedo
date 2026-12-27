//// The Discord manager's lifecycle with its bot processes replaced: an
//// injected opener records each launch and hands the test the line
//// callback the real process would write to.
////
//// Defects: a bot whose process reported a fatal failure (a rejected
//// token) restarted by a later reconciliation; a fatal bot not restarted
//// once its token changes or it is disabled and enabled again; a line the
//// old process wrote before a disable that turns the disabled bot back to
//// connecting or reconnecting. These replaced the fatal-close and
//// line-in-flight cases of extensions/discord/e2e/discord_test.py, which needed a real bot
//// against a fake gateway, a three-second sleep, and an inspection probe
//// that held the reader. A bot process that stops writing the lines it
//// promised is stuck, and left running it keeps the bot offline until the
//// daemon restarts. A bot started before startup settles delivers
//// messages the memory peer never captures, and one started by a Discord
//// extension the host quarantined injects messages it should not, so none
//// starts until startup settles with Discord active.

import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/storage/sessions/family
import albedo/records/transfer/moves
import albedo/records/transfer/transfers
import albedo/runtime/services/core_store
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo_env
import albedo_ext_discord/extension as discord_extension
import albedo_ext_discord/gateway/manager
import albedo_ext_discord/gateway/port
import albedo_ext_discord/ledger
import albedo_ext_discord/messages/memory
import albedo_model as types
import albedo_property
import albedo_protect
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/input
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

const bot = "bot-1"

/// One launch: the token it was given, its line callback, and the process
/// standing in for it.
type Launch {
  Launch(token: String, line: fn(String) -> Nil, pid: process.Pid)
}

fn opener(
  launches: Subject(Launch),
  on_call: fn(List(#(String, json.Json))) -> Nil,
) -> port.Opener {
  fn(env, on_line) {
    let assert Ok(token) = list.key_find(env, "ALBEDO_DISCORD_TOKEN")
    let pid = process.spawn_unlinked(fn() { process.sleep_forever() })
    process.send(launches, Launch(token, on_line, pid))
    let stop = fn() { process.kill(pid) }
    let call = fn(fields, _timeout) {
      on_call(fields)
      Error("fake bot")
    }
    Ok(port.Bot(pid, call, stop, stop))
  }
}

fn start() -> #(store.Store, String, manager.Manager, Subject(Launch)) {
  start_gated(None)
}

fn start_gated(
  memory: Option(memory.Hooks),
) -> #(store.Store, String, manager.Manager, Subject(Launch)) {
  let home = scratch.directory("discord-manager-")
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) =
    conversation.create(
      db,
      session_info.Info(
        "s",
        "discord",
        "/tmp",
        "scripted",
        "m",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let scope = storage.new(db, "discord", ledger.tables)
  let assert Ok(Nil) = ledger.initialise(scope, inbox.extension_inbox())
  write(
    db,
    "INSERT INTO discord_bots(id,session,name,token,owner_id) VALUES('"
      <> bot
      <> "','s','bot','token-a','100000000000000001')",
  )
  let launches = process.new_subject()
  let gateway = manager.new()
  let assert Ok(_) =
    manager.start_with(
      gateway,
      scope,
      home,
      inbox.extension_inbox(),
      fn(_, _, _) { Nil },
      fn(_) { True },
      opener(launches, fn(_) { Nil }),
      memory,
    )
  #(db, home, gateway, launches)
}

fn write(db: store.Store, sql: String) -> Nil {
  let assert Ok(_) = store_fixture.write(db, sql, [])
  Nil
}

fn launched(launches: Subject(Launch)) -> Launch {
  let assert Ok(launch) = process.receive(launches, 5000)
  launch
}

/// `line` written every 20 ms for `count` times.
fn repeat(
  line: fn(String) -> Nil,
  text: String,
  count: Int,
  launches: Subject(Launch),
) -> Nil {
  case count {
    0 -> Nil
    _ -> {
      line(text)
      assert process.receive(launches, 20) == Error(Nil)
      repeat(line, text, count - 1, launches)
    }
  }
}

/// No launch happened: reconciliation launches synchronously, so after
/// `reconcile` any launch is already in the mailbox.
fn none_launched(launches: Subject(Launch)) -> Nil {
  assert process.receive(launches, 0) == Error(Nil)
}

fn state(gateway: manager.Manager) -> String {
  manager.status(gateway, bot).state
}

fn stop(gateway: manager.Manager, home: String) -> Nil {
  let assert Ok(pid) = manager.pid(gateway)
  // The actor is linked to the test process that started it.
  process.unlink(pid)
  process.kill(pid)
  scratch.cleanup(home)
}

pub fn a_fatal_bot_stays_down_until_its_token_changes_test() -> Nil {
  let #(db, home, gateway, launches) = start()
  let first = launched(launches)
  assert first.token == "token-a"
  first.line("{\"type\":\"fatal\",\"detail\":\"the token was rejected\"}")
  first.line("{\"type\":\"exited\",\"status\":1}")
  assert state(gateway) == "failed"
  manager.reconcile(gateway)
  manager.reconcile(gateway)
  none_launched(launches)
  assert state(gateway) == "failed"
  // A new token is a new chance.
  write(db, "UPDATE discord_bots SET token='token-b'")
  manager.reconcile(gateway)
  let second = launched(launches)
  assert second.token == "token-b"
  second.line("{\"type\":\"fatal\",\"detail\":\"rejected again\"}")
  second.line("{\"type\":\"exited\",\"status\":1}")
  manager.reconcile(gateway)
  none_launched(launches)
  // So is disabling and enabling it.
  write(db, "UPDATE discord_bots SET enabled=0")
  manager.reconcile(gateway)
  assert state(gateway) == "disabled"
  none_launched(launches)
  write(db, "UPDATE discord_bots SET enabled=1")
  manager.reconcile(gateway)
  let third = launched(launches)
  assert third.token == "token-b"
  stop(gateway, home)
}

pub fn a_line_from_before_a_disable_cannot_undo_it_test() -> Nil {
  let #(db, home, gateway, launches) = start()
  let first = launched(launches)
  first.line("{\"type\":\"status\",\"state\":\"online\"}")
  assert state(gateway) == "online"
  write(db, "UPDATE discord_bots SET enabled=0")
  manager.reconcile(gateway)
  assert state(gateway) == "disabled"
  // The closed process's last words arrive after the disable.
  first.line("{\"type\":\"status\",\"state\":\"reconnecting\"}")
  first.line("{\"type\":\"exited\",\"status\":1}")
  assert state(gateway) == "disabled"
  manager.reconcile(gateway)
  assert state(gateway) == "disabled"
  none_launched(launches)
  stop(gateway, home)
}

fn record_typing(
  typing: Subject(String),
  fields: List(#(String, json.Json)),
) -> Nil {
  let request = json.to_string(json.object(fields))
  let decoder = {
    use op <- decode.field("op", decode.string)
    use channel <- decode.field("channel_id", decode.string)
    decode.success(#(op, channel))
  }
  case json.parse(request, decoder) {
    Ok(#("typing", channel)) -> process.send(typing, channel)
    _ -> Nil
  }
}

/// An inbox whose letters never wait: every posted letter counts as read.
fn read_inbox() -> input.Inbox {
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

fn typing_world(
  stage: session_info.Stage,
) -> #(manager.Manager, Subject(String), String, Launch) {
  let home = scratch.directory("discord-manager-")
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = family.initialise(db)
  let assert Ok(_) =
    conversation.create(
      db,
      session_info.Info(
        "s",
        "discord",
        "/tmp",
        "scripted",
        "m",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  write(
    db,
    "UPDATE sessions SET stage = '"
      <> session_info.stage_name(stage)
      <> "' WHERE id = 's'",
  )
  let assert Ok(Nil) = store_fixture.publish_defaults(db, ["discord"])
  let scope = storage.new(db, "discord", ledger.tables)
  let assert Ok(Nil) = ledger.initialise(scope, inbox.extension_inbox())
  write(
    db,
    "INSERT INTO discord_bots(id,session,name,token,owner_id) VALUES('"
      <> bot
      <> "','s','bot','token-a','100000000000000001')",
  )
  let launches = process.new_subject()
  let typing = process.new_subject()
  let gateway = manager.new()
  let assert Ok(_) =
    manager.start_with(
      gateway,
      scope,
      home,
      read_inbox(),
      fn(_, _, _) { Nil },
      fn(_) { True },
      opener(launches, record_typing(typing, _)),
      None,
    )
  manager.reconcile(gateway)
  let launch = launched(launches)
  launch.line(
    "{\"type\":\"status\",\"state\":\"online\",\"user\":{\"id\":\"900000000000000001\",\"username\":\"albedo-bot\"}}",
  )
  assert state(gateway) == "online"
  #(gateway, typing, home, launch)
}

fn say(launch: Launch, channel: String) -> Nil {
  launch.line(
    "{\"type\":\"message\",\"message\":{\"id\":\"100000000000000001\",\"channel_id\":\""
    <> channel
    <> "\",\"is_dm\":true,\"content\":\"hi\",\"author\":{\"id\":\"100000000000000001\",\"username\":\"owner\"}}}",
  )
}

/// A bot started mid-turn misses `TurnStarted`. The stored stage determines
/// whether `Responding` starts typing for the message the turn read.
fn typing_after_responding(
  stage: session_info.Stage,
  timeout: Int,
) -> Result(String, Nil) {
  let #(gateway, typing, home, launch) = typing_world(stage)
  say(launch, "200000000000000002")
  manager.observe(gateway, "s", extension.Responding)
  let typed = process.receive(typing, timeout)
  stop(gateway, home)
  typed
}

pub fn a_bot_started_mid_turn_shows_typing_when_the_model_answers_test() -> Nil {
  assert typing_after_responding(session_info.Model, 10_000)
    == Ok("200000000000000002")
  assert typing_after_responding(session_info.Idle, 1000) == Error(Nil)
}

pub fn typing_modes_follow_the_setting_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let home = scratch.directory("discord-typing-modes-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  fresh_vm.run(
    "'albedo@assembly@composition@messaging@discord_manager_test':isolated_typing_modes()",
    [#("ALBEDO_HOME", home), #("HOME", home)],
  )
}

/// Runs in the VM the test starts, where `discord.typing` is read from a
/// private `ALBEDO_HOME`.
pub fn isolated_typing_modes() -> Nil {
  let home = albedo_env.get("ALBEDO_HOME")
  set_typing(home, "")
  let #(gateway, typing, dir, launch) = typing_world(session_info.Idle)
  say(launch, "200000000000000002")
  manager.observe(gateway, "s", extension.TurnStarted(None))
  manager.observe(
    gateway,
    "s",
    extension.CallWriting("python", "discord.send("),
  )
  assert process.receive(typing, 200) == Error(Nil)
  manager.observe(gateway, "s", extension.Responding)
  assert process.receive(typing, 10_000) == Ok("200000000000000002")
  manager.observe(gateway, "s", extension.TurnEnded(False))
  set_typing(home, "tool")
  manager.reconcile(gateway)
  say(launch, "200000000000000003")
  manager.observe(gateway, "s", extension.TurnStarted(None))
  manager.observe(gateway, "s", extension.Responding)
  assert process.receive(typing, 200) == Error(Nil)
  manager.observe(gateway, "s", extension.CallWriting("python", ""))
  assert process.receive(typing, 10_000) == Ok("200000000000000003")
  manager.observe(gateway, "s", extension.TurnEnded(False))
  set_typing(home, "send")
  manager.reconcile(gateway)
  say(launch, "200000000000000004")
  manager.observe(gateway, "s", extension.TurnStarted(None))
  manager.observe(gateway, "s", extension.CallWriting("python", "discord.dm("))
  assert process.receive(typing, 200) == Error(Nil)
  manager.observe(
    gateway,
    "s",
    extension.CallWriting("python", "discord.send("),
  )
  assert process.receive(typing, 10_000) == Ok("200000000000000004")
  manager.observe(gateway, "s", extension.TurnEnded(False))
  send_shows_once_through_the_real_progress_path(gateway, typing, launch)
  stop(gateway, dir)
  Nil
}

fn set_typing(home: String, typing: String) -> Nil {
  let value = case typing {
    "" -> "{}"
    value -> "{\"discord\":{\"typing\":\"" <> value <> "\"}}"
  }
  let _ = scratch.write(home, "extensions.json", value)
  Nil
}

fn forward_to_manager(
  gateway: manager.Manager,
  heard: Subject(String),
) -> extension.Extension {
  extension.Extension(
    "typing-listener",
    "forwards session events to the manager",
    [],
    [
      extension.ManagedPlugin(fn(_) {
        Ok(
          extension.Managed(..extension.empty(), observe: fn(_, event) {
            manager.observe(gateway, "s", event)
            case event {
              extension.CallWriting(name, code) ->
                process.send(heard, "writing:" <> name <> ":" <> code)
              extension.CallSent(_) -> process.send(heard, "sent")
              _ -> Nil
            }
          }),
        )
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn send_shows_once_through_the_real_progress_path(
  gateway: manager.Manager,
  typing: Subject(String),
  launch: Launch,
) -> Nil {
  let channel = "200000000000000005"
  say(launch, channel)
  let heard = process.new_subject()
  let assert h.Reply([types.ArgumentsDelta(0, name, arguments)], h.Ends(turn)) =
    h.python("c1", "# discord.send(")
  let assert [before, after] = string.split(arguments, "discord.")
  let reply =
    h.Reply(
      [
        types.ArgumentsDelta(0, name, before <> "discord."),
        types.ArgumentsDelta(0, name, after),
      ],
      h.Ends(turn),
    )
  let harness =
    h.start([reply, h.text("done")], [forward_to_manager(gateway, heard)])
  let _ = h.say(harness, "hello")
  h.idle(harness, 60_000)
  assert process.receive(typing, 10_000) == Ok(channel)
  assert process.receive(heard, 10_000) == Ok("writing:python:# discord.")
  assert process.receive(heard, 10_000) == Ok("writing:python:# discord.send(")
  assert process.receive(heard, 10_000) == Ok("sent")
  assert process.receive(heard, 10_000) == Ok("sent")
  assert process.receive(heard, 100) == Error(Nil)
  assert process.receive(typing, 0) == Error(Nil)
  h.stop(harness)
}

pub fn a_bot_process_that_stops_writing_is_killed_and_restarted_test() -> Nil {
  let #(_db, home, gateway, launches) = start()
  let first = launched(launches)
  first.line("{\"type\":\"status\",\"state\":\"online\"}")
  // It promises a line every 50 ms and keeps that up past a tick.
  repeat(first.line, "{\"type\":\"alive\",\"every_ms\":50}", 150, launches)
  none_launched(launches)
  assert process.is_alive(first.pid)
  // Then it goes quiet, as a helper whose event loop is stuck would.
  let assert Ok(second) = process.receive(launches, 10_000)
  assert !process.is_alive(first.pid)
  assert second.token == "token-a"
  stop(gateway, home)
}

pub fn no_bot_starts_until_startup_settles_test() -> Nil {
  let assert Ok(#(registry, stop_registry)) = peers.start(["discord", "honcho"])
  let #(_db, home, gateway, launches) =
    start_gated(Some(production_hooks(registry)))
  manager.reconcile(gateway)
  none_launched(launches)
  // Startup settles with Discord active: the next periodic tick launches the
  // bot without an explicit reconcile.
  peers.retain(registry, ["discord", "honcho"])
  let launch = launched(launches)
  assert launch.token == "token-a"
  stop(gateway, home)
  stop_registry()
}

pub fn a_quarantined_discord_starts_no_bot_test() -> Nil {
  let assert Ok(#(registry, stop_registry)) = peers.start(["discord", "honcho"])
  let #(_db, home, gateway, launches) =
    start_gated(Some(production_hooks(registry)))
  peers.retain(registry, ["honcho"])
  manager.reconcile(gateway)
  none_launched(launches)
  stop(gateway, home)
  stop_registry()
}

/// The hooks Discord's startup builds, on a handle scoped to Discord.
fn production_hooks(registry: peers.Peers) -> memory.Hooks {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  discord_extension.memory_hooks(extension.Startup(
    inbox.extension_inbox(),
    fn(_, _, _) { Nil },
    selection.Selection(
      enabled_by_default: fn(name) { name == "discord" },
      session_allows: fn(_, _, name) { name == "discord" },
      raised_caps: fn() { [] },
      raise_cap: fn(_, _) { Ok(Nil) },
    ),
    peers.scope(registry, "discord"),
    storage.new(db, "discord", ledger.tables),
    sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    editor_mcp.no_servers(),
  ))
}
