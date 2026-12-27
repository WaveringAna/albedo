//// Waiters on a kernel that is still booting, and what becomes of the
//// kernel when they give up.
////
//// A boot is slow (a cold interpreter, a launcher, a zygote fork), and the
//// turns waiting on it can be cancelled or interrupted meanwhile. A kernel
//// that finishes booting for nobody must be ended rather than left running
//// unowned or handed to a later turn as if it were asked for, and every
//// waiter must get exactly one answer. E2E reached this by gating a real
//// launcher on a fifo; here the runtime opens kernels through a test opener
//// (`runtime.start_with_options`) that holds each boot until the test
//// releases it, every order of cancels and outcomes is replayed, and the
//// kernel handed back is a real driver whose link reports each frame sent.

import albedo/assembly/composition/extensions
import albedo/kernel as python
import albedo/kernel/driver
import albedo/kernel/driver/owner as driver_owner
import albedo/kernel/kernel_link_fixture
import albedo/kernel/link
import albedo/runtime
import albedo/runtime/admission
import albedo/runtime/boot/kernels
import albedo/runtime/state as runtime_state
import albedo/session/session_fixture
import albedo/support/scratch
import albedo_property
import albedo_sdk/store
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{None}
import gleam/string

/// A boot the opener holds: answer it to let it finish.
type Opening {
  Opening(
    owner: store.Store,
    id: String,
    cached: runtime_state.Cached,
    release: Subject(Result(Nil, String)),
  )
}

/// What a booted kernel did: a frame it was asked to send.
type Sent {
  Sent(String)
}

fn holding_opener(
  openings: Subject(Opening),
  sent: Subject(Sent),
  booted: Subject(Pid),
) -> runtime_state.KernelOpener {
  fn(owner, id, cached, _spare) {
    let release = process.new_subject()
    process.send(openings, Opening(owner, id, cached, release))
    case process.receive_forever(release) {
      Error(reason) -> Error(python.Unavailable(reason))
      Ok(Nil) -> {
        let kernel = fake_kernel(sent)
        process.send(booted, kernel)
        Ok(kernels.session_over(
          owner,
          id,
          cached,
          kernel,
          runtime_state.Fresh([], None, False, None),
        ))
      }
    }
  }
}

/// A real driver with no kernel behind it: it answers stops, and its link
/// reports each frame it would send.
fn fake_kernel(sent: Subject(Sent)) -> Pid {
  process.spawn_unlinked(fn() {
    driver_owner.serve(driver.detached(
      process.self(),
      link.Link(..kernel_link_fixture.new(), persist: fn(_, frame, _, _) {
        process.send(sent, Sent(frame))
        Ok(Nil)
      }),
      fn(_, _) { "{}" },
      "fake",
    ))
  })
}

fn await_down(pid: Pid) -> Bool {
  let monitor = process.monitor(pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { True })
  |> process.selector_receive_forever
}

