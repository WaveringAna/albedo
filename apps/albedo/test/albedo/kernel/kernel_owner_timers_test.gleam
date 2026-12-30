//// A timer message of the kernel driver acts only when it is the one the
//// driver armed. A stale reattach spends a try or starts a second attach
//// after a later loss, and a stale backstop kill ends a kernel whose cell
//// was backgrounded again. E2E cannot make a timer fire at a chosen moment,
//// so these drive the real loop with a hand-built state.

import albedo/kernel/driver
import albedo/kernel/driver/owner as driver_owner
import albedo/kernel/kernel_link_fixture
import albedo/kernel/link
import albedo/kernel/process/supervision
import albedo/workspace/ssh
import albedo_clock
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/erlang/reference
import gleam/option.{None, Some}

type Heard {
  Orphaned
  Forgotten
}

/// A link that says when it is told to orphan or forget the kernel.
fn reporting_link(listener: Subject(Heard)) -> link.Link {
  link.Link(
    ..kernel_link_fixture.new(),
    forget: fn() {
      process.send(listener, Forgotten)
      Ok(Nil)
    },
    orphan: fn() {
      process.send(listener, Orphaned)
      Ok(Nil)
    },
  )
}

/// The least state the loop reads while it only waits: detached from its
/// kernel, nothing running, every try spent.
fn waiting(listener: Subject(Heard)) -> driver.State {
  driver.State(
    ..driver.detached(
      process.self(),
      reporting_link(listener),
      fn(_, _) { "{}" },
      "timers",
    ),
    retries: 40,
  )
}

fn serving(state: fn() -> driver.State) -> process.Pid {
  process.spawn_unlinked(fn() { driver_owner.serve(state()) })
}

/// Every message before this answer has been handled, or the driver is
/// gone.
fn barrier(kernel: process.Pid) -> Bool {
  let _ = driver.stale(kernel)
  process.is_alive(kernel)
}

fn heard(listener: Subject(Heard), what: Heard) -> Bool {
  process.receive(listener, 0) == Ok(what)
}

/// With every try spent, a reattach that fires is the one that gives the
/// kernel up. Only the timer the driver armed may do that.
pub fn a_reattach_nobody_armed_does_not_spend_a_try_test() -> Nil {
  let listener = process.new_subject()
  let token = reference.new()
  let kernel =
    serving(fn() { driver.State(..waiting(listener), reattach: Some(token)) })
  process.send(driver.ticks(kernel), driver.ReattachTimer(reference.new()))
  assert barrier(kernel)
  assert !heard(listener, Orphaned)
  process.send(driver.ticks(kernel), driver.ReattachTimer(token))
  let _ = barrier(kernel)
  let monitor = process.monitor(kernel)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(2000)
  assert !process.is_alive(kernel)
  assert heard(listener, Orphaned)
}

/// A kill timer armed for a cell that has since been backgrounded again
/// must not end the kernel the second time round.
pub fn a_backstop_kill_for_an_earlier_backgrounding_is_ignored_test() -> Nil {
  let listener = process.new_subject()
  let cell =
    driver.Running(
      timeout: 1000,
      at: 0,
      started_at: 0,
      summary: "",
      title: "",
      durable: False,
      synthesized: False,
      timer: reference.new(),
    )
  let kernel =
    serving(fn() {
      driver.State(
        ..waiting(listener),
        running: dict.from_list([#("cell", cell)]),
      )
    })
  process.send(
    driver.ticks(kernel),
    driver.BackstopKill("cell", reference.new()),
  )
  let alive = barrier(kernel)
  process.kill(kernel)
  assert alive
}

/// Expired remote grace must settle a waiting cell and forget its record,
/// without opening ssh or claiming that a new attach succeeded.
pub fn expired_remote_grace_settles_waiter_without_a_new_connection_test() -> Nil {
  let listener = process.new_subject()
  let answer = process.new_subject()
  let armed = process.new_subject()
  let token = reference.new()
  let caller = process.self()
  let kernel =
    serving(fn() {
      let tag = reference.new()
      let timer =
        process.send_after(
          driver.ticks(process.self()),
          60_000,
          driver.CellDeadline(tag),
        )
      process.send(armed, timer)
      let commands =
        ssh.Commands(
          argv: ["ssh"],
          bridge: "",
          signal: "",
          remove: "",
          gather: "",
          relay: "",
          promote: "",
          auth_sock: None,
        )
      driver.State(
        ..waiting(listener),
        remote: Some(supervision.Remote(commands, "unreachable")),
        give_up: Some(albedo_clock.monotonic_ms() - 1),
        retries: 0,
        reattach: Some(token),
        active: Some(driver.Active(
          reply: answer,
          tag:,
          timer:,
          caller: process.monitor(caller),
          id: "undefined",
        )),
      )
    })
  let monitor = process.monitor(kernel)
  let assert Ok(timer) = process.receive(armed, 10_000)
  process.send(driver.ticks(kernel), driver.ReattachTimer(token))
  let settled = process.receive(answer, 10_000) == Ok(Error(driver.Lost))
  let forgotten = process.receive(listener, 10_000) == Ok(Forgotten)
  let ended =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) {
      down.reason == process.Normal
    })
    |> process.selector_receive(2000)
    == Ok(True)
  process.kill(kernel)
  assert settled
  assert forgotten
  assert ended
  assert process.cancel_timer(timer) == process.TimerNotFound
  assert !heard(listener, Orphaned)
}
