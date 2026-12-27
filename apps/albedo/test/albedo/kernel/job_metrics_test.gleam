//// The driver sees both job ownership and cleanup retries. A failed cleanup
//// reports a problem but only a confirmation that releases a group counts a
//// result, even if another confirmation arrives for the same job.

import albedo/kernel/driver
import albedo/kernel/kernel_link_fixture
import albedo/kernel/protocol/frame
import albedo/observation/metrics_fixture
import albedo/telemetry/metric
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process

fn report(
  gone gone: Bool,
  timed_out timed_out: Bool,
  code code: Dynamic,
) -> frame.Frame {
  frame.read(
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("job")),
      #(dynamic.string("id"), dynamic.string("j")),
      #(
        dynamic.string("cleanup"),
        dynamic.properties([#(dynamic.string("gone"), dynamic.bool(gone))]),
      ),
      #(dynamic.string("timed_out"), dynamic.bool(timed_out)),
      #(dynamic.string("exit_code"), code),
    ]),
  )
}

pub fn each_failed_cleanup_is_reported_but_only_releases_count_results_test() -> Nil {
  use registry <- metrics_fixture.record()
  let idle =
    driver.detached(
      process.self(),
      kernel_link_fixture.new(),
      fn(_, _) { "" },
      "test",
    )
  let start =
    frame.read(
      dynamic.properties([
        #(dynamic.string("type"), dynamic.string("job_start")),
        #(dynamic.string("id"), dynamic.string("j")),
        #(dynamic.string("pgid"), dynamic.int(42)),
      ]),
    )
  let survived = report(gone: False, timed_out: False, code: dynamic.int(0))
  let timeout = report(gone: True, timed_out: True, code: dynamic.int(-9))
  let pending =
    idle
    |> driver.handle_frame(start, _)
    |> driver.handle_frame(survived, _)
    |> driver.handle_frame(survived, _)
  assert dict.has_key(pending.groups, "j")
  assert metrics_fixture.value(registry, metric.JobCleanupFailed) == 2
  assert metrics_fixture.value(registry, metric.JobZero) == 0

  let released =
    pending
    |> driver.handle_frame(timeout, _)
    |> driver.handle_frame(timeout, _)
  assert dict.size(released.groups) == 0
  assert metrics_fixture.value(registry, metric.JobTimeout) == 1
  assert metrics_fixture.value(registry, metric.JobNonzero) == 0

  // A fresh start can reuse an id. Don't remember ids once released.
  let exit = fn(state, code) {
    let done = report(gone: True, timed_out: False, code: code)
    driver.handle_frame(done, driver.handle_frame(start, state))
  }
  let exited = exit(released, dynamic.int(0))
  assert metrics_fixture.value(registry, metric.JobZero) == 1
  let signalled = exit(exited, dynamic.int(-9))
  assert metrics_fixture.value(registry, metric.JobNonzero) == 1
  let _unknown = exit(signalled, dynamic.nil())
  assert metrics_fixture.value(registry, metric.JobUnknown) == 1
}
