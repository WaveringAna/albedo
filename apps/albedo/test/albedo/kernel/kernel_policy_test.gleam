//// The pure rules that decide when a kernel is ended, forgotten, or kept:
//// the verdict on a silent kernel, reattach and grace bookkeeping, and
//// whether the signal helper confirmed cleanup. A wrong rule ends a kernel
//// holding a namespace, or leaves an orphan running. End-to-end runs reach
//// one case of each, and the boundaries and timers they cannot place are
//// checked here as properties over small domains.

import albedo/kernel as python
import albedo/kernel/driver
import albedo/kernel/process/process_probe.{
  type Sample, Halted, Live, Unsampled, Vanished,
}
import albedo/kernel/process/recovery
import albedo/kernel/process/termination
import albedo/kernel/process/wedge
import albedo/platform/host/environment
import albedo/runtime/state as runtime_state
import albedo_property
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import qcheck.{type Generator}

// The verdict on a silent kernel.

fn sample() -> Generator(Sample) {
  let cpu = qcheck.option_from(qcheck.bounded_int(0, 3000))
  qcheck.from_generators(qcheck.map(cpu, Live), [
    qcheck.map(cpu, Halted),
    qcheck.return(Vanished),
    qcheck.return(Unsampled),
  ])
}

/// A window, a CPU reading, and a time that put `20·used` within a few
/// milliseconds of the elapsed window, where Asleep turns into Spinning.
fn near_the_boundary() -> Generator(#(Int, Int, Int, Int)) {
  use #(since, first, elapsed, wobble) <- qcheck.map(qcheck.tuple4(
    qcheck.bounded_int(0, 100),
    qcheck.bounded_int(0, 1000),
    qcheck.bounded_int(0, 20_000),
    qcheck.bounded_int(-2, 2),
  ))
  let used = int.max(0, elapsed / 20 + wobble)
  #(since, first, since + elapsed, first + used)
}

