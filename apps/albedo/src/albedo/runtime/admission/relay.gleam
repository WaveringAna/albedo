//// Reply relays, synchronous waits, and shutdown relay draining for
//// `runtime/admission`.

import albedo/runtime/admission/owner.{type SlotInfo}
import albedo_clock
import albedo_process
import albedo_process/actor_call
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/atom
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Hooks(ticket) {
  Hooks(
    owner: Pid,
    runtime: fn() -> Pid,
    set_relay: fn(ticket, Subject(Nil)) -> Nil,
    complete: fn(ticket, fn() -> Nil) -> Nil,
    fail: fn(ticket, String, Bool) -> Bool,
    release: fn(ticket) -> Nil,
  )
}

type Relay(ticket, answer) {
  Relay(
    ticket: ticket,
    hooks: Hooks(ticket),
    send: fn(answer) -> Nil,
    inbox: Subject(answer),
    cancel: Subject(Nil),
    requester: Option(Monitor),
    pool: Monitor,
    runtime: Monitor,
  )
}

type RelayEvent(answer) {
  Answered(answer)
  RelayCancelled
  RequesterDown
  PoolDown
  RuntimeDown
}

pub fn call(
  hooks: Hooks(ticket),
  submit: fn(fn(ticket) -> b, fn(String) -> Nil) -> Result(ticket, refusal),
  describe_refusal: fn(refusal) -> String,
  message: fn(Subject(a)) -> b,
  timeout: Int,
  failed: fn(String) -> a,
) -> a {
  use reply, monitor <- actor_call.with_reply(hooks.owner)
  let requester = process.self()
  let send = fn(value) { process.send(reply, Ok(value)) }
  let build = fn(ticket) {
    subject_message(hooks, requester, ticket, message, send, None)
  }
  case submit(build, fn(reason) { process.send(reply, Error(reason)) }) {
    Error(refusal) -> failed(describe_refusal(refusal))
    Ok(ticket) ->
      await_call_reply(hooks, reply, monitor, ticket, timeout, failed)
  }
}

pub fn submit_subject(
  hooks: Hooks(ticket),
  submit: fn(fn(ticket) -> b, fn(String) -> Nil) -> Result(ticket, refusal),
  message: fn(Subject(a)) -> b,
  timeout: Int,
  answer: fn(a) -> Nil,
  failed: fn(String) -> Nil,
) -> Result(ticket, refusal) {
  let requester = process.self()
  let deadline = albedo_clock.monotonic_ms() + timeout
  submit(
    fn(ticket) {
      subject_message(hooks, requester, ticket, message, answer, Some(deadline))
    },
    failed,
  )
}

fn await_call_reply(
  hooks: Hooks(ticket),
  reply: Subject(Result(a, String)),
  monitor: Monitor,
  ticket: ticket,
  timeout: Int,
  failed: fn(String) -> a,
) -> a {
  let answer =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error("runtime admission owner stopped")
    })
    |> process.selector_receive(timeout)
  case answer {
    Ok(Ok(value)) -> value
    Ok(Error(reason)) -> failed(reason)
    Error(Nil) -> {
      hooks.fail(ticket, "runtime request timed out", True)
      case
        process.new_selector()
        |> process.select(reply)
        |> process.selector_receive(0)
      {
        Ok(Ok(value)) -> value
        Ok(Error(reason)) -> failed(reason)
        Error(Nil) -> failed("runtime request timed out")
      }
    }
  }
}

fn subject_message(
  hooks: Hooks(ticket),
  requester: Pid,
  ticket: ticket,
  message: fn(Subject(a)) -> b,
  send: fn(a) -> Nil,
  deadline: Option(Int),
) -> b {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let watch = process.monitor(requester)
    let pool_watch = process.monitor(hooks.owner)
    let runtime = hooks.runtime()
    albedo_process.label(atom.create("albedo_runtime_reply"), runtime)
    let runtime_watch = process.monitor(runtime)
    let inbox = process.new_subject()
    let cancel = process.new_subject()
    process.send(ready, #(inbox, cancel))
    relay_wait(
      Relay(
        ticket:,
        hooks:,
        send:,
        inbox:,
        cancel:,
        requester: Some(watch),
        pool: pool_watch,
        runtime: runtime_watch,
      ),
      deadline,
    )
  })
  let #(inbox, cancel) = process.receive_forever(ready)
  hooks.set_relay(ticket, cancel)
  message(inbox)
}

