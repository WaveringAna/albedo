//// Runs a test fixture in a disposable BEAM VM, for fixtures that change
//// process-wide state such as the environment, a libc cache or a traced
//// registered process, which parallel suites in the test VM would see.

import albedo/support/scratch
import albedo_env
import albedo_ports
import albedo_ports/subprocess
import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/io
import gleam/list
import gleam/string

/// Call first inside a disposable VM, including when invoking a fixture
/// directly. Never trust an inherited home as scratch space.
pub fn with_home(run: fn(String) -> Nil) -> Nil {
  let home = scratch.directory("albedo-vm-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  albedo_env.set("HOME", home)
  albedo_env.set("ALBEDO_HOME", home)
  assert albedo_env.get("HOME") == home
  assert albedo_env.get("ALBEDO_HOME") == home
  run(home)
}

/// Runs the Erlang expression `call`, such as
/// `'albedo@platform@settings@settings_update_test':isolated()`, in a new VM that
/// shares this VM's code path, with `environment` added to its
/// environment. Fails the test with the VM's output when `call` raises or
/// the VM goes silent for 30 seconds, and prints its output on failure.
pub fn run(call: String, environment: List(#(String, String))) -> Nil {
  let assert Ok(erl) = subprocess.on_path("erl")
  let path = list.map(code_path(), charlist.to_string)
  let port =
    albedo_ports.open(erl, [
      albedo_ports.Args(
        list.flatten([
          ["+S", "2:2", "+SDcpu", "1", "+SDio", "1", "+A", "1", "-pa"],
          path,
          ["-noshell", "-eval", call <> ", halt(0)."],
        ]),
      ),
      albedo_ports.ExitStatus,
      albedo_ports.Binary,
      albedo_ports.UseStdio,
      albedo_ports.StderrToStdout,
      albedo_ports.Env(
        list.map(environment, fn(entry) {
          #(
            charlist.from_string(entry.0),
            as_dynamic(charlist.from_string(entry.1)),
          )
        }),
      ),
    ])
  case albedo_ports.collect(port, 30_000) {
    Ok(#(0, _)) -> Nil
    Ok(#(status, output)) -> {
      // EUnit shortens a failure's message, so the output goes to stderr.
      io.println_error(text(output))
      panic as { call <> " failed with status " <> int.to_string(status) }
    }
    Error(Nil) -> panic as { call <> " went silent for 30 seconds" }
  }
}

fn text(output: BitArray) -> String {
  case bit_array.to_string(output) {
    Ok(text) -> text
    Error(Nil) -> string.inspect(output)
  }
}

@external(erlang, "code", "get_path")
fn code_path() -> List(Charlist)

/// A charlist is the `Dynamic` an `{env, ...}` value expects.
@external(erlang, "gleam@function", "identity")
fn as_dynamic(value: Charlist) -> Dynamic
