//// Exact exception classification cannot be asserted through HTTP:
//// application panics and disappearing actor handles must have different
//// failure behavior.

import albedo/http/transport/request_guard
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/list
import gleam/string

@external(erlang, "erlang", "error")
fn error(reason: Dynamic) -> a

@external(erlang, "erlang", "raise")
fn raise(class: Atom, reason: Dynamic, stack: List(Frame)) -> a

@external(erlang, "erlang", "throw")
fn throw(reason: Dynamic) -> a

/// One `{Module, Function, Arity, Location}` stack frame.
type Frame =
  #(Atom, Atom, Int, List(Nil))

fn properties(map: List(#(String, Dynamic))) -> Dynamic {
  dynamic.properties(
    list.map(map, fn(entry) {
      #(atom.to_dynamic(atom.create(entry.0)), entry.1)
    }),
  )
}

/// A failed call the way `gleam/erlang/process` raises one: a map keyed by
/// atoms, as Gleam's panics are.
fn closed(module: String, function: String, message: String) -> Dynamic {
  properties([
    #("module", dynamic.string(module)),
    #("function", dynamic.string(function)),
    #("message", dynamic.string(message)),
  ])
}

pub fn closed_actor_calls_are_unavailable_test() -> Nil {
  list.each(
    [
      "callee exited: ProcessDown(..., Normal)",
      "Callee subject had no owner",
      "callee did not send reply before timeout",
    ],
    fn(message) {
      let assert Error(answer) =
        request_guard.http_request(fn() {
          error(closed("gleam/erlang/process", "perform_call", message))
        })
      // This test is albedo code too, so the answer names its frames.
      assert string.starts_with(
        answer,
        message <> " in albedo@session@daemon_request_test:",
      )
    },
  )
}

pub fn closed_calls_name_albedos_frames_test() -> Nil {
  let message = "Callee subject had no owner"
  let frame = fn(module, function, arity) {
    #(atom.create(module), atom.create(function), arity, [])
  }
  let stack = [
    frame("gleam@erlang@process", "perform_call", 3),
    frame("albedo_sdk@store", "write", 2),
    frame("albedo_protect", "rescue", 1),
    frame("albedo@session", "run", 1),
    frame("albedo_ext_demo@feature", "go", 1),
    frame("albedo@http@transport@request_guard", "http_request", 1),
    frame("test_caller", "caller", 0),
  ]
  assert request_guard.http_request(fn() {
      raise(
        atom.create("error"),
        closed("gleam/erlang/process", "perform_call", message),
        stack,
      )
    })
    == Error(
      message
      <> " in albedo_sdk@store:write < albedo@session:run"
      <> " < albedo_ext_demo@feature:go",
    )
}

pub fn unrelated_errors_keep_their_reason_test() -> Nil {
  let reasons = [
    closed(
      "application",
      "perform_call",
      "callee exited: unrelated application error",
    ),
    closed(
      "gleam/erlang/process",
      "perform_call",
      "callee did not send reply before timeout: application error",
    ),
    closed(
      "gleam/erlang/process",
      "application_call",
      "callee did not send reply before timeout",
    ),
    atom.to_dynamic(atom.create("application_bug")),
  ]
  list.each(reasons, fn(reason) {
    let assert Error(crash) =
      albedo_protect.rescue(fn() {
        request_guard.http_request(fn() { error(reason) })
      })
    assert crash.class == atom.create("error")
    assert crash.reason == reason
  })
  let assert Error(crash) =
    albedo_protect.rescue(fn() {
      request_guard.http_request(fn() {
        throw(atom.to_dynamic(atom.create("application_bug")))
      })
    })
  assert crash.class == atom.create("throw")
  assert crash.reason == atom.to_dynamic(atom.create("application_bug"))
}

pub fn ordinary_responses_pass_through_test() -> Nil {
  assert request_guard.http_request(fn() { "response" }) == Ok("response")
}
