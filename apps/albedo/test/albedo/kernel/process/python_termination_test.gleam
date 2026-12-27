//// Incomplete native verdicts must retain cleanup ownership. E2E cannot make
//// the signal helper return a partial response or duplicate a target identity.

import albedo/kernel/driver
import albedo/kernel/driver/owner as driver_owner
import albedo/kernel/kernel_link_fixture
import albedo/kernel/link
import albedo/kernel/process/launch
import albedo/kernel/process/native
import albedo/kernel/process/spare.{type Atomics}
import albedo/kernel/process/supervision
import albedo/kernel/process/termination
import albedo/runtime/boot/kernels
import albedo/support/tcp
import albedo_bytes/ids
import albedo_clock
import albedo_file
import albedo_ports/subprocess
import albedo_protect
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/option.{None, Some}
import gleam/string

/// A driver over a stand-in relay whose first ownership cleanup fails, so its
/// first stop cannot confirm and a second one can. `own` hears the groups the
/// driver takes over while it shuts down.
fn failing_stop_rig() -> StopRig {
  let listener = process.new_subject()
  let run_dir =
    "/tmp/albedo-shutdown-"
    <> int.to_string(albedo_clock.system_ms())
    <> "-"
    <> int.to_string(int.random(1_000_000_000))
  let _ = make_dir(run_dir)
  let attempts = atomics_new(1, [])
  let forget = fn() {
    case atomics_add_get(attempts, 1, 1) {
      1 -> Error("injected forget failure")
      _ -> Ok(Nil)
    }
  }
  let own = fn(groups) { process.send(listener, groups) }
  let ledger = link.Link(..kernel_link_fixture.new(), forget:, own:)
  let ready = process.new_subject()
  let relay = process.spawn_unlinked(fn() { stand_in_relay(ready) })
  let assert Ok(named) = process.receive(ready, 5000)
  let owner = process.self()
  let kernel =
    process.spawn_unlinked(fn() {
      driver_owner.serve(
        driver.State(
          ..driver.detached(owner, ledger, fn(_, _) { "{}" }, "shutdown-test"),
          conn: Some(driver.Relay(relay)),
          run_dir:,
        ),
      )
    })
  process.send(named, kernel)
  StopRig(kernel:, relay:, listener:, run_dir:)
}

type StopRig {
  StopRig(
    kernel: process.Pid,
    relay: process.Pid,
    listener: process.Subject(String),
    run_dir: String,
  )
}

/// A job transfer ordered after shutdown cannot be scheduled reliably in
/// E2E. This drives the real driver loop behind a stand-in relay, and the
/// real helper checks an absent process group.
pub fn late_job_is_owned_across_failed_cleanup_and_repeated_stop_test() -> Nil {
  let StopRig(kernel:, relay:, listener:, run_dir:) = failing_stop_rig()
  let monitor = process.monitor(kernel)
  let first = driver.stop(kernel)
  let owned = case process.receive(listener, 10_000) {
    Ok(groups) -> string.contains(groups, "\"late\"")
    Error(Nil) -> False
  }
  let second = driver.stop(kernel)
  let ended =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) {
      down.reason == process.Normal
    })
    |> process.selector_receive(2000)
    == Ok(True)
  process.kill(kernel)
  process.kill(relay)
  let _ = delete_tree(run_dir)
  let assert Error(_) = first
  assert owned
  assert second == Ok(Nil)
  assert ended
}

/// The swap that failed on stopping the old kernel's jobs finds that kernel
/// told to end, with its driver still owning what survived. Handing it back
/// as kept would leave every later cell waiting out its deadline.
pub fn an_upgrade_does_not_keep_a_kernel_whose_stop_failed_test() -> Nil {
  let StopRig(kernel:, relay:, run_dir:, ..) = failing_stop_rig()
  let monitor = process.monitor(kernel)
  let before = kernels.survives("test", kernel)
  let failed = driver.stop_jobs(kernel)
  let retained = process.is_alive(kernel) && driver.stopped(kernel)
  let kept = kernels.survives("test", kernel)
  let ended =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) {
      down.reason == process.Normal
    })
    |> process.selector_receive(2000)
    == Ok(True)
  process.kill(kernel)
  process.kill(relay)
  let _ = delete_tree(run_dir)
  assert before
  let assert Error(_) = failed
  assert retained
  assert !kept
  assert ended
}