pub fn a_silent_local_process_is_asleep_only_under_a_twentieth_of_the_cpu_test() -> Nil {
  use #(since, first, now, cpu) <- albedo_property.run(300, near_the_boundary())
  let verdict =
    wedge.classify(False, Live(Some(cpu)), Some(#(since, first)), now)
  let elapsed = now - since
  let expected = case elapsed {
    // No time has passed since the window opened: nothing to compare.
    0 -> wedge.Unresponsive
    _ ->
      case { cpu - first } * 20 < elapsed {
        True -> wedge.Asleep
        False -> wedge.Spinning
      }
  }
  assert verdict == expected
  // More CPU across the same window never makes a spinning kernel asleep.
  case verdict {
    wedge.Spinning -> {
      assert wedge.classify(
          False,
          Live(Some(cpu + 1)),
          Some(#(since, first)),
          now,
        )
        == wedge.Spinning
    }
    _ -> Nil
  }
}

pub fn only_a_local_live_sample_with_a_window_is_judged_by_cpu_test() -> Nil {
  use #(remote, sample, window, now) <- albedo_property.run(
    300,
    qcheck.tuple4(
      qcheck.bool(),
      sample(),
      qcheck.option_from(qcheck.tuple2(
        qcheck.bounded_int(0, 50),
        qcheck.bounded_int(0, 3000),
      )),
      qcheck.bounded_int(0, 100),
    ),
  )
  let verdict = wedge.classify(remote, sample, window, now)
  case remote, sample, window {
    // A remote pid is another machine's: no reading here explains it.
    True, _, _ -> {
      assert verdict == wedge.Unresponsive
    }
    False, Vanished, _ -> {
      assert verdict == wedge.Gone
    }
    False, Halted(_), _ -> {
      assert verdict == wedge.Stopped
    }
    False, Live(Some(_)), Some(#(since, _)) if now > since -> {
      assert verdict == wedge.Asleep || verdict == wedge.Spinning
    }
    False, _, _ -> {
      assert verdict == wedge.Unresponsive
    }
  }
}

pub fn the_cpu_window_opens_once_at_the_first_reading_test() -> Nil {
  use samples <- albedo_property.run(
    200,
    qcheck.generic_list(sample(), qcheck.bounded_int(0, 6)),
  )
  let #(window, _) =
    list.fold(samples, #(None, 0), fn(state, sample) {
      let #(window, now) = state
      #(wedge.window(window, sample, now), now + 1)
    })
  // The window is the first sample that carried a CPU time, at its time.
  let first =
    list.index_fold(samples, None, fn(found, sample, at) {
      case found, sample {
        None, Live(Some(cpu)) | None, Halted(Some(cpu)) -> Some(#(at, cpu))
        _, _ -> found
      }
    })
  assert window == first
}

pub fn ps_cpu_times_are_read_in_every_format_it_prints_test() -> Nil {
  assert process_probe.cpu_ms("0:00.05") == Some(50)
  assert process_probe.cpu_ms("0:01.23") == Some(1230)
  assert process_probe.cpu_ms("12:34.56") == Some(754_560)
  assert process_probe.cpu_ms("1:02:03.45") == Some(3_723_450)
  assert process_probe.cpu_ms("00:00:07") == Some(7000)
  assert process_probe.cpu_ms("soon") == None
}

// Reattaching a lost kernel.

fn place() -> Generator(recovery.Place) {
  qcheck.from_generators(qcheck.return(recovery.Local), [
    qcheck.return(recovery.Remote),
  ])
}

pub fn only_a_local_kernel_out_of_attempts_is_orphaned_test() -> Nil {
  use #(place, attempts, give_up, now) <- albedo_property.run(
    300,
    qcheck.tuple4(
      place(),
      qcheck.bounded_int(30, 50),
      qcheck.option_from(qcheck.bounded_int(0, 20)),
      qcheck.bounded_int(0, 20),
    ),
  )
  let decision = recovery.reattach(place, attempts, give_up, now)
  case place, give_up {
    // Losing SSH alone does not prove the kernel died: only its grace
    // deadline ends a remote kernel, however many attempts failed.
    recovery.Remote, Some(deadline) -> {
      assert decision
        == case now >= deadline {
          True -> recovery.Expire
          False -> recovery.AttachAgain
        }
    }
    _, _ -> {
      assert decision
        == case attempts >= 40 {
          True -> recovery.Orphan
          False -> recovery.AttachAgain
        }
    }
  }
}

pub fn repeated_losses_never_extend_a_remote_grace_deadline_test() -> Nil {
  use #(place, grace, losses) <- albedo_property.run(
    200,
    qcheck.tuple3(
      place(),
      qcheck.bounded_int(0, 120),
      qcheck.generic_list(
        qcheck.bounded_int(0, 1_000_000),
        qcheck.bounded_int(1, 5),
      ),
    ),
  )
  let losses = list.sort(losses, int.compare)
  let deadline =
    list.fold(losses, None, fn(deadline, now) {
      recovery.lost_at(place, deadline, grace, now)
    })
  let assert [first, ..] = losses
  assert deadline
    == case place {
      recovery.Remote -> Some(first + { grace + 60 } * 1000)
      recovery.Local -> None
    }
}

pub fn reattach_backoff_grows_and_stays_bounded_test() -> Nil {
  use #(place, attempts) <- albedo_property.run(
    200,
    qcheck.tuple2(place(), qcheck.bounded_int(0, 60)),
  )
  let wait = recovery.backoff(place, attempts)
  let bound = case place {
    recovery.Local -> 2000
    recovery.Remote -> 30_000
  }
  assert wait > 0 && wait <= bound
  assert recovery.backoff(place, attempts + 1) >= wait
}

