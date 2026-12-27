//// Mailbox coalescing and clock-dependent recovery cannot be ordered through
//// session E2E. These tests keep activity and turn-end boundaries deterministic.
//// The property replays generated histories of activity, probe outcomes and
//// catalogue changes against the documented policy (extensions/mcp/README.md):
//// probe only on activity with a server offline and no refresh pending,
//// back off from each failed probe's completion, doubling to twenty times
//// the retry, ask for a refresh only at a turn's end, and keep every reason
//// until the watcher is replaced. An editor's server reaches its session
//// through the same watcher as a configured one: one whose catalogue changed
//// asks the session to refresh when a turn ends, and one that did not start
//// is probed with the editor's own environment until it does.

import albedo/assembly/composition/mcp_owner_support
import albedo/lifecycle/host_install
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/servers/watcher
import albedo_property
import albedo_protect
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/worker
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import qcheck

/// A server that says it changed again and again while a turn runs leaves
/// one reason, so the watcher holds as much as for one change.
pub fn a_server_that_keeps_changing_is_remembered_once_test() -> Nil {
  let once = watcher.changed(watcher.new(100, 0), "busy")
  let often =
    int.range(from: 0, to: 1000, with: once, run: fn(state, _) {
      watcher.changed(state, "busy")
    })
  assert string.inspect(often) == string.inspect(once)
  let both = watcher.changed(often, "other")
  assert string.inspect(both) != string.inspect(once)
  assert watcher.refresh_reason(both, True)
    == Some("MCP server busy changed what it offers")
}

pub fn failed_probes_back_off_from_completion_and_activity_is_required_test() -> Nil {
  let initial = watcher.new(100, 0)
  watcher.should_probe(initial, True, 99) |> should.be_false
  watcher.should_probe(initial, False, 1000) |> should.be_false
  let failed = watcher.probed(initial, [], 150)
  watcher.should_probe(failed, True, 249) |> should.be_false
  watcher.should_probe(failed, True, 250) |> should.be_true
  let failed = watcher.probed(failed, [], 300)
  watcher.should_probe(failed, True, 499) |> should.be_false
  watcher.should_probe(failed, True, 500) |> should.be_true
}

pub fn repeated_failures_retain_the_capped_recovery_window_test() -> Nil {
  let _ =
    list.fold(
      [100, 200, 400, 800, 1600, 2000, 2000],
      watcher.new(100, 0),
      fn(state, wait) {
        let failed = watcher.probed(state, [], 10_000)
        watcher.should_probe(failed, True, 10_000 + wait - 1) |> should.be_false
        watcher.should_probe(failed, True, 10_000 + wait) |> should.be_true
        failed
      },
    )
  Nil
}

pub fn recovery_waits_for_turn_end_and_repeats_until_replaced_test() -> Nil {
  let pending = watcher.new(100, 0) |> watcher.probed(["a", "b"], 150)
  watcher.refresh_reason(pending, False) |> should.equal(None)
  watcher.should_probe(pending, True, 10_000) |> should.be_false
  watcher.refresh_reason(pending, True)
  |> should.equal(Some("MCP server a is reachable again"))
  let changed = watcher.changed(pending, "b")
  watcher.refresh_reason(changed, True)
  |> should.equal(watcher.refresh_reason(pending, True))
}

/// Activity queued before adoption folds into one burst whose first
/// callback runs, and the runtime's death ends the watcher normally.
pub fn queued_turn_end_uses_first_callback_and_runtime_death_stops_watcher_test() -> Nil {
  let runtime = mcp_owner_support.start_runtime()
  let assert Ok(watching) =
    watcher.start(extension.preparation_owner(runtime.pid), [], 100)
  let refreshed = process.new_subject()
  let wrong = process.new_subject()
  let observer = watcher.observer(watching)
  // Queued while the watcher waits for adoption.
  watcher.report(watching, "a")
  watcher.observe(observer, False, fn(reason) {
    process.send(refreshed, reason)
  })
  watcher.observe(observer, True, fn(_) { process.send(wrong, Nil) })
  watcher.observe(observer, False, fn(_) { process.send(wrong, Nil) })
  let adopt = fn() { worker.adopt_handle(watcher.handle(watching)) }
  mcp_owner_support.on_runtime(runtime, adopt) |> should.equal(Ok(Nil))
  process.receive(refreshed, 5000)
  |> should.equal(Ok("MCP server a changed what it offers"))
  // The same sender's next adoption is answered after the queued activity.
  mcp_owner_support.on_runtime(runtime, adopt) |> should.equal(Ok(Nil))
  process.receive(wrong, 0) |> should.equal(Error(Nil))
  let monitor = process.monitor(worker.pid(watcher.handle(watching)))
  mcp_owner_support.kill_wait(runtime.pid)
  mcp_owner_support.down(monitor) |> should.equal(process.Normal)
}