/// The kernels the runtime holds, by session.
fn held(host: runtime.Runtime) -> List(#(String, Pid)) {
  runtime.held_kernels(host)
  |> list.map(fn(entry) { #(entry.0, { entry.1 }.kernel) })
}

type Waiter =
  #(admission.Ticket, Subject(Result(runtime.Session, python.Error)))

type Outcome {
  Ready
  Failed
}

/// One boot with `waiters` turns on it, the ones in `cancelled` cancelled
/// before it finishes, then finishing as `outcome`.
fn scenario(waiters: Int, cancelled: List(Int), outcome: Outcome) -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let openings = process.new_subject()
  let sent = process.new_subject()
  let booted = process.new_subject()
  let assert Ok(host) =
    runtime.start_with_options(
      ":memory:",
      extensions.Config([], []),
      runtime.Options(
        ..runtime.default_options(),
        open_kernel: holding_opener(openings, sent, booted),
        spares: 0,
      ),
    )
  session_fixture.initialise(host)
  // No conversation row: the preparation keys no saved settings, so the
  // boot is the only thing these waiters wait for.
  let answers =
    list.repeat(Nil, waiters)
    |> list.map(fn(_) {
      let answer = process.new_subject()
      let assert Ok(ticket) =
        runtime.open_session_request(host, "booting", workspace, process.send(
          answer,
          _,
        ))
      #(ticket, answer)
    })
  let described = string.inspect(#(waiters, cancelled, outcome))
  let opening = cancel_before_release(answers, openings, cancelled, described)
  process.send(opening.release, case outcome {
    Ready -> Ok(Nil)
    Failed -> Error("boot failed on purpose")
  })
  let kept = list.length(answers) > list.length(cancelled)
  let launched = case outcome {
    Ready -> {
      [process.receive_forever(booted)]
    }
    Failed -> []
  }
  let kernels = collect_kernels(answers, cancelled, outcome, described)
  // Each waiter had exactly one answer.
  list.each(answers, fn(waiter) {
    assert process.receive(waiter.1, 0) == Error(Nil) as described
  })
  check_held_kernels(host, outcome, kept, kernels, launched, described)
  runtime.stop(host)
  // Whatever booted is ended by now, and no cell ever reached it.
  list.each(launched, fn(kernel) {
    assert await_down(kernel) as described
  })
  assert process.receive(sent, 0) == Error(Nil) as described
  // A boot nobody waited for leaves no second boot behind.
  assert process.receive(openings, 0) == Error(Nil) as described
  scratch.cleanup(workspace)
}

/// Every order of one or two waiters, any of them cancelled, and either
/// outcome. Each wait is for the event it names, and the whole run is
/// bounded once: twelve scenarios take under a second on an idle machine,
/// and the limit only turns a lost event into a failure.
pub fn every_waiter_on_a_boot_gets_one_answer_and_an_unwanted_kernel_ends_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  list.each([Ready, Failed], fn(outcome) {
    scenario(1, [], outcome)
    scenario(1, [0], outcome)
    scenario(2, [], outcome)
    scenario(2, [0], outcome)
    scenario(2, [1], outcome)
    scenario(2, [0, 1], outcome)
  })
}

fn cancel_before_release(
  answers: List(Waiter),
  openings: Subject(Opening),
  cancelled: List(Int),
  described: String,
) -> Opening {
  let opening =
    list.fold(
      answers,
      process.new_selector() |> process.select_map(openings, Ok),
      fn(selector, waiter) { process.select_map(selector, waiter.1, Error) },
    )
    |> process.selector_receive_forever
  let assert Ok(opening) = opening as "a waiter was answered before the boot"
  list.index_map(answers, fn(waiter, index) {
    case list.contains(cancelled, index) {
      True -> runtime.cancel_request_ticket(waiter.0)
      False -> Nil
    }
  })
  // A cancelled waiter is answered at once, before the boot finishes.
  list.index_map(answers, fn(waiter, index) {
    case list.contains(cancelled, index) {
      True -> {
        let assert Error(_) = process.receive_forever(waiter.1) as described
        Nil
      }
      False -> Nil
    }
  })

  opening
}

fn collect_kernels(
  answers: List(Waiter),
  cancelled: List(Int),
  outcome: Outcome,
  described: String,
) -> List(Pid) {
  list.index_map(answers, fn(waiter, index) {
    case list.contains(cancelled, index) {
      True -> []
      False ->
        case process.receive_forever(waiter.1), outcome {
          Ok(session), Ready -> [session.kernel]
          Error(_), Failed -> []
          other, _ -> panic as string.inspect(#(described, other))
        }
    }
  })
  |> list.flatten
  |> list.unique
}

fn check_held_kernels(
  host: runtime.Runtime,
  outcome: Outcome,
  kept: Bool,
  kernels: List(Pid),
  launched: List(Pid),
  described: String,
) -> Nil {
  case outcome, kept {
    Ready, True -> {
      let assert [kernel] = kernels as described
      assert process.is_alive(kernel) as described
      assert held(host) == [#("booting", kernel)] as described
    }
    Ready, False -> {
      // Nobody waits any more: the booted kernel is ended, never loaded.
      list.each(launched, fn(kernel) {
        assert await_down(kernel) as described
      })
      assert held(host) == [] as described
    }
    Failed, _ -> {
      assert held(host) == [] as described
    }
  }
}