pub fn only_the_armed_timer_of_a_closed_connection_is_accepted_test() -> Nil {
  use #(armed, open, fired) <- albedo_property.run(
    100,
    qcheck.tuple3(
      qcheck.option_from(qcheck.bounded_int(0, 2)),
      qcheck.bool(),
      qcheck.bounded_int(0, 2),
    ),
  )
  let accepted =
    recovery.accepts_timer(
      recovery.ReattachTimer(armed:, connection_open: open),
      fired,
    )
  assert accepted == { armed == Some(fired) && !open }
}

pub fn only_a_dead_process_with_no_local_trace_is_confirmed_gone_test() -> Nil {
  // A bridge's "gone" is believed only where no local process contradicts it.
  assert !recovery.confirmed_gone(recovery.Local, True)
  assert recovery.confirmed_gone(recovery.Local, False)
  assert recovery.confirmed_gone(recovery.Remote, True)
  assert recovery.no_hello(recovery.Busy) == recovery.AwaitHello
  assert recovery.no_hello(recovery.Stopped) == recovery.RetryConnection
  assert recovery.no_hello(recovery.Gone) == recovery.ConfirmLoss
  assert recovery.hello_deadline(recovery.Local, True, 100, 200) == 100
  assert recovery.hello_deadline(recovery.Local, False, 100, 200) == 200
  assert recovery.hello_deadline(recovery.Remote, True, 100, 200) == 200
}

pub fn a_claim_waits_for_what_is_left_of_the_window_test() -> Nil {
  use #(claims_by, now) <- albedo_property.run(
    200,
    qcheck.tuple2(qcheck.bounded_int(0, 20), qcheck.bounded_int(0, 20)),
  )
  let wait = recovery.claim_wait(claims_by, now)
  assert wait
    == case claims_by > now {
      True -> Ok(claims_by - now)
      False -> Error(Nil)
    }
}

// Confirming cleanup.

type Verdict {
  Verdict(label: String, gone: Bool)
  Malformed
}

fn label() -> Generator(String) {
  qcheck.from_generators(qcheck.return("kernel"), [
    qcheck.return("job a"),
    qcheck.return("job b"),
    qcheck.return(""),
  ])
}

fn verdict() -> Generator(Verdict) {
  qcheck.from_weighted_generators(
    #(9, qcheck.map2(label(), qcheck.bool(), Verdict)),
    [#(1, qcheck.return(Malformed))],
  )
}

pub fn cleanup_is_confirmed_only_by_one_gone_verdict_per_target_test() -> Nil {
  use #(expected, verdicts) <- albedo_property.run(
    400,
    qcheck.tuple2(
      qcheck.generic_list(label(), qcheck.bounded_int(0, 3)),
      qcheck.generic_list(verdict(), qcheck.bounded_int(0, 4)),
    ),
  )
  let counts =
    list.fold(verdicts, dict.new(), fn(counts, verdict) {
      case verdict {
        Verdict(label:, ..) ->
          dict.upsert(counts, label, fn(n) { option.unwrap(n, 0) + 1 })
        Malformed -> counts
      }
    })
  let confirmed =
    list.all(expected, fn(label) { dict.get(counts, label) == Ok(1) })
    && list.all(verdicts, fn(verdict) {
      case verdict {
        Verdict(gone:, ..) -> gone
        Malformed -> False
      }
    })
  let outcome = termination.judge(expected, list.map(verdicts, to_dynamic))
  assert { outcome == termination.ConfirmedTermination } == confirmed
}

fn to_dynamic(verdict: Verdict) -> Dynamic {
  case verdict {
    Verdict(label:, gone:) ->
      dynamic.properties([
        #(dynamic.string("label"), dynamic.string(label)),
        #(dynamic.string("gone"), dynamic.bool(gone)),
        #(dynamic.string("pgid"), dynamic.int(7)),
      ])
    Malformed ->
      dynamic.properties([
        #(dynamic.string("label"), dynamic.string("kernel")),
        #(dynamic.string("gone"), dynamic.string("yes")),
      ])
  }
}