/// The editor's `fake` server, advertised from a saved catalogue that lists
/// nothing, offers `echo` when its connector checks it, so the session is
/// asked to refresh once a turn ends. The check runs in the background, so
/// each turn end asks again until the refresh arrives.
pub fn an_editor_server_that_changed_asks_its_session_to_refresh_test() -> Nil {
  let control = scratch.directory("albedo-mcp-watcher-")
  let stale = catalogue.encode(#([], catalogue.Summary("", [], [], [], [])))
  let overlay =
    editor_mcp.Overlay(
      [mcp_owner_support.fake_editor_server("fake", control)],
      fn(_, _) { Some(stale) },
      fn(_, _, _) { Nil },
      fn(_) { Nil },
      fn(_, _) { Nil },
    )
  let #(managed, _) =
    mcp_owner_support.prepare_editor(overlay, process.new_subject())
  use <- closed(fn() {
    managed.close()
    scratch.cleanup(control)
  })
  let refreshed = process.new_subject()
  let session =
    extension.Session(
      "caller",
      fn(_, _) { Error("no calls") },
      process.send(refreshed, _),
      fn() { False },
    )
  let turn_end = fn() { managed.observe(session, extension.TurnEnded(False)) }
  assert turn_ends_until(turn_end, refreshed, 100)
    == Ok("MCP server fake changed what it offers")
}

/// Runs `body`, then `close`, whether or not it passed.
fn closed(close: fn() -> Nil, body: fn() -> Nil) -> Nil {
  albedo_protect.finally(body, close)
}

/// The editor's `late` server has no program when the session prepares, so
/// it is offline; once its program exists, and runs only with the variable
/// the editor gave it, the watcher's probe finds it up on the saved
/// `retryMs` and the session is asked to refresh. Saved settings need an
/// `ALBEDO_HOME` of their own, so this runs in a VM of its own.
pub fn an_editor_server_that_starts_late_asks_its_session_to_refresh_test() -> Nil {
  let home = scratch.directory("albedo-mcp-watcher-home-")
  let _ = scratch.write(home, "extensions.json", "{\"mcp\":{\"retryMs\":1}}")
  use <- closed(fn() { scratch.cleanup(home) })
  fresh_vm.run(
    "'albedo@assembly@composition@mcp@mcp_watcher_test':late_editor_server()",
    [
      #("ALBEDO_HOME", home),
    ],
  )
}

pub fn late_editor_server() -> Nil {
  host_install.install()
  let control = scratch.directory("albedo-mcp-watcher-")
  let program = control <> "/late-server"
  let overlay =
    editor_mcp.Overlay(
      [
        editor_mcp.McpServer("late", program, [], [
          editor_mcp.EnvVariable("ALBEDO_EDITOR_SECRET", "literal"),
          editor_mcp.EnvVariable("FAKE_MCP_CONTROL", control),
        ]),
      ],
      fn(_, _) { None },
      fn(_, _, _) { Nil },
      fn(_) { Nil },
      fn(_, _) { Nil },
    )
  let #(managed, _) =
    mcp_owner_support.prepare_editor(overlay, process.new_subject())
  use <- closed(fn() {
    managed.close()
    scratch.cleanup(control)
  })
  let assert [warning] = managed.warnings
  assert string.starts_with(warning, "MCP server 'late' is unavailable")
  let _ =
    scratch.write(
      control,
      "late-server",
      "#!/bin/sh\n[ \"$ALBEDO_EDITOR_SECRET\" = literal ] || exit 3\nexec python3 "
        <> absname("../../e2e/fake_mcp_server.py")
        <> "\n",
    )
  scratch.chmod(control, "late-server", 0o755)
  let refreshed = process.new_subject()
  let session =
    extension.Session(
      "caller",
      fn(_, _) { Error("no calls") },
      process.send(refreshed, _),
      fn() { False },
    )
  let turn_end = fn() { managed.observe(session, extension.TurnEnded(False)) }
  assert turn_ends_until(turn_end, refreshed, 100)
    == Ok("MCP server late is reachable again")
}

/// Ends a turn with `turn_end` every 100 ms, `left` times at most, until the
/// session is asked to refresh.
fn turn_ends_until(
  turn_end: fn() -> Nil,
  refreshed: process.Subject(String),
  left: Int,
) -> Result(String, Nil) {
  turn_end()
  case process.receive(refreshed, 100), left {
    Ok(reason), _ -> Ok(reason)
    Error(Nil), 0 -> Error(Nil)
    Error(Nil), _ -> turn_ends_until(turn_end, refreshed, left - 1)
  }
}

type Op {
  /// Session activity `after` ms later, with or without a server offline,
  /// at a turn's end or not. A probe it starts finds `back` reachable and
  /// takes `took` ms.
  Activity(
    after: Int,
    offline: Bool,
    turn_ended: Bool,
    back: List(String),
    took: Int,
  )
  /// Activity `delta` ms from when the next probe is due, so the deadline
  /// itself is tried.
  Due(delta: Int, back: List(String), took: Int)
  /// A connector found server `name`'s catalogue changed.
  Changed(name: String)
}

fn op() -> qcheck.Generator(Op) {
  let names = qcheck.from_generators(qcheck.return("a"), [qcheck.return("b")])
  qcheck.from_weighted_generators(
    #(6, {
      use after <- qcheck.bind(qcheck.bounded_int(0, 3000))
      use offline <- qcheck.bind(
        qcheck.from_weighted_generators(#(4, qcheck.return(True)), [
          #(1, qcheck.return(False)),
        ]),
      )
      use turn_ended <- qcheck.bind(qcheck.bool())
      use back <- qcheck.bind(
        qcheck.from_weighted_generators(#(5, qcheck.return([])), [
          #(1, qcheck.map(names, fn(name) { [name] })),
        ]),
      )
      use took <- qcheck.map(qcheck.bounded_int(0, 400))
      Activity(after, offline, turn_ended, back, took)
    }),
    [
      #(1, qcheck.map(names, Changed)),
      #(3, {
        use delta <- qcheck.bind(qcheck.bounded_int(-1, 0))
        use took <- qcheck.map(qcheck.bounded_int(0, 400))
        Due(delta, [], took)
      }),
    ],
  )
}

