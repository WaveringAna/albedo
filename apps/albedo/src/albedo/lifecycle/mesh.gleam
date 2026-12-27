//// The mesh port lives as long as the active daemon and the private opt-in
//// file. Python owns membership and the iroh child, and stops on stdin EOF.

import albedo/http/iroh/iroh_relay
import albedo/lifecycle/boot_code
import albedo/lifecycle/build_identity
import albedo/lifecycle/host_install
import albedo/platform/host/optional_service
import albedo/platform/mesh/control
import albedo_clock
import albedo_env/log
import albedo_file
import albedo_ports
import albedo_sdk/host_resources.{PythonScript}
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/int
import gleam/otp/actor
import gleam/result

const poll_ms = 1000

const maximum_retry_ms = 60_000

type Status {
  Disabled
  Waiting(until: Int, retry_ms: Int)
  Running(port: Port, since: Int, retry_ms: Int)
}

type Message {
  Check
  Output(albedo_ports.Event)
}

pub fn supervise(home: String) -> Nil {
  optional_service.supervise(
    "mesh",
    fn() { start(home, fn() { launch(home) }, poll_ms) },
    fn() { Nil },
  )
}

fn launch(home: String) -> Result(Port, String) {
  use iroh <- result.try(
    iroh_relay.executable() |> result.replace_error("albedo-iroh not found"),
  )
  use app <- result.try(
    build_identity.app_dir() |> result.replace_error("daemon code not found"),
  )
  host_install.open_kernel_program(
    PythonScript(
      "runtime/services/mesh/serve.py",
      "mesh",
      [
        #("ALBEDO_HOME", home),
        #("ALBEDO_ERL", boot_code.runtime_executable()),
        #("ALBEDO_EBIN", albedo_file.absolute(albedo_file.join(app, "ebin"))),
      ],
      [albedo_ports.Cd(home)],
    ),
    ["-E"],
    ["--home", home, "--iroh", albedo_file.absolute(iroh)],
  )
}

@internal
pub fn start(
  home: String,
  spawn: fn() -> Result(Port, String),
  interval: Int,
) -> actor.StartResult(Nil) {
  let flag = albedo_file.join(home, "mesh/enabled")
  actor.new_with_initialiser(1000, fn(subject) {
    process.send(subject, Check)
    Ok(actor.initialised(#(subject, Disabled)))
  })
  |> actor.on_message(fn(state, message) {
    let #(subject, status) = state
    let next = case message {
      Check -> {
        let next = check(control.enabled(flag), status, spawn, interval)
        let _timer = albedo_clock.send_after(subject, interval, Check)
        next
      }
      Output(albedo_ports.Exited(code)) -> exited(status, code, interval)
      Output(_) -> status
    }
    let selector = process.new_selector() |> process.select(subject)
    let selector = case next {
      Running(port, ..) -> albedo_ports.select(selector, port, Output)
      _ -> selector
    }
    actor.continue(#(subject, next)) |> actor.with_selector(selector)
  })
  |> actor.start
}

fn check(
  enabled: Bool,
  status: Status,
  spawn: fn() -> Result(Port, String),
  interval: Int,
) -> Status {
  let now = albedo_clock.monotonic_ms()
  case enabled, status {
    False, Running(port, ..) -> {
      albedo_ports.close(port)
      Disabled
    }
    False, _ -> Disabled
    True, Running(..) -> status
    True, Waiting(until, _) if now < until -> status
    True, Waiting(_, retry_ms) -> open(spawn, retry_ms)
    True, Disabled -> open(spawn, interval)
  }
}

fn open(spawn: fn() -> Result(Port, String), retry_ms: Int) -> Status {
  case spawn() {
    Ok(port) -> Running(port, albedo_clock.monotonic_ms(), retry_ms)
    Error(reason) -> retry("could not start: " <> reason, retry_ms)
  }
}

fn exited(status: Status, code: Int, interval: Int) -> Status {
  case status {
    Running(_, since, retry_ms) -> {
      let elapsed = albedo_clock.monotonic_ms() - since
      let stable = elapsed >= albedo_clock.delay_ms(maximum_retry_ms)
      retry(albedo_ports.describe_exit(code), case stable {
        True -> interval
        False -> retry_ms
      })
    }
    _ -> status
  }
}

fn retry(reason: String, delay: Int) -> Status {
  log.warning("mesh helper " <> reason <> "; retrying while enabled")
  Waiting(
    albedo_clock.monotonic_ms() + albedo_clock.delay_ms(delay),
    int.min(delay * 2, maximum_retry_ms),
  )
}
