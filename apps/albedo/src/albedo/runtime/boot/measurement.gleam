//// Opt-in admission measurements; disabled runtimes retain no samples.
////
//// Measurements run in the runtime process itself, so no tracing copies
//// runtime state into another mailbox. Only compact timestamps survive each
//// sample, kept in the runtime process's dictionary. Each event is one JSON
//// line appended to the file `ALBEDO_ADMISSION_MEASURE` names.

import albedo/runtime/admission
import albedo/runtime/state as runtime_state
import albedo_clock
import albedo_env
import albedo_file
import albedo_process/local
import gleam/dict.{type Dict}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// One sample of the runtime's queues, reservations, and process size.
pub fn sample(state: runtime_state.State) -> Nil {
  case path() {
    None -> Nil
    Some(path) -> {
      let now = albedo_clock.monotonic_us()
      let previous = times()
      let pending =
        list.fold(state.waiting, dict.new(), fn(pending, request) {
          let key = key(request)
          dict.insert(
            pending,
            key,
            dict.get(previous, key) |> result.unwrap(now),
          )
        })
      local.put(queued(), pending)
      let #(_, mailbox) = process_info(process.self(), MessageQueueLen)
      let #(_, memory) = process_info(process.self(), Memory)
      let lengths = fn(values: List(List(a))) {
        list.fold(values, 0, fn(sum, items) { sum + list.length(items) })
      }
      emit(path, [
        #("event", json.string("sample")),
        #("time_us", json.int(now)),
        #("queued", json.int(list.length(state.waiting))),
        #("deferred", json.int(lengths(dict.values(state.deferred)))),
        #("command_waiters", json.int(lengths(dict.values(state.commands)))),
        #(
          "open_waiters",
          json.int(
            lengths(
              list.map(dict.values(state.booting), fn(booting) {
                booting.waiters
              }),
            ),
          ),
        ),
        #("active", json.int(dict.size(state.working))),
        #("mailbox", json.int(mailbox)),
        #(
          "oldest_us",
          json.int(
            list.fold(dict.values(pending), 0, fn(oldest, since) {
              int.max(oldest, now - since)
            }),
          ),
        ),
        #("process_bytes", json.int(memory)),
        #("queued_bytes", json.int(external_size(state.waiting))),
        #(
          "max_request_bytes",
          json.int(
            list.fold(state.waiting, 0, fn(largest, request) {
              int.max(largest, external_size(request))
            }),
          ),
        ),
        #("reservations", reservations(state.admission)),
      ])
    }
  }
}