/// Answers the driver's shutdown frame with a job that started late, then
/// hangs up, as a kernel's relay would.
fn stand_in_relay(ready: process.Subject(process.Subject(process.Pid))) -> Nil {
  let named = process.new_subject()
  process.send(ready, named)
  let assert Ok(kernel) = process.receive(named, 5000)
  let to_driver =
    process.unsafely_create_subject(kernel, pid_dynamic(process.self()))
  case process.receive(launch.commands(process.self(), kernel), 5000) {
    Ok(launch.Command(_)) -> {
      let frame =
        "{\"seq\":1,\"frame\":{\"type\":\"job_start\",\"id\":\"late\",\"pid\":2147483647,\"pgid\":2147483647}}"
      process.send(to_driver, launch.Data(<<frame:utf8>>))
      process.send(to_driver, launch.ExitStatus(0))
      let _ = process.receive(launch.commands(process.self(), kernel), 5000)
      Nil
    }
    _ -> Nil
  }
}

/// A kernel found lost whose cleanup was not confirmed keeps owning the
/// groups it could not prove gone.
pub fn unconfirmed_cleanup_retains_job_groups_test() -> Nil {
  let group =
    supervision.Proc(
      pid: Some(2_147_483_647),
      pgid: Some(2_147_483_647),
      leader: None,
      command: "",
      service: False,
      cell: None,
      started: None,
    )
  let ledger =
    link.Link(..kernel_link_fixture.new(), own: fn(_) {
      panic as "ownership was replaced"
    })
  let state =
    driver.State(
      ..driver.detached(process.self(), ledger, fn(_, _) { "{}" }, "k"),
      lost: True,
      groups: dict.from_list([#("missing", group)]),
      run_dir: "/tmp/missing-cleanup-listener",
    )
  let kept =
    driver_owner.record_lost(state, supervision.Unconfirmed("missing", []))
  assert supervision.job_specs(kept.groups)
    == [
      supervision.Target(
        "job missing",
        Some(2_147_483_647),
        Some(2_147_483_647),
        None,
      ),
    ]
  let assert termination.UnconfirmedCleanup(_) =
    termination.judge(["kernel"], [
      verdict("{\"label\":\"kernel\",\"gone\":false,\"signals\":17}"),
    ])
  Nil
}

@external(erlang, "atomics", "new")
fn atomics_new(size: Int, options: List(Nil)) -> Atomics

@external(erlang, "atomics", "add_get")
fn atomics_add_get(atomics: Atomics, index: Int, value: Int) -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> dynamic.Dynamic

@external(erlang, "file", "del_dir_r")
fn delete_tree(path: String) -> dynamic.Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn pid_dynamic(pid: process.Pid) -> dynamic.Dynamic

// Fault-inject checked-stop failure at the spare custodian's ownership
// boundaries; daemon E2E cannot choose these internal outcomes.
pub fn incomplete_native_cleanup_retains_jobs_and_spare_retry_authority_test() -> Nil {
  retry_spare()
  dead_custodian()
  failed_fork()
}

/// An adoption whose cleanup fails keeps the custodian for a stop that
/// retries the cleanup. The spare's program reads the adoption line and
/// exits, so the adoption finds no kernel socket.
fn retry_spare() -> Nil {
  let attempts = atomics_new(1, [])
  let cleanup = fn(_) {
    case atomics_add_get(attempts, 1, 1) {
      1 -> Error("injected cleanup failure")
      _ -> Ok(Nil)
    }
  }
  let assert Ok(head) = subprocess.on_path("head")
  let open = fn() {
    let assert Ok(port) =
      native.open(head, [
        native.Binary,
        native.Line(1_048_576),
        native.UseStdio,
        native.Eof,
        native.Args(["-n", "1"]),
      ])
    port
  }
  let handle = spare.hold(process.self(), open, dynamic.properties([]), cleanup)
  let monitor = process.monitor(handle.custodian)
  use <- albedo_protect.finally(after: fn() {
    process.kill(handle.custodian)
    process.demonitor_process(monitor)
  })
  assert spare.adopt(handle, spec("/tmp/absent-cleanup-socket"))
    == launch.Unconfirmed
  assert process.is_alive(handle.custodian)
  assert spare.current(handle)
  assert spare.stop(handle) == Ok(Nil)
  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down.reason })
    |> process.selector_receive(10_000)
  assert down == Ok(process.Normal) as "the custodian survived its stop"
  assert spare.stop(handle) == Ok(Nil)
  assert atomics_get(attempts, 1) == 2
}

