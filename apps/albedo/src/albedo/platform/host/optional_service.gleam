//// Supervision for daemon services that may stop without stopping the daemon.

import albedo_env/log
import albedo_process
import gleam/erlang/atom
import gleam/erlang/process
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision

/// Each optional service has its own restart budget. A supervisor that
/// gives up cannot stop the daemon or another service.
pub fn supervise(
  label: String,
  start: fn() -> actor.StartResult(Nil),
  cleanup: fn() -> Nil,
) -> Nil {
  let daemon = process.self()
  let _supervisor =
    process.spawn_unlinked(fn() {
      process.trap_exits(True)
      let daemon_down = process.monitor(daemon)
      case
        supervisor.new(supervisor.OneForOne)
        |> supervisor.add(supervision.worker(start))
        |> supervisor.start
      {
        Error(error) ->
          log.error(
            label
            <> " service could not start: "
            <> albedo_process.describe_start_error(error),
          )
        Ok(started) -> {
          let daemon_stopped =
            process.new_selector()
            |> process.select_specific_monitor(daemon_down, fn(_) { True })
            |> process.select_trapped_exits(fn(_) { False })
            |> process.selector_receive_forever
          case daemon_stopped {
            True ->
              process.send_abnormal_exit(started.pid, atom.create("shutdown"))
            False -> log.warning(label <> " service stopped")
          }
          cleanup()
        }
      }
    })
  Nil
}