fn relay_wait(relay: Relay(ticket, a), deadline: Option(Int)) -> Nil {
  let selector = relay_selector(relay)
  let event = case deadline {
    None -> Ok(process.selector_receive_forever(selector))
    Some(deadline) ->
      process.selector_receive(
        selector,
        int.max(0, deadline - albedo_clock.monotonic_ms()),
      )
  }
  let ticket = relay.ticket
  case event {
    Ok(Answered(value)) ->
      relay.hooks.complete(ticket, fn() { relay.send(value) })
    Ok(RequesterDown) -> {
      relay.hooks.fail(ticket, "requester stopped", False)
      relay_wait(Relay(..relay, requester: None), None)
    }
    Ok(RuntimeDown) -> {
      relay.hooks.fail(ticket, "runtime owner stopped", True)
      relay.hooks.release(ticket)
    }
    Ok(PoolDown) | Ok(RelayCancelled) -> Nil
    Error(Nil) -> {
      relay.hooks.fail(ticket, "runtime request timed out", True)
      relay_wait(relay, None)
    }
  }
}

fn relay_selector(relay: Relay(ticket, a)) -> process.Selector(RelayEvent(a)) {
  let selector =
    process.new_selector()
    |> process.select_map(relay.inbox, Answered)
    |> process.select_map(relay.cancel, fn(_) { RelayCancelled })
    |> process.select_specific_monitor(relay.pool, fn(_) { PoolDown })
    |> process.select_specific_monitor(relay.runtime, fn(_) { RuntimeDown })
  case relay.requester {
    Some(watch) ->
      process.select_specific_monitor(selector, watch, fn(_) { RequesterDown })
    None -> selector
  }
}

pub fn finish_relays(
  rows: List(SlotInfo(ticket)),
  on_fail: fn(ticket, String, Bool) -> Bool,
  on_release: fn(ticket) -> Nil,
) -> Nil {
  let relays =
    list.fold(rows, dict.new(), fn(relays, slot) {
      collect_owner_relay(relays, slot, on_fail)
    })
  drain_relays(
    relays,
    process.new_selector() |> process.select_monitors(fn(down) { down.monitor }),
    on_fail,
    on_release,
  )
}

fn collect_owner_relay(
  relays: Dict(Monitor, ticket),
  slot: SlotInfo(ticket),
  on_fail: fn(ticket, String, Bool) -> Bool,
) -> Dict(Monitor, ticket) {
  case slot.worker {
    Some(worker) -> {
      albedo_process.unlink_and_kill(worker)
    }
    None -> Nil
  }
  case
    option.then(slot.relay, fn(subject) {
      process.subject_owner(subject) |> option.from_result
    })
  {
    Some(pid) -> dict.insert(relays, process.monitor(pid), slot.ticket)
    None -> {
      on_fail(slot.ticket, "runtime owner stopped", True)
      relays
    }
  }
}

fn drain_relays(
  relays: Dict(Monitor, ticket),
  selector: process.Selector(Monitor),
  on_fail: fn(ticket, String, Bool) -> Bool,
  on_release: fn(ticket) -> Nil,
) -> Nil {
  use <- bool.guard(when: dict.is_empty(relays), return: Nil)
  let watch = process.selector_receive_forever(selector)
  case dict.get(relays, watch) {
    Ok(ticket) -> {
      on_fail(ticket, "runtime reply relay stopped", True)
      on_release(ticket)
      drain_relays(dict.delete(relays, watch), selector, on_fail, on_release)
    }
    Error(Nil) -> drain_relays(relays, selector, on_fail, on_release)
  }
}