/// A dead custodian's spare is cleaned up by the stop itself, from the
/// identity the handle kept, until a cleanup is confirmed.
fn dead_custodian() -> Nil {
  let custodian = process.spawn_unlinked(fn() { Nil })
  let monitor = process.monitor(custodian)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
  let settled = atomics_new(1, [])
  let attempts = atomics_new(1, [])
  let identity =
    dynamic.properties([
      #(
        atom.to_dynamic(atom.create("identity")),
        atom.to_dynamic(atom.create("retained")),
      ),
    ])
  let handle =
    spare.Spare(custodian, settled, identity, fn(fields) {
      assert fields == identity
      case atomics_add_get(attempts, 1, 1) {
        1 -> Error("not confirmed")
        _ -> {
          atomics_put(settled, 1, 1)
          Ok(Nil)
        }
      }
    })
  assert spare.stop(handle) == Error("not confirmed")
  assert spare.stop(handle) == Ok(Nil)
  assert spare.stop(handle) == Ok(Nil)
}

/// A fork whose kernel cleanup fails still records the forked identity,
/// and its unconfirmed adoption starts no other kernel.
fn failed_fork() -> Nil {
  // Under /tmp, as a socket path must fit in 108 bytes.
  let path = "/tmp/albedo-fork-cleanup-" <> ids.random_hex(8)
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Local,
      tcp.local_path(path),
      tcp.Binary,
      tcp.Packet(tcp.Line),
      tcp.Active(False),
    ])
  let server =
    process.spawn_unlinked(fn() {
      let assert Ok(socket) = tcp.accept(listener)
      let assert Ok(Nil) =
        tcp.send(socket, <<"{\"ready\":\"bundle\",\"pid\":2147483647}\n">>)
      let assert Ok(_) = tcp.recv(socket, 0, 10_000)
      tcp.close(socket)
    })
  use <- albedo_protect.finally(after: fn() {
    process.kill(server)
    tcp.close(listener)
    albedo_file.delete(path)
  })
  let recorded = process.new_subject()
  assert spare.forked_adopt(
      path,
      spec("/tmp/absent-fork-kernel"),
      fn(_) { Error("injected cleanup failure") },
      fn(fields) {
        assert decode.run(fields, decode.at(["pid"], decode.int))
          == Ok(2_147_483_647)
        process.send(recorded, Nil)
        Ok(Nil)
      },
    )
    == launch.Unconfirmed
  assert process.receive(recorded, 0) == Ok(Nil)
  assert launch.start(
      False,
      None,
      fn() { launch.Unconfirmed },
      fn(_) { panic as "unexpected adoption" },
      fn() { panic as "an unconfirmed fork started another kernel" },
    )
    == 3
}

fn spec(run_dir: String) -> spare.Spec {
  spare.Spec("/tmp", run_dir, "", "test")
}

@external(erlang, "atomics", "get")
fn atomics_get(atomics: Atomics, index: Int) -> Int

@external(erlang, "atomics", "put")
fn atomics_put(atomics: Atomics, index: Int, value: Int) -> Nil

fn verdict(text: String) -> dynamic.Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

pub fn a_surviving_group_is_described_and_a_malformed_verdict_confirms_nothing_test() -> Nil {
  let assert termination.UnconfirmedCleanup(
    "kernel: process group 12 survived TERM+KILL (a; b) (zombie)",
  ) =
    termination.judge(["kernel"], [
      verdict(
        "{\"label\":\"kernel\",\"gone\":false,\"pgid\":12,\"signals\":[\"TERM\",\"KILL\"],\"failures\":[\"a\",\"b\"],\"note\":\"zombie\"}",
      ),
    ])
  let assert termination.UnconfirmedCleanup(
    "termination helper returned an invalid target verdict",
  ) = termination.judge([], [verdict("{\"label\":\"kernel\",\"gone\":\"no\"}")])
  let assert Error("boom") =
    termination.answer(verdict("{\"ok\":false,\"error\":\"boom\"}"))
  Nil
}