// Kernels out of step with the daemon.

/// A kernel's hello against the daemon's protocol and bundle, worked out by
/// hand: another or a missing protocol wins over any bundle, since such a
/// kernel's bundle field cannot be trusted; a bundle other than the one
/// expected, or none, is stale; a match is current.
pub fn a_hello_says_what_its_kernel_is_out_of_step_with_test() -> Nil {
  let current = Ok(driver.protocol)
  let other = Ok(driver.protocol + 1)
  let missing = Error(Nil)
  assert driver.skew_of(current, Some("a"), Some("a")) == None
  assert driver.skew_of(current, Some("b"), Some("a")) == Some(driver.Bundle)
  assert driver.skew_of(current, None, Some("a")) == Some(driver.Bundle)
  assert driver.skew_of(current, Some("a"), None) == Some(driver.Bundle)
  assert driver.skew_of(current, None, None) == None
  assert driver.skew_of(other, Some("a"), Some("a")) == Some(driver.Protocol)
  assert driver.skew_of(other, Some("b"), Some("a")) == Some(driver.Protocol)
  assert driver.skew_of(missing, Some("a"), Some("a")) == Some(driver.Protocol)
  // Once on another protocol, a kernel stays so whatever is found later.
  assert driver.restale(Some(driver.Protocol), driver.Bundle) == driver.Protocol
  assert driver.restale(Some(driver.Bundle), driver.Modules) == driver.Modules
  assert driver.restale(None, driver.Bundle) == driver.Bundle
}

/// The next open swaps a stale kernel unless live jobs keep it, and a kernel
/// on another protocol goes whatever runs, since it cannot be supervised.
pub fn live_jobs_hold_a_stale_kernel_unless_it_speaks_another_protocol_test() -> Nil {
  let jobs = fn(count) { fn() { count } }
  assert !runtime_state.swaps(None, jobs(0))
  assert runtime_state.swaps(Some(python.Bundle), jobs(0))
  assert !runtime_state.swaps(Some(python.Bundle), jobs(1))
  assert runtime_state.swaps(Some(python.Modules), jobs(0))
  assert !runtime_state.swaps(Some(python.Modules), jobs(2))
  assert runtime_state.swaps(Some(python.Protocol), jobs(3))
  assert runtime_state.swaps(Some(python.Protocol), jobs(0))
}

/// Regression: the daemon removed the idle connection limit before launching Python.
pub fn remote_idle_limit_reaches_python_test() -> Nil {
  assert !environment.blocked("ALBEDO_REMOTE_IDLE_SECONDS")
}

/// Regression: a daemon a kernel launched ran another 5 steps nicer, since
/// its bootstrap did not see the 0 this daemon's set.
pub fn daemon_niceness_reaches_children_test() -> Nil {
  assert !environment.blocked("ALBEDO_DAEMON_NICE")
}

/// Regression: kernels inherited the daemon's VM flags (two schedulers, a
/// 65536 process limit) and the `BINDIR` `erl` exports, so a user's Erlang
/// program or `make install` ran with them. Children get the launcher's
/// values back, and an unset one stays unset.
pub fn children_get_the_launchers_vm_variables_test() -> Nil {
  let saved =
    dict.from_list([
      #("ALBEDO_CALLER_ENV", "1"),
      #("ALBEDO_CALLER_ERL_FLAGS", "-kernel shell_history enabled"),
    ])
  let lookup = fn(name) { dict.get(saved, name) |> option.from_result }
  assert environment.launched(lookup)
    == [
      #("ERL_FLAGS", Some("-kernel shell_history enabled")),
      #("BINDIR", None),
      #("ROOTDIR", None),
      #("EMU", None),
      #("PROGNAME", None),
    ]
  // A VM the bootstrap did not start leaves its variables as they are.
  assert environment.launched(fn(_) { None }) == []
}