/// What the documented policy expects between events.
type Expected {
  Expected(now: Int, reasons: List(String), failures: Int, due: Int)
}

pub fn the_watcher_follows_its_documented_policy_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use ops <- albedo_property.run(
    400,
    qcheck.generic_list(op(), qcheck.bounded_int(0, 40)),
  )
  let retry = 100
  let start = #(watcher.new(retry, 0), Expected(0, [], 0, retry))
  let _ =
    list.fold(ops, start, fn(pair, op) {
      let #(state, expected) = pair
      let op = case op {
        Due(delta, back, took) ->
          Activity(
            int.max(0, expected.due + delta - expected.now),
            True,
            True,
            back,
            took,
          )
        other -> other
      }
      case op {
        Changed(name) -> #(
          watcher.changed(state, name),
          Expected(
            ..expected,
            reasons: list.append(expected.reasons, [
              "MCP server " <> name <> " changed what it offers",
            ]),
          ),
        )
        Due(..) -> pair
        Activity(after, offline, _turn_ended, back, took) -> {
          let now = expected.now + after
          let due = expected.reasons == [] && offline && now >= expected.due
          assert watcher.should_probe(state, offline, now) == due
          let #(state, expected) = case due {
            False -> #(state, Expected(..expected, now:))
            True -> {
              let done = now + took
              let state = watcher.probed(state, back, done)
              case back {
                [] -> {
                  let wait =
                    int.min(retry * pow2(expected.failures), retry * 20)
                  #(
                    state,
                    Expected(done, [], expected.failures + 1, done + wait),
                  )
                }
                names -> #(
                  state,
                  Expected(
                    done,
                    list.map(names, fn(name) {
                      "MCP server " <> name <> " is reachable again"
                    }),
                    0,
                    done,
                  ),
                )
              }
            }
          }
          // A refresh is asked for only at a turn's end, and names the
          // oldest pending reason.
          assert watcher.refresh_reason(state, False) == None
          assert watcher.refresh_reason(state, True)
            == case expected.reasons {
              [first, ..] -> Some(first)
              [] -> None
            }
          #(state, expected)
        }
      }
    })
  Nil
}

fn pow2(n: Int) -> Int {
  case n {
    0 -> 1
    _ -> 2 * pow2(n - 1)
  }
}

@external(erlang, "filename", "absname")
fn absname(path: String) -> String