/// A worker started on `request`: how long it waited in the queue.
pub fn started(ticket: Reference, request: runtime_state.BootRequest) -> Nil {
  case path() {
    None -> Nil
    Some(path) -> {
      let now = albedo_clock.monotonic_us()
      let class = class(request)
      let wait = now - { dict.get(times(), key(request)) |> result.unwrap(now) }
      local.put(start_key(ticket), #(now, class, wait))
      emit(path, [
        #("event", json.string("started")),
        #("ticket", json.string(ticket_id(ticket))),
        #("class", json.string(class)),
        #("time_us", json.int(now)),
        #("wait_us", json.int(wait)),
      ])
    }
  }
}

/// A started worker finished with `outcome`: how long it ran.
pub fn finished(ticket: Reference, outcome: String) -> Nil {
  case local.take(start_key(ticket)), path() {
    Some(#(since, class, wait)), Some(path) -> {
      let now = albedo_clock.monotonic_us()
      emit(path, [
        #("event", json.string("finished")),
        #("ticket", json.string(ticket_id(ticket))),
        #("class", json.string(class)),
        #("outcome", json.string(outcome)),
        #("time_us", json.int(now)),
        #("service_us", json.int(now - since)),
        #("queue_and_service_us", json.int(wait + now - since)),
      ])
    }
    _, _ -> Nil
  }
}

/// Queue identity keeps only references and compact reply addresses.
pub type GenerationKind {
  StopKernel
  Compose
  BootKernel
  AttachKernel
  UpgradeKernel
  RecomposeDesired
  SwapStale
  ApplyReload
}

type Key {
  Generation(kind: GenerationKind, generation: Reference)
  Observation(reply: runtime_state.ObservationReply, retries: Int)
  Spare(ticket: Reference)
  SpareStop(ticket: Reference)
}

fn key(request: runtime_state.BootRequest) -> Key {
  case request {
    runtime_state.WarmSpare(ticket) -> Spare(ticket)
    runtime_state.StopSpare(ticket, _) -> SpareStop(ticket)
    runtime_state.Observe(reply:, retries:, ..) -> Observation(reply, retries)
    runtime_state.StopKernel(generation:, ..) ->
      Generation(StopKernel, generation)
    runtime_state.Compose(generation:, ..) -> Generation(Compose, generation)
    runtime_state.BootKernel(generation:, ..) ->
      Generation(BootKernel, generation)
    runtime_state.AttachKernel(generation:, ..) ->
      Generation(AttachKernel, generation)
    runtime_state.UpgradeKernel(generation:, ..) ->
      Generation(UpgradeKernel, generation)
    runtime_state.RecomposeDesired(generation:, ..) ->
      Generation(RecomposeDesired, generation)
    runtime_state.SwapStale(generation:, ..) ->
      Generation(SwapStale, generation)
    runtime_state.ApplyReload(generation:, ..) ->
      Generation(ApplyReload, generation)
  }
}

fn class(request: runtime_state.BootRequest) -> String {
  case request {
    runtime_state.StopKernel(..) -> "stop"
    runtime_state.Observe(..) -> "observation"
    runtime_state.WarmSpare(..) -> "warmup"
    runtime_state.StopSpare(..) -> "spare_stop"
    _ -> "preparation"
  }
}

/// The admission pool's counters.
fn reservations(pool: admission.Pool) -> Json {
  admission.stats(pool)
  |> dict.to_list
  |> list.map(fn(entry) { #(entry.0, json.int(entry.1)) })
  |> json.object
}

fn emit(path: String, event: List(#(String, Json))) -> Nil {
  let _appended =
    albedo_file.append(path, <<json.to_string(json.object(event)):utf8, "\n">>)
  Nil
}

fn ticket_id(ticket: Reference) -> String {
  charlist.to_string(ref_to_list(ticket))
}

/// The measurement file, read once per runtime process.
fn path() -> Option(String) {
  let key: local.Key(Nil, Option(String)) =
    local.key("albedo/runtime/measurement/path", Nil)
  case local.get(key) {
    Some(path) -> path
    None -> {
      let path = albedo_env.lookup("ALBEDO_ADMISSION_MEASURE")
      local.put(key, path)
      path
    }
  }
}

fn times() -> Dict(Key, Int) {
  local.get(queued()) |> option.unwrap(dict.new())
}

fn queued() -> local.Key(Nil, Dict(Key, Int)) {
  local.key("albedo/runtime/measurement/queued", Nil)
}

fn start_key(ticket: Reference) -> local.Key(Reference, #(Int, String, Int)) {
  local.key("albedo/runtime/measurement/started", ticket)
}

type InfoItem {
  MessageQueueLen
  Memory
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: process.Pid, item: InfoItem) -> #(InfoItem, Int)

@external(erlang, "erlang", "external_size")
fn external_size(value: a) -> Int

@external(erlang, "erlang", "ref_to_list")
fn ref_to_list(reference: Reference) -> Charlist

/// Worker completion describes its result, rather than merely its arrival.
pub fn outcome(message: runtime_state.Message) -> String {
  case message {
    runtime_state.Stopped(_, _, Ok(_))
    | runtime_state.SpareStopped(_, _, Ok(_)) -> "confirmed_stop"
    runtime_state.Stopped(_, _, Error(_))
    | runtime_state.SpareStopped(_, _, Error(_)) -> "failed_stop"
    runtime_state.Composed(_, _, Error(_))
    | runtime_state.Booted(_, _, Error(_))
    | runtime_state.Recomposed(_, _, _, Error(_), _)
    | runtime_state.UpgradedKernel(_, _, _, Error(_), _)
    | runtime_state.Reattached(_, _, _, Error(_), _)
    | runtime_state.SpareReady(_, Error(_))
    | runtime_state.Observed(_, _, _, _, Error(_), _, _) -> "error"
    runtime_state.Observed(
      _,
      _,
      _,
      _,
      _,
      _,
      runtime_state.CompositionResult(Error(_)),
    )
    | runtime_state.Observed(
        _,
        _,
        _,
        _,
        _,
        _,
        runtime_state.CatalogResult(Error(_)),
      ) -> "error"
    runtime_state.ReloadFinished(_, _, _, runtime_state.ReloadRejected(_)) ->
      "error"
    runtime_state.ReloadFinished(_, _, _, runtime_state.ReloadUncertain(_)) ->
      "uncertain"
    _ -> "success"
  }
}
