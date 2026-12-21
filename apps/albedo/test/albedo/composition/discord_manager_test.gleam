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

import albedo/history/conversation
import albedo/session/inbox
import albedo/storage/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_ext_discord/extension as discord_extension
import albedo_ext_discord/ledger
import albedo_ext_discord/manager
import albedo_ext_discord/memory
import albedo_ext_discord/port
import albedo_model as types
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}

const bot = "bot-1"

/// One launch: the token it was given, its line callback, and the process
/// standing in for it.
type Launch {
  Launch(token: String, line: fn(String) -> Nil, pid: process.Pid)
}

fn opener(launches: Subject(Launch)) -> port.Opener {
  fn(env, on_line) {
    let assert Ok(token) = list.key_find(env, "ALBEDO_DISCORD_TOKEN")
    let pid = process.spawn_unlinked(fn() { process.sleep_forever() })
    process.send(launches, Launch(token, on_line, pid))
    let stop = fn() { process.kill(pid) }
    Ok(port.Bot(pid, fn(_, _) { Error("fake bot") }, stop, stop))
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
      opener(launches),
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
fn repeat(line: fn(String) -> Nil, text: String, count: Int) -> Nil {
  case count {
    0 -> Nil
    _ -> {
      line(text)
      // nolint: albedo_test_sleep -- Pacing interval between stub helper stdout lines.
      process.sleep(20)
      repeat(line, text, count - 1)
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

pub fn a_bot_process_that_stops_writing_is_killed_and_restarted_test() -> Nil {
  let #(_db, home, gateway, launches) = start()
  let first = launched(launches)
  first.line("{\"type\":\"status\",\"state\":\"online\"}")
  // It promises a line every 50 ms and keeps that up past a tick.
  repeat(first.line, "{\"type\":\"alive\",\"every_ms\":50}", 150)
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
